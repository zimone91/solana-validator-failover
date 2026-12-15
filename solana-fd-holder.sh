#!/bin/bash
# solana-fd-holder.sh - the holder fence for a validator that runs full Firedancer (FireBAM) and may hold the staked identity.
#
# One job: when this validator can no longer be trusted to be voting where the cluster sees it, switch it to its own UNSTAKED
# identity within a known time. The spare on the other host takes the staked identity only after that time has passed.
# It reads this host only (getIdentity on the local RPC, the local metrics endpoint) and has one action:
#     $FD_BIN set-identity $UNSTAKED_KEYPAIR --config $FD_CONFIG
# It never needs the staked key (STAKED_PUBKEY is a public key) and never starts or reconfigures the validator. The one exception is
# opt-in: ON_DEMOTE_FAIL=kill sends SIGKILL to every process of FD_UNIT when the demote does not work; the unit's own Restart= then
# brings the validator back on its boot identity, which must be the unstaked one (checked at start).
#
# The rungs, only while the node was last seen STAKED, at most one demote per cycle, in this order:
#   G  this cycle started GAP_SECS or more after the previous one ended (the host was frozen or suspended); decided before any read
#   H  the vote gauge or the root gauge unreadable for UNREADABLE_SECS without a break
#   V  no vote of ours in a reward certificate for VOTE_STALL_SECS; armed by the tenure's first one, or ARM_SECS after the tenure
#      began; held (a page instead) while the vote account is inadmissible or the node is not in the epoch's stake set
#   F  the root has not advanced for ROOT_STALL_SECS
# Bound: B = max(VOTE_STALL_SECS, ROOT_STALL_SECS, UNREADABLE_SECS, GAP_SECS, ARM_SECS) + CHECK_INTERVAL + DEMOTE_TIMEOUT
# seconds, with ON_DEMOTE_FAIL=page; with kill, 4 s more: after a command that timed out, one read of the identity (2 s), then
# the kill and its check (2 s). With page, B holds while set-identity answers within DEMOTE_TIMEOUT: a frozen validator cannot be
# demoted, but it cannot vote either, and the retried command works once it wakes.
# The spare's AG_TAKE_MARGIN_SLOTS must cover B: ceil(5 x B) + 8 slots (printed at start and by --check).
#
# Rule R, a restarted validator is not a hung holder: the staked key lives only in the memory of the running process, and a
# (re)started validator boots unstaked. A tenure remembers FD_UNIT's MainPID; when the identity or a gauge cannot be read, or a
# demote has failed, the fence reads it again, and a different one (0 included) ends the tenure with a page: no demote, no kill.
#
# A restart of the fence does not restart the clocks: while staked, its tenure (every timer, a pending demote, FD_UNIT's MainPID)
# is saved to $STATE_DIR/tenure at the end of each cycle, and before and after the demote command. A fence that starts again takes
# it up when it was saved at most 15 s ago, in this boot, and FD_UNIT still has that MainPID; otherwise it starts anew and logs why.
#
# Viewers: another process of FD_BIN, such as a `firedancer watch` left open in somebody's ssh session, keeps the memory of a
# dead validator run allocated, and every automatic restart then fails (ENOMEM) until it is closed. While staked, the fence
# looks for one once a minute, with the heartbeat, and pages. It never signals it.
#
# Could it demote? With every Firedancer version in a folder of its own, FD_BIN and FD_CONFIG can still name the old one after an
# upgrade, and Firedancer refuses a command from another build. Once a minute, whatever the identity, the fence looks: FD_BIN,
# FD_CONFIG and the key file are there, and FD_UNIT's main process runs that binary with that config. If not, it pages; nothing
# else changes, and a demote that is due is tried all the same.
#
# A dead-man's switch: with HEARTBEAT_URL set, the fence fetches it once a minute, in DRY_RUN too, and the service behind it pages
# when the fetches stop. Nothing else would see a fence that is stopped, failed or gone.
#
# solana-fd-holder.sh --check: one read-only pass for the operator, before the unit is enabled and after any FD upgrade. The
# start checks, then the identity, the four gauges, FD_UNIT's MainPID, the open viewers, whether FD_BIN and FD_CONFIG are the
# running validator's, and the bound; the last line is CHECK OK (exit 0) or CHECK NOT OK: <why> (exit 1). No page, no lock,
# nothing written to LOG_FILE or STATE_DIR, no demote.
#
# solana-fd-holder.sh --test-page: one page to Telegram, so the operator sees at the installation that pages arrive. It reads
# the env file and nothing else; the last line is TEST PAGE SENT (exit 0) or TEST PAGE NOT SENT: <why> (exit 1).
#
# Config: a bash env file, default /opt/solana-failover/fd-holder.env (FD_HOLDER_ENV=<path> reads another one); template:
# fd-holder.env.example. Unit: systemd/solana-fd-holder.service.skel. Docs: docs/FD-HOLDER.md. Tests: tests/test_fd_holder.sh.
# Needs: bash, curl, jq, awk, timeout, flock, readlink, python3 3.11+ (tomllib), and systemctl (without it rule R is off, and
# ON_DEMOTE_FAIL=kill is refused).

# bash 5.2 made "&" special in ${var//pat/replacement}; this repository is written against the older behaviour.
shopt -u patsub_replacement 2>/dev/null || true
export LC_ALL=C

# The version the operator reads, one value with the daemons' (the facts job pins it): the start banner and --version say it.
# --version answers only when this file is EXECUTED, before anything else runs: no env file, no network.
FO_VERSION="0.8.0-rc1"
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == "--version" ]]; then
    _fo_name=${0##*/}; _fo_name=${_fo_name%.sh}
    printf '%s %s\n' "$_fo_name" "$FO_VERSION"; exit 0
fi

# ========================= CONFIG (defaults; the env file overrides) =========
FD_BIN=""
FD_CONFIG=""
FD_UNIT="firebam.service"
UNSTAKED_KEYPAIR=""
STAKED_PUBKEY=""
VOTE_PUBKEY=""
LOCAL_RPC="http://127.0.0.1:8899"
METRICS_URL="http://127.0.0.1:7999/metrics"
CHECK_INTERVAL=2
VOTE_STALL_SECS=30
ROOT_STALL_SECS=30
UNREADABLE_SECS=30
GAP_SECS=30
ARM_SECS=30
DEMOTE_TIMEOUT=10
ON_DEMOTE_FAIL=page
DRY_RUN=true
ALERT_THROTTLE=600
LOG_FILE=/var/log/solana-fd-holder.log
STATE_DIR=/run/solana-fd-holder
TELEGRAM_BOT_TOKEN=""
TELEGRAM_CHAT_ID=""
HEARTBEAT_URL=""                             # the dead-man's switch: fetched once a minute

FDH_CGROUP_ROOT=/sys/fs/cgroup             # where the unit's cgroup lives (the tests point it at a fake tree)
FDH_PROC_ROOT=/proc                          # where the processes are listed (the tests point it at a fake tree)
FDH_FAIL_PAGE_SECS=60                        # a demote or a kill that keeps failing pages at most this often
FDH_RESTORE_MAX_SECS=15                      # the oldest saved tenure a restarted fence takes up: RestartSec plus a slow stop
FDH_REFUSE_WAIT_SECS=30                      # after the page of a refused start, before the exit
FDH_PUBKEY_RE='^[1-9A-HJ-NP-Za-km-z]{32,44}$'

# ========================= STATE =============================================
FDH_UNSTAKED_PUBKEY=""                       # derived at start from UNSTAKED_KEYPAIR
FDH_LAST_KNOWN=unknown                       # staked | not-staked | unknown (no identity read yet)
FDH_ID=unreadable                            # this cycle's reading: staked | unstaked | other | unreadable
FDH_ID_PUBKEY=""
FDH_V=""; FDH_F=""; FDH_INADM=""; FDH_RANK=""   # this cycle's gauges, "" = unreadable
FDH_CYCLE_END=""                             # the second the previous cycle ended
FDH_RUNG_TEXT=""                             # why the current demote runs
FDH_RB=unreadable                            # the last read-back after a demote
FDH_MAIN_PID=""                              # the last reading of FD_UNIT's MainPID, "" = not read
FDH_VIEWERS=""                               # the last look for viewers: "pid 12 (watch), pid 34 (monitor)", "" = none seen
FDH_NOT_READY=""; FDH_RUNS=""                # could it demote: the reason it could not ("" = none seen); same = the validator's binary and config
FDH_NR_REASON=""; FDH_NR_PAGED_AT=""         # that reason at the last look once a minute, and when it was last paged
FDH_OTHER_PAGED_AT=""; FDH_FAIL_PAGED_AT=""; FDH_KILLFAIL_PAGED_AT=""; FDH_HB_AT=""

fdh_reset_tenure() {   # everything that belongs to one staked tenure
    FDH_TENURE_START=""
    FDH_V_VAL=""; FDH_F_VAL=""               # the last readable value of each gauge
    FDH_V_RISE=""; FDH_F_RISE=""             # when each last rose, or the tenure began
    FDH_V_ROSE=0                             # 1 = a vote rise seen in this tenure
    FDH_UNREADABLE_SINCE=""
    FDH_PENDING=""                           # the rung of a demote that failed: retried every cycle
    FDH_OTHER_FAILS=0                        # failed attempts that did not time out (ON_DEMOTE_FAIL=kill)
    FDH_HOLDER_PID=""                        # rule R: the validator's MainPID when the tenure began ("" = the rule is off)
    FDH_DRY_PAGED_AT=""; FDH_HELD_PAGED_AT=""; FDH_VIEWER_PAGED_AT=""
    FDH_SAVE_WARNED=""                       # 1 = this tenure could not be saved, and the log has said so
}
fdh_reset_tenure

# ========================= CLOCK =============================================
# Whole seconds of /proc/uptime: it never steps, and it counts the time the host was suspended, so a freeze shows as a gap.
# Every timer reads the clock through this function only.
mono_now() {
    local up _
    read -r up _ < /proc/uptime 2>/dev/null || return 1
    printf '%s' "${up%%.*}"
}

# ========================= LOG AND PAGES =====================================
log() {
    local level="$1" msg
    shift
    msg="[$(date -u +"%F %T")] [$level] $*"
    printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || printf '%s\n' "$msg" >&2
    [[ -t 1 ]] && printf '%s\n' "$msg"
    return 0
}
log_info()  { log INFO "$@"; }
log_warn()  { log WARN "$@"; }
log_error() { log ERROR "$@"; }

fdh_page_text() { printf '%s\n%s\nhost %s, vote account %s' "$1" "$2" "${HOSTNAME:-unknown}" "$VOTE_PUBKEY"; }

fdh_send_telegram() {   # <text>. The token reaches curl in its config on stdin, never as an argument. A failure sets FDH_TG_WHY.
    local out rc why
    [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]] || return 0
    out=$(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TELEGRAM_BOT_TOKEN" \
        | curl -s -m 10 --config - --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" --data-urlencode "text=$1" 2>/dev/null 8>&-)
    rc=$?
    [[ $rc -eq 0 ]] || { FDH_TG_WHY="no answer from api.telegram.org (curl exit $rc)"; log_warn "Telegram send failed (curl exit $rc)"; return 1; }
    [[ "$out" == *'"ok":true'* ]] && return 0
    why=$(printf '%s' "$out" | jq -r '.description | strings' 2>/dev/null)
    why=${why//"$TELEGRAM_BOT_TOKEN"/(token)}
    FDH_TG_WHY="Telegram refused it${why:+: ${why:0:200}}"
    log_warn "Telegram did not accept the page"
    return 1
}

fdh_page() {   # <title> <detail>: into the log, then to Telegram in the background - a page never delays the act
    log_warn "PAGE: $1 - $2"
    [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]] || return 0
    ( exec 8>&-; fdh_send_telegram "$(fdh_page_text "$1" "$2")" ) < /dev/null > /dev/null 2>&1 &
}

fdh_page_now() {   # the same in the foreground, for a copy that exits right after
    log_warn "PAGE: $1 - $2"
    fdh_send_telegram "$(fdh_page_text "$1" "$2")"
}

# The dead-man's switch: nothing on this host, and not the spare either, sees a fence that is stopped, failed or gone. Once a minute,
# with the heartbeat line, the fence fetches HEARTBEAT_URL, and the service behind it pages when the fetches stop. In the background,
# at most 10 s, so that it never delays a cycle. The URL is a secret: curl gets it in its config on stdin, never as an argument.
# Nothing is kept, and a failure says nothing: the missing fetch is the signal.
fdh_deadman() {
    local u
    [[ -n "$HEARTBEAT_URL" ]] || return 0                                           # [dead-man: set]
    u=${HEARTBEAT_URL//\\/\\\\}; u=${u//\"/\\\"}                                    # a quoted value of curl's config
    ( exec 8>&-; printf 'url = "%s"\n' "$u" | curl -fsS -m 10 --config - ) < /dev/null > /dev/null 2>&1 &   # [dead-man: the fetch]
}

fdh_due() {   # fdh_due <stamp variable> <interval> <now>: true, and stamps it, when the last one was <interval> or more ago
    local last="${!1}"
    [[ -z "$last" ]] || (( $3 - last >= $2 )) || return 1
    printf -v "$1" '%s' "$3"
}

# ========================= START =============================================
fdh_load_env() {
    local f="${FD_HOLDER_ENV:-/opt/solana-failover/fd-holder.env}"
    if [[ -f "$f" ]]; then
        # shellcheck disable=SC1090
        source "$f"
    else
        log_warn "no config file $f: the defaults apply"
    fi
}

# One fence per node: a second copy logs, pages once and exits 3 (the unit does not restart that status). A guard, not a gate:
# without flock, or with a lock file that cannot be opened, the daemon starts - a missing fence is the larger loss.
fdh_single_instance() {
    local lf="$STATE_DIR/.fd-holder.lock" um rc
    ( umask 077; mkdir -p "$STATE_DIR" ) 2>/dev/null
    command -v flock > /dev/null 2>&1 || { log_warn "flock not found: the single-instance guard is off"; return 0; }
    um=$(umask); umask 077
    { exec 8>>"$lf"; } 2>/dev/null; rc=$?
    umask "$um"
    [[ $rc -eq 0 ]] || { log_warn "cannot open $lf: the single-instance guard is off"; return 0; }
    flock -n -E 77 8; rc=$?
    case $rc in
        0) return 0 ;;
        77) log_error "another copy holds $lf: this one exits 3 and changes nothing"
            fdh_page_now "FD HOLDER SECOND INSTANCE REFUSED" "another copy holds $lf; this one exits and changes nothing"
            exit 3 ;;
        *) log_warn "flock failed (exit $rc) on $lf: the single-instance guard is off"; return 0 ;;
    esac
}

fdh_refuse() {   # <why, naming the setting>: one ERROR line, one page, a wait, exit 1
    log_error "REFUSED to start: $1"
    fdh_page_now "FD HOLDER REFUSED TO START" "$1"
    # systemd starts the fence again, for ever (StartLimitIntervalSec=0 in its unit): the wait keeps a bad setting from paging
    # every few seconds. In the background, so that a SIGTERM ends it at once.
    sleep "$FDH_REFUSE_WAIT_SECS" 8>&- &                                            # [refuse: the wait]
    wait $!
    exit 1
}

fdh_int() {   # <knob> <min> [max]: a canonical whole number - base 10, no leading zero (bash would read one as octal)
    local v="${!1}" re='^(0|[1-9][0-9]{0,8})$'
    [[ "$v" =~ $re ]] || fdh_refuse "$1 must be a whole number in base 10 without a leading zero (got '$v')"
    [[ $v -ge $2 ]] || fdh_refuse "$1 must be at least $2 (got $v)"
    [[ -z "${3:-}" || $v -le $3 ]] || fdh_refuse "$1 must be at most $3 (got $v)"
}

fdh_loopback_url() {
    local re='^http://(127\.[0-9]+\.[0-9]+\.[0-9]+|localhost|\[::1\])(:[0-9]+)?(/.*)?$'
    [[ "$1" =~ $re ]]
}

# The public half of a keypair file (bytes 32..63 of the 64-byte JSON array) in base58. Errors on stdout, status 1. The key
# bytes never leave python.
fdh_pubkey_of_keyfile() {
    python3 -I -c '
import json, sys
try:
    with open(sys.argv[1], "rb") as f:
        d = json.load(f)
    if type(d) is not list or len(d) != 64 or any(type(x) is not int or not 0 <= x <= 255 for x in d):
        raise ValueError
except Exception as e:
    print("not a readable keypair file, a JSON array of 64 bytes (%s)" % type(e).__name__)
    sys.exit(1)
A = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
pub = bytes(d[32:])
n = int.from_bytes(pub, "big")
s = ""
while n:
    n, r = divmod(n, 58)
    s = A[r] + s
print("1" * (len(pub) - len(pub.lstrip(b"\0"))) + s)
' "$1" 2>/dev/null
}

# [paths] identity_key of a Firedancer config.toml: the identity the validator boots with. Errors on stdout, status 1.
fdh_config_identity_key() {
    python3 -I -c '
import sys
try:
    import tomllib
except ImportError:
    print("python3 has no tomllib: Python 3.11 or newer is required")
    sys.exit(1)
try:
    with open(sys.argv[1], "rb") as f:
        c = tomllib.load(f)
except Exception as e:
    print("cannot be read as TOML (%s)" % type(e).__name__)
    sys.exit(1)
p = c.get("paths")
k = p.get("identity_key") if type(p) is dict else None
if type(k) is not str or not k:
    print("[paths] identity_key is not set")
    sys.exit(1)
print(k)
' "$1" 2>/dev/null
}

# base58 of exactly 32 bytes? The value goes to python on stdin, so a private key pasted here by mistake never shows in the
# process list.
fdh_is_pubkey() {
    printf '%s' "$1" | python3 -I -c '
import sys
s = sys.stdin.read()
A = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
if not 32 <= len(s) <= 44 or any(ch not in A for ch in s):
    sys.exit(1)
n = 0
for ch in s:
    n = n * 58 + A.index(ch)
zeros = len(s) - len(s.lstrip("1"))
sys.exit(0 if zeros + (n.bit_length() + 7) // 8 == 32 else 1)
' 2>/dev/null
}

fdh_startup_checks() {   # every setting; the first that breaks a rule refuses the start. Sets FDH_UNSTAKED_PUBKEY.
    local t u idk i
    for t in curl jq awk timeout python3; do
        command -v "$t" > /dev/null 2>&1 || fdh_refuse "the tool '$t' is not installed"
    done
    [[ "$(mono_now)" =~ ^[0-9]+$ ]] || fdh_refuse "cannot read /proc/uptime, the clock every timer uses"
    [[ "$FD_BIN" == /* && -f "$FD_BIN" && -x "$FD_BIN" ]] || fdh_refuse "FD_BIN must be the absolute path of an executable file (got '$FD_BIN')"
    [[ "$FD_CONFIG" == /* && -f "$FD_CONFIG" && -r "$FD_CONFIG" ]] || fdh_refuse "FD_CONFIG must be the absolute path of a readable file (got '$FD_CONFIG')"
    [[ "$UNSTAKED_KEYPAIR" == /* && -f "$UNSTAKED_KEYPAIR" && -r "$UNSTAKED_KEYPAIR" ]] || fdh_refuse "UNSTAKED_KEYPAIR must be the absolute path of a readable key file"
    [[ -n "$FD_UNIT" ]] || fdh_refuse "FD_UNIT is empty"
    [[ -n "$VOTE_PUBKEY" ]] || fdh_refuse "VOTE_PUBKEY is required (the pages name it)"
    fdh_loopback_url "$LOCAL_RPC" || fdh_refuse "LOCAL_RPC must be an http URL on loopback (127.x, localhost or [::1]): the fence reads this host only (got '$LOCAL_RPC')"
    fdh_loopback_url "$METRICS_URL" || fdh_refuse "METRICS_URL must be an http URL on loopback (127.x, localhost or [::1]): the fence reads this host only (got '$METRICS_URL')"
    fdh_int CHECK_INTERVAL 1 5
    fdh_int VOTE_STALL_SECS 10
    fdh_int ROOT_STALL_SECS 10
    fdh_int UNREADABLE_SECS 10
    fdh_int GAP_SECS 20
    fdh_int ARM_SECS 20
    fdh_int DEMOTE_TIMEOUT 5 30
    fdh_int ALERT_THROTTLE 60
    [[ "$ON_DEMOTE_FAIL" == page || "$ON_DEMOTE_FAIL" == kill ]] || fdh_refuse "ON_DEMOTE_FAIL must be exactly 'page' or 'kill' (got '$ON_DEMOTE_FAIL')"
    [[ "$DRY_RUN" == true || "$DRY_RUN" == false ]] || fdh_refuse "DRY_RUN must be exactly 'true' or 'false' (got '$DRY_RUN')"
    [[ "$ON_DEMOTE_FAIL" != kill ]] || command -v systemctl > /dev/null 2>&1 || fdh_refuse "ON_DEMOTE_FAIL=kill needs systemctl"
    command -v systemctl > /dev/null 2>&1 || log_warn "systemctl not found: rule R is off - a restarted validator would be treated as a hung one"
    fdh_is_pubkey "$STAKED_PUBKEY" || fdh_refuse "STAKED_PUBKEY must be the staked identity's PUBLIC key, base58 of 32 bytes (got ${#STAKED_PUBKEY} characters)"
    u=$(fdh_pubkey_of_keyfile "$UNSTAKED_KEYPAIR") || fdh_refuse "UNSTAKED_KEYPAIR $UNSTAKED_KEYPAIR: $u"
    [[ "$u" != "$STAKED_PUBKEY" ]] || fdh_refuse "STAKED_PUBKEY is the key in UNSTAKED_KEYPAIR: the unstaked key must be another key"
    idk=$(fdh_config_identity_key "$FD_CONFIG") || fdh_refuse "FD_CONFIG $FD_CONFIG: $idk"
    [[ "$idk" == /* && "$idk" != *'{'* ]] || fdh_refuse "FD_CONFIG [paths] identity_key must be a literal absolute path (got '$idk')"
    i=$(fdh_pubkey_of_keyfile "$idk") || fdh_refuse "FD_CONFIG [paths] identity_key $idk: $i"
    [[ "$i" == "$u" ]] || fdh_refuse "UNSTAKED_KEYPAIR is not the validator's boot identity: FD_CONFIG [paths] identity_key holds ${i:0:4}…, UNSTAKED_KEYPAIR holds ${u:0:4}… - the validator must always boot unstaked"   # [identity_key check]
    FDH_UNSTAKED_PUBKEY=$u
}

fdh_bound() {   # sets FDH_B, the bound in seconds, and FDH_SLOTS, the margin the spare needs. The banner and --check use it.
    local m=$VOTE_STALL_SECS x
    for x in $ROOT_STALL_SECS $UNREADABLE_SECS $GAP_SECS $ARM_SECS; do (( x > m )) && m=$x; done
    FDH_B=$(( m + CHECK_INTERVAL + DEMOTE_TIMEOUT ))
    [[ "$ON_DEMOTE_FAIL" == kill ]] && FDH_B=$(( FDH_B + 2 + 2 ))     # [bound: kill] one read after a timed-out command, then the kill
    FDH_SLOTS=$(( 5 * FDH_B + 8 ))
}

fdh_banner() {
    local tg=empty dm="not set" kill_part=""
    fdh_bound
    [[ "$ON_DEMOTE_FAIL" == kill ]] && kill_part=" + 2 (one read) + 2 (the kill)"
    [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]] && tg="set"
    [[ -n "$HEARTBEAT_URL" ]] && dm="set"
    log_info "=== FD holder fence (solana-fd-holder.sh) v${FO_VERSION} starting ==="
    log_info "FD_BIN=$FD_BIN FD_CONFIG=$FD_CONFIG FD_UNIT=$FD_UNIT UNSTAKED_KEYPAIR=$UNSTAKED_KEYPAIR"
    log_info "staked ${STAKED_PUBKEY:0:4}… unstaked ${FDH_UNSTAKED_PUBKEY:0:4}… VOTE_PUBKEY=$VOTE_PUBKEY LOCAL_RPC=$LOCAL_RPC METRICS_URL=$METRICS_URL"
    log_info "CHECK_INTERVAL=$CHECK_INTERVAL VOTE_STALL_SECS=$VOTE_STALL_SECS ROOT_STALL_SECS=$ROOT_STALL_SECS UNREADABLE_SECS=$UNREADABLE_SECS GAP_SECS=$GAP_SECS ARM_SECS=$ARM_SECS DEMOTE_TIMEOUT=$DEMOTE_TIMEOUT"
    log_info "DRY_RUN=$DRY_RUN ON_DEMOTE_FAIL=$ON_DEMOTE_FAIL ALERT_THROTTLE=$ALERT_THROTTLE LOG_FILE=$LOG_FILE STATE_DIR=$STATE_DIR Telegram=$tg"
    log_info "dead-man's switch: $dm"
    log_info "bound B = max($VOTE_STALL_SECS, $ROOT_STALL_SECS, $UNREADABLE_SECS, $GAP_SECS, $ARM_SECS) + $CHECK_INTERVAL + $DEMOTE_TIMEOUT$kill_part = $FDH_B s: the spare needs AG_TAKE_MARGIN_SLOTS >= ceil(5 x B) + 8 = $FDH_SLOTS slots; a demote normally takes far less than DEMOTE_TIMEOUT ($DEMOTE_TIMEOUT s)"
    [[ "$ON_DEMOTE_FAIL" == page ]] && log_info "ON_DEMOTE_FAIL=page: B holds while set-identity answers within DEMOTE_TIMEOUT; a frozen validator cannot be demoted, but it cannot vote either, and the retried command works once it wakes"
    [[ "$DRY_RUN" == true ]] && log_warn "DRY_RUN=true: the fence only pages what it WOULD do; nothing is demoted"
    return 0
}

# ========================= READS (this host only, curl -m 2) =================
fdh_read_identity() {   # sets FDH_ID: staked | unstaked | other | unreadable
    local body id
    FDH_ID=unreadable
    body=$(curl -s -m 2 --noproxy '*' -X POST -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","id":1,"method":"getIdentity"}' "$LOCAL_RPC" 2>/dev/null 8>&-) || return 0
    id=$(printf '%s' "$body" | jq -r '.result.identity | strings' 2>/dev/null) || return 0
    [[ "$id" =~ $FDH_PUBKEY_RE ]] || return 0
    FDH_ID_PUBKEY=$id
    if [[ "$id" == "$STAKED_PUBKEY" ]]; then FDH_ID=staked
    elif [[ "$id" == "$FDH_UNSTAKED_PUBKEY" ]]; then FDH_ID=unstaked
    else FDH_ID=other
    fi
}

# Sets FDH_V FDH_F FDH_INADM FDH_RANK from the metrics text, "" when unreadable. A gauge is readable only when exactly one line
# reads '<name> <digits>' or '<name>{labels} <digits>', at most 20 digits, no leading zero.
fdh_parse_metrics() {
    local out
    out=$(printf '%s\n' "$1" | awk '
        BEGIN {
            name[1] = "replay_last_rewarded_vote_slot"; name[2] = "replay_root_slot"
            name[3] = "replay_is_vote_account_inadmissible"; name[4] = "votor_rank"
        }
        {
            for (i = 1; i <= 4; i++) {
                if (index($0, name[i]) != 1) continue
                rest = substr($0, length(name[i]) + 1)
                if (rest !~ /^([{][^}]*[}])? [0-9]+$/) continue
                sub(/^([{][^}]*[}])? /, "", rest)
                n[i]++; val[i] = rest
            }
        }
        END {
            for (i = 1; i <= 4; i++) {
                v = val[i] ""
                if (n[i] == 1 && length(v) <= 20 && (v == "0" || substr(v, 1, 1) != "0")) print v; else print "-"
            }
        }')
    { read -r FDH_V; read -r FDH_F; read -r FDH_INADM; read -r FDH_RANK; } <<< "$out"
    [[ "$FDH_V" == - ]] && FDH_V=""
    [[ "$FDH_F" == - ]] && FDH_F=""
    [[ "$FDH_INADM" == - ]] && FDH_INADM=""
    [[ "$FDH_RANK" == - ]] && FDH_RANK=""
    return 0
}

fdh_read_metrics() {
    local body
    body=$(curl -s -m 2 --noproxy '*' "$METRICS_URL" 2>/dev/null 8>&-) || body=""
    fdh_parse_metrics "$body"
}

fdh_read_main_pid() {   # sets FDH_MAIN_PID: FD_UNIT's MainPID as systemd gives it (0 = no main process), "" when it cannot be read
    local out re='^(0|[1-9][0-9]*)$'
    FDH_MAIN_PID=""
    command -v systemctl > /dev/null 2>&1 || return 0
    out=$(timeout -k 1 2 systemctl show -p MainPID --value "$FD_UNIT" 2>/dev/null 8>&-) || return 0
    [[ "$out" =~ $re ]] && FDH_MAIN_PID=$out
    return 0
}

fdh_gt() {   # is $1 > $2, both canonical decimal strings of up to 20 digits (bash arithmetic is signed 64-bit and cannot hold them all)
    (( ${#1} > ${#2} )) && return 0
    (( ${#1} < ${#2} )) && return 1
    [[ "$1" > "$2" ]]
}

# ========================= THE TENURE ========================================
fdh_new_tenure() {   # <now>: the node became staked
    fdh_reset_tenure
    FDH_LAST_KNOWN=staked
    FDH_TENURE_START=$1
    FDH_V_VAL=$FDH_V; FDH_F_VAL=$FDH_F
    FDH_V_RISE=$1; FDH_F_RISE=$1                                                    # [tenure: the timers start now]
    fdh_read_main_pid                                                               # rule R: which process holds it
    [[ "$FDH_MAIN_PID" != 0 ]] && FDH_HOLDER_PID=$FDH_MAIN_PID
    log_info "the node is staked: a new tenure, the stall timers start now (vote slot ${FDH_V:-unreadable}, root ${FDH_F:-unreadable}, MainPID of $FD_UNIT ${FDH_HOLDER_PID:-unknown})"
    [[ -n "$FDH_HOLDER_PID" ]] || log_warn "rule R is off for this tenure (MainPID of $FD_UNIT: ${FDH_MAIN_PID:-not readable}): a restarted validator would be treated as a hung one"
}

fdh_leave_staked() {   # <why>: everything is cleared; a node that is not staked never acts
    [[ "$FDH_LAST_KNOWN" == staked ]] && log_info "the node is not staked ($1): the fence is idle"
    rm -f -- "$STATE_DIR/tenure" 2>/dev/null 8>&-                                    # [leave: the saved tenure goes]
    fdh_reset_tenure
    FDH_LAST_KNOWN=not-staked
}

# Rule R: a restarted validator is not a hung holder. The staked key was only in the memory of the process that held it, and a
# (re)started validator boots unstaked (checked at start). So when FD_UNIT's MainPID is no longer the one the tenure began with
# (0, no main process, included), the tenure ends with a page: nothing is demoted, nothing is killed. No answer changes nothing.
fdh_rule_r() {
    local was="$FDH_HOLDER_PID" is
    [[ -n "$was" ]] || return 0                       # not staked, or the tenure began without a MainPID
    fdh_read_main_pid
    is=$FDH_MAIN_PID
    [[ -n "$is" ]] || return 0                                                      # [rule R: unread]
    [[ "$is" != "$was" ]] || return 0                                               # [rule R: compare]
    fdh_leave_staked "the validator restarted: MainPID of $FD_UNIT was $was, is now $is"
    fdh_page "FD HOLDER: VALIDATOR RESTARTED" "MainPID of $FD_UNIT was $was, is now $is: the process that held the staked identity is gone and a restarted validator boots unstaked; nothing was demoted or killed"
}

fdh_apply_identity() {   # <now>. An unreadable identity keeps what was last known.
    case "$FDH_ID" in
        staked)
            [[ "$FDH_LAST_KNOWN" == staked ]] || fdh_new_tenure "$1" ;;
        unstaked|other)
            [[ "$FDH_LAST_KNOWN" == not-staked ]] || fdh_leave_staked "it reads $FDH_ID"
            if [[ "$FDH_ID" == other ]] && fdh_due FDH_OTHER_PAGED_AT "$ALERT_THROTTLE" "$1"; then
                fdh_page "FD HOLDER: UNKNOWN IDENTITY" "the node runs ${FDH_ID_PUBKEY:0:4}…, neither the staked nor the unstaked key; the fence does not act on it - check STAKED_PUBKEY"
            fi ;;
    esac
}

# A rise is a value HIGHER than the last one read. A lower value is remembered and is no rise; an unreadable one changes nothing.
fdh_update_signals() {   # <now>
    if [[ -n "$FDH_V" ]]; then
        if [[ -n "$FDH_V_VAL" ]] && fdh_gt "$FDH_V" "$FDH_V_VAL"; then FDH_V_RISE=$1; FDH_V_ROSE=1; fi   # [rise: vote]
        FDH_V_VAL=$FDH_V
    fi
    if [[ -n "$FDH_F" ]]; then
        if [[ -n "$FDH_F_VAL" ]] && fdh_gt "$FDH_F" "$FDH_F_VAL"; then FDH_F_RISE=$1; fi                 # [rise: root]
        FDH_F_VAL=$FDH_F
    fi
    if [[ -n "$FDH_V" && -n "$FDH_F" ]]; then FDH_UNREADABLE_SINCE=""
    elif [[ -z "$FDH_UNREADABLE_SINCE" ]]; then FDH_UNREADABLE_SINCE=$1
    fi
}

# ========================= THE RUNGS =========================================
fdh_rungs() {   # <now>, only for a node last seen staked: at most one demote
    local now="$1" hold=""
    if [[ -n "$FDH_PENDING" ]]; then fdh_demote "$FDH_PENDING" "$now"; return 0; fi
    if [[ -n "$FDH_UNREADABLE_SINCE" ]] && (( now - FDH_UNREADABLE_SINCE >= UNREADABLE_SECS )); then            # [rung H]
        FDH_RUNG_TEXT="H: the vote or the root gauge unreadable for $(( now - FDH_UNREADABLE_SINCE )) s"
        fdh_demote H "$now"; return 0
    fi
    if (( (FDH_V_ROSE == 1 || now - FDH_TENURE_START >= ARM_SECS) && now - FDH_V_RISE >= VOTE_STALL_SECS )); then   # [rung V]
        [[ "$FDH_INADM" == 1 ]] && hold="the vote account is inadmissible"                                  # [hold: inadmissible]
        [[ "$FDH_RANK" == 18446744073709551615 ]] && hold="this node is not in the epoch's stake set"      # [hold: not ranked]
        if [[ -z "$hold" ]]; then
            FDH_RUNG_TEXT="V: no vote of ours in a reward certificate for $(( now - FDH_V_RISE )) s"
            fdh_demote V "$now"; return 0
        fi
        if fdh_due FDH_HELD_PAGED_AT "$ALERT_THROTTLE" "$now"; then
            fdh_page "FD HOLDER: VOTE STALL HELD" "no vote of ours in a reward certificate for $(( now - FDH_V_RISE )) s, but $hold: a demote would change nothing, so the fence does not demote"
        fi
    fi
    if (( now - FDH_F_RISE >= ROOT_STALL_SECS )); then                                                       # [rung F]
        FDH_RUNG_TEXT="F: the root has not advanced for $(( now - FDH_F_RISE )) s"
        fdh_demote F "$now"
    fi
    return 0
}

# ========================= THE DEMOTE ========================================
fdh_summary() {   # <now>: the last values, for the log and the pages
    local va=- fa=-
    [[ -n "$FDH_V_RISE" ]] && va="$(( $1 - FDH_V_RISE )) s ago"
    [[ -n "$FDH_F_RISE" ]] && fa="$(( $1 - FDH_F_RISE )) s ago"
    printf 'identity %s, vote slot %s (rose %s), root %s (rose %s)' "$FDH_ID" "${FDH_V_VAL:-unreadable}" "$va" "${FDH_F_VAL:-unreadable}" "$fa"
}

fdh_read_back() {   # <reads>: that many reads at most, 1 s apart: FDH_RB = unstaked | staked | other | unreadable
    local i
    FDH_RB=unreadable
    for (( i = 1; i <= $1; i++ )); do
        fdh_read_identity
        [[ "$FDH_ID" != unreadable ]] && FDH_RB=$FDH_ID
        [[ "$FDH_ID" == unstaked ]] && return 0
        (( i < $1 )) && sleep 1 8>&-
    done
    return 0
}

fdh_demote() {   # <rung> <now>: the log line first, then the act; pages go in the background
    local rung="$1" now="$2" outf rc t0 secs line reads outcome="" summary
    summary=$(fdh_summary "$now")
    if [[ "$DRY_RUN" == true ]]; then                                                                         # [dry run]
        if fdh_due FDH_DRY_PAGED_AT "$ALERT_THROTTLE" "$now"; then
            fdh_page "[DRY RUN] WOULD DEMOTE" "rung $FDH_RUNG_TEXT; $summary"
        fi
        return 0
    fi
    log_warn "DEMOTE - rung $FDH_RUNG_TEXT: set-identity to the unstaked key, timeout $DEMOTE_TIMEOUT s; $summary"
    # The command can run longer than a restarted fence lets a saved tenure age, so the demote is saved as pending before it,
    # and the tenure again as soon as it returns.
    FDH_PENDING=$rung                                                               # [pending before the command]
    fdh_save_tenure                                                                 # [save: before the command]
    outf="$STATE_DIR/set-identity.out"
    : 2>/dev/null > "$outf" || outf=/dev/null                       # an unwritable state directory must never stop the demote
    t0=$(mono_now)
    timeout -k 3 "$DEMOTE_TIMEOUT" "$FD_BIN" set-identity "$UNSTAKED_KEYPAIR" --config "$FD_CONFIG" > "$outf" 2>&1 < /dev/null 8>&-   # [the demote]
    rc=$?
    secs=$(( $(mono_now) - t0 ))
    fdh_save_tenure                                                                 # [save: after the command]
    if [[ "$outf" != /dev/null ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do log_info "set-identity: $line"; done < "$outf"
    fi
    log_info "set-identity: exit status $rc after $secs s"
    # A command that timed out: the validator is not answering, and three reads of it would cost B some 8 s. One is enough.
    reads=3
    [[ $rc -eq 124 || $rc -eq 137 ]] && reads=1                                       # [read-back: once after a timeout]
    fdh_read_back "$reads"
    if [[ "$FDH_RB" == unstaked ]]; then outcome="the identity reads back unstaked"                            # [read-back]
    elif [[ $rc -eq 0 && "$FDH_RB" == unreadable ]]; then outcome="unconfirmed: the command succeeded, the identity could not be read back"
    elif [[ "$FDH_RB" != staked && "$outf" != /dev/null ]] && grep -qF -e "already running as $FDH_UNSTAKED_PUBKEY" "$outf"; then outcome="it was already unstaked"
    fi
    if [[ -n "$outcome" ]]; then
        log_warn "DEMOTED: $outcome (rung $rung, the command took $secs s)"
        fdh_page "FD HOLDER DEMOTED" "rung $FDH_RUNG_TEXT; $outcome; the command took $secs s; $summary"
        fdh_leave_staked "demoted"
        return 0
    fi
    fdh_demote_failed "$rung" "$rc" "$secs" "$now"
}

fdh_demote_failed() {   # <rung> <exit status> <seconds> <now>
    local how="exit status $2" timed_out=0
    FDH_PENDING=$1                                          # retried every cycle until it works or a read says unstaked
    if [[ $2 -eq 124 || $2 -eq 137 ]]; then timed_out=1; how="timed out (exit status $2)"
    else FDH_OTHER_FAILS=$(( FDH_OTHER_FAILS + 1 ))
    fi
    log_error "DEMOTE FAILED: set-identity $how after $3 s, the identity reads $FDH_RB; retrying every cycle"
    if fdh_due FDH_FAIL_PAGED_AT "$FDH_FAIL_PAGE_SECS" "$4"; then
        fdh_page "FD HOLDER DEMOTE FAILED" "rung $FDH_RUNG_TEXT; set-identity $how after $3 s, the identity reads $FDH_RB; retrying every cycle"
    fi
    if [[ "$ON_DEMOTE_FAIL" == kill ]] && (( timed_out == 1 || FDH_OTHER_FAILS >= 2 )); then                  # [kill threshold]
        fdh_kill_unit "$4"
    fi
    return 0
}

fdh_cgroup_pids() {   # <cgroup directory>: every process in it and in the groups below it, on one line
    find "$1" -name cgroup.procs -exec cat {} + 2>/dev/null | tr '\n' ' '
}

# SIGKILL every process of FD_UNIT, then check for up to 10 s that those processes are gone. Never 'systemctl stop': systemd
# follows its SIGTERM with SIGCONT, which wakes a frozen validator while it still holds the staked identity. A new process of a
# restarted unit does not count against it; a unit in which no process was found proves nothing (a wrong FD_UNIT reads so).
fdh_kill_unit() {   # <now>
    local cg d dir="" before="" alive now_pids p i out
    cg=$(timeout -k 1 3 systemctl show -p ControlGroup --value "$FD_UNIT" 2>/dev/null 8>&-)
    if [[ -n "$cg" ]]; then
        for d in "$FDH_CGROUP_ROOT$cg" "$FDH_CGROUP_ROOT/systemd$cg"; do
            if [[ -f "$d/cgroup.procs" ]]; then dir=$d; break; fi
        done
    fi
    [[ -n "$dir" ]] && before=$(fdh_cgroup_pids "$dir")
    log_warn "KILL: systemctl kill --kill-whom=all -s SIGKILL $FD_UNIT (processes in its cgroup: ${before:-none found})"
    out=$(timeout -k 3 10 systemctl kill --kill-whom=all -s SIGKILL "$FD_UNIT" 2>&1 8>&-)                       # [the kill]
    [[ -n "$out" ]] && log_info "systemctl kill: $out"
    if [[ "$before" == *[0-9]* ]]; then
        for (( i = 0; i <= 10; i++ )); do
            now_pids=" $(fdh_cgroup_pids "$dir") "
            alive=""
            for p in $before; do [[ "$now_pids" == *" $p "* ]] && alive="$alive $p"; done
            if [[ -z "$alive" ]]; then
                log_warn "KILLED: every process that was in $FD_UNIT is gone"
                fdh_page "FD HOLDER KILLED" "rung $FDH_RUNG_TEXT; the demote did not work, so every process of $FD_UNIT got SIGKILL; the unit's Restart= brings the validator back on its unstaked identity"
                fdh_leave_staked "killed"
                return 0
            fi
            (( i < 10 )) && sleep 1 8>&-
        done
    fi
    log_error "KILL FAILED: could not confirm that the processes of $FD_UNIT are gone"
    if fdh_due FDH_KILLFAIL_PAGED_AT "$FDH_FAIL_PAGE_SECS" "$1"; then
        fdh_page "FD HOLDER KILL FAILED" "rung $FDH_RUNG_TEXT; the demote did not work and the kill of $FD_UNIT could not be confirmed - the node may still hold the staked identity: act now"
    fi
    return 1
}

# ========================= VIEWERS ===========================================
# A viewer is another process of FD_BIN: neither the validator (run, and its tiles run1) nor its setup (configure) nor a
# demote (set-identity). It maps the validator's memory; after a crash that memory comes back only when it is closed, so the
# restart fails with ENOMEM again and again. An entry of /proc that cannot be read is skipped. Nothing is ever signalled.
fdh_scan_viewers() {   # <FD_BIN> <proc root>: one line "<pid> <subcommand>" per viewer
    local real p exe a0 a1
    real=$(readlink -f -- "$1" 2>/dev/null) || real=$1
    for p in "$2"/[0-9]*; do
        exe=$(readlink -- "$p/exe" 2>/dev/null) || continue
        exe=${exe% (deleted)}                                                       # [viewer: a replaced binary]
        [[ "$exe" == "$1" || "$exe" == "$real" ]] || continue                        # [viewer: this binary]
        a0=""; a1=""
        { IFS= read -r -d '' a0; IFS= read -r -d '' a1; } 2>/dev/null < "$p/cmdline"
        [[ -n "$a0" ]] || continue
        case "$a1" in run|run1|configure|set-identity) continue ;; esac             # [viewer: not these]
        a1=${a1//[^A-Za-z0-9_.-]/?}
        printf '%s %s\n' "${p##*/}" "${a1:0:32}"
    done
}

# Sets FDH_VIEWERS. In a child bash under a time limit: reading another process's command line can block while that process
# hangs, and the fence's loop must not hang with it. Returns the child's status (not 0: the look did not finish).
fdh_find_viewers() {
    local out rc pid sub
    FDH_VIEWERS=""
    out=$(exec 8>&-; export -f fdh_scan_viewers; timeout -k 1 3 "$BASH" -c 'fdh_scan_viewers "$@"' _ "$FD_BIN" "$FDH_PROC_ROOT" 2>/dev/null)
    rc=$?
    while read -r pid sub; do
        [[ -n "$pid" ]] && FDH_VIEWERS="$FDH_VIEWERS${FDH_VIEWERS:+, }pid $pid (${sub:-no subcommand})"
    done <<< "$out"
    return $rc
}

fdh_viewer_watch() {   # <now>: while staked, once a minute - a page while a viewer is open, at most one per ALERT_THROTTLE
    local until_closed="it is closed"
    fdh_find_viewers || log_warn "the look for open viewers did not finish (exit status $?)"
    [[ -n "$FDH_VIEWERS" ]] || return 0
    fdh_due FDH_VIEWER_PAGED_AT "$ALERT_THROTTLE" "$1" || return 0                   # [viewer: throttle]
    [[ "$FDH_VIEWERS" == *", "* ]] && until_closed="they are closed"
    fdh_page "FD HOLDER: VIEWER OPEN" "$FDH_VIEWERS: the validator cannot restart after a crash until $until_closed"
}

# ========================= COULD IT DEMOTE? ==================================
# <FD_BIN> <FD_CONFIG> <the validator's directory in /proc>: one line - "same" when it runs FD_BIN with FD_CONFIG, the reason when it
# runs another binary or another config, nothing when that cannot be told. -ef compares files, not names: a link to FD_BIN is
# FD_BIN; a copy of it, or a binary replaced or deleted since the validator started, is not.
fdh_probe_running() {
    local exe a cfg="" next="" at bin=""
    if exe=$(readlink -- "$3/exe" 2>/dev/null); then
        [[ "$3/exe" -ef "$1" ]] || { printf 'the validator runs %s, not FD_BIN %s\n' "$exe" "$1"; return 0; }   # [ready: the running binary]
        bin=same
    fi
    while IFS= read -r -d '' a; do
        if [[ -n "$next" ]]; then cfg=$a; break; fi
        [[ "$a" == --config ]] && next=1
        [[ "$a" == --config=* ]] && { cfg=${a#--config=}; break; }                      # [ready: --config=X]
    done 2>/dev/null < "$3/cmdline"
    [[ -n "$cfg" ]] || return 0
    at=$cfg
    [[ "$cfg" == /* ]] || at=$3/cwd/$cfg                                                # [ready: a relative path]
    [[ "$at" -ef "$2" ]] || { printf 'the validator runs with %s, not FD_CONFIG %s\n' "$cfg" "$2"; return 0; }   # [ready: the running config]
    [[ "$bin" == same ]] && echo same
    return 0
}

fdh_readiness() {   # sets FDH_NOT_READY, the first reason a demote could fail ("" = none seen), and FDH_RUNS
    local out
    FDH_NOT_READY=""; FDH_RUNS=""
    if [[ ! -f "$FD_BIN" || ! -x "$FD_BIN" ]]; then FDH_NOT_READY="FD_BIN $FD_BIN is not an executable file"          # [ready: FD_BIN]
    elif [[ ! -f "$FD_CONFIG" || ! -r "$FD_CONFIG" ]]; then FDH_NOT_READY="FD_CONFIG $FD_CONFIG cannot be read"      # [ready: FD_CONFIG]
    elif [[ ! -f "$UNSTAKED_KEYPAIR" || ! -r "$UNSTAKED_KEYPAIR" ]]; then FDH_NOT_READY="UNSTAKED_KEYPAIR cannot be read"   # [ready: the key file]
    fi
    [[ -z "$FDH_NOT_READY" ]] || return 0
    fdh_read_main_pid
    [[ -n "$FDH_MAIN_PID" && "$FDH_MAIN_PID" != 0 ]] || return 0                    # [ready: no main process]
    # In a child under a time limit, like the look for viewers: reading a hung process's command line can block.
    out=$(exec 8>&-; export -f fdh_probe_running; timeout -k 1 3 "$BASH" -c 'fdh_probe_running "$@"' _ "$FD_BIN" "$FD_CONFIG" "$FDH_PROC_ROOT/$FDH_MAIN_PID" 2>/dev/null) || return 0
    case "$out" in
        same) FDH_RUNS=same ;;
        ?*) FDH_NOT_READY=$out ;;
    esac
}

# Once a minute, with the heartbeat, whatever the identity: an upgrade happens on an unstaked node, and a page then is better than one
# when the demote is due. It changes nothing else.
fdh_readiness_watch() {   # <now>: a page while it could not demote, at most one per ALERT_THROTTLE; one line when that is over
    local was=$FDH_NR_REASON
    fdh_readiness
    FDH_NR_REASON=$FDH_NOT_READY
    if [[ -z "$FDH_NOT_READY" ]]; then
        [[ -n "$was" ]] && log_info "CANNOT DEMOTE is over: no longer '$was'"       # [ready: over]
        return 0
    fi
    fdh_due FDH_NR_PAGED_AT "$ALERT_THROTTLE" "$1" || return 0                      # [ready: throttle]
    fdh_page "FD HOLDER: CANNOT DEMOTE" "$FDH_NOT_READY: a demote may fail. Correct fd-holder.env, then restart the fence"
}

# ========================= THE SAVED TENURE ==================================
# A fence that dies in the middle of a tenure (a crash, a restart of its unit) must not restart the clocks. At the end of every
# cycle of a node last seen staked (and around a demote command), the tenure goes to $STATE_DIR/tenure (on /run, so a reboot
# drops it); fdh_leave_staked removes it. A new file beside it, then mv, so that it is never half written. A write that fails
# changes nothing else.
fdh_save_tenure() {
    local f="$STATE_DIR/tenure" boot=""
    [[ "$FDH_LAST_KNOWN" == staked ]] || return 0                                   # [save: staked only]
    IFS= read -r boot 2>/dev/null < "$FDH_PROC_ROOT/sys/kernel/random/boot_id"
    { printf '%s=%s\n' boot "$boot" pid "${FDH_HOLDER_PID:-0}" saved "$(mono_now)" start "$FDH_TENURE_START" v "$FDH_V_VAL" \
          v_rise "$FDH_V_RISE" v_rose "$FDH_V_ROSE" f "$FDH_F_VAL" f_rise "$FDH_F_RISE" unreadable "${FDH_UNREADABLE_SINCE:--}" \
          pending "${FDH_PENDING:--}" > "$f.tmp" && mv -f -- "$f.tmp" "$f" 8>&-; } 2>/dev/null && return 0
    [[ -z "$FDH_SAVE_WARNED" ]] || return 0                                         # [save: one warning a tenure]
    FDH_SAVE_WARNED=1
    log_warn "cannot write the tenure file $f: if the fence restarts now, every timer starts from zero"
}

# Once, before the first cycle: the tenure of the fence that ran before is taken up when its file is complete and well formed, from
# this boot, about the validator process still running, and at most FDH_RESTORE_MAX_SECS old. An older file may hide a healthy
# stretch nobody saw, and then an old timer and one unreadable reading would demote a healthy node. Otherwise the fence starts
# anew, and the log says why. The file is parsed, never sourced: a value reaches bash arithmetic only after its form is checked.
fdh_restore_tenure() {
    local f="$STATE_DIR/tenure" key var line why="" i=0 cur="" now age
    local t_boot="" t_pid="" t_saved="" t_start="" t_v="" t_v_rise="" t_v_rose="" t_f="" t_f_rise="" t_unreadable="" t_pending=""
    local re_num='^(0|[1-9][0-9]{0,8})$' re_gauge='^(0|[1-9][0-9]{0,19})?$' re_boot='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    [[ -e "$f" ]] || return 0
    if [[ -f "$f" && -r "$f" ]]; then
        {
            for key in boot pid saved start v v_rise v_rose f f_rise unreadable pending; do
                i=$(( i + 1 )); line=""
                IFS= read -r line && [[ "$line" == "$key="* ]] || { why="line $i is not $key=..."; break; }
                printf -v "t_$key" '%s' "${line#*=}"
            done
            line=""
            [[ -z "$why" ]] && { IFS= read -r line || [[ -n "$line" ]]; } && why="it has more lines than the fence writes"
        } < "$f"
    else why="it is not a file that can be read"
    fi
    if [[ -z "$why" ]]; then
        for key in pid saved start v_rise f_rise; do
            var=t_$key
            [[ "${!var}" =~ $re_num ]] || why="the value of $key has the wrong form"                    # [restore: numbers]
        done
        [[ "$t_boot" =~ $re_boot ]] || why="the value of boot has the wrong form"
        [[ "$t_v" =~ $re_gauge ]] || why="the value of v has the wrong form"
        [[ "$t_f" =~ $re_gauge ]] || why="the value of f has the wrong form"
        [[ "$t_v_rose" == [01] ]] || why="the value of v_rose has the wrong form"
        [[ "$t_unreadable" == - || "$t_unreadable" =~ $re_num ]] || why="the value of unreadable has the wrong form"
        [[ "$t_pending" == [-GHVF] ]] || why="the value of pending has the wrong form"
    fi
    if [[ -z "$why" ]]; then
        IFS= read -r cur 2>/dev/null < "$FDH_PROC_ROOT/sys/kernel/random/boot_id"
        now=$(mono_now)
        age=$(( now - t_saved ))
        if [[ "$t_boot" != "$cur" ]]; then why="it is from another boot"
        elif (( t_pid == 0 )); then why="it names no MainPID of $FD_UNIT"
        elif (( age < 0 )); then why="it was saved in the future"
        elif (( age > FDH_RESTORE_MAX_SECS )); then why="it was saved $age s ago, more than $FDH_RESTORE_MAX_SECS s"
        else
            fdh_read_main_pid
            [[ "$FDH_MAIN_PID" == "$t_pid" ]] || why="the MainPID of $FD_UNIT is ${FDH_MAIN_PID:-not readable}, the tenure's was $t_pid"   # [restore: the same validator]
        fi
    fi
    if [[ -n "$why" ]]; then
        log_info "the saved tenure is not taken up: $why"
        return 0
    fi
    fdh_reset_tenure
    FDH_LAST_KNOWN=staked
    FDH_HOLDER_PID=$t_pid
    FDH_TENURE_START=$t_start
    FDH_V_VAL=$t_v; FDH_V_RISE=$t_v_rise; FDH_V_ROSE=$t_v_rose
    FDH_F_VAL=$t_f; FDH_F_RISE=$t_f_rise
    [[ "$t_unreadable" == - ]] || FDH_UNREADABLE_SINCE=$t_unreadable                   # [restore: unreadable]
    if [[ "$t_pending" != - ]]; then
        FDH_PENDING=$t_pending
        FDH_RUNG_TEXT="$t_pending: pending from before the fence restarted"
    fi
    log_info "the fence restarted after $age s: the tenure and its timers go on"      # FDH_CYCLE_END stays empty: G is about a frozen host
}

# ========================= ONE CYCLE =========================================
fdh_heartbeat() {   # <now>: one line a minute, after the rungs; with it, could it demote, and while staked, the look for viewers
    local tenure=- va=- fa=- holds=none
    fdh_due FDH_HB_AT 60 "$1" || return 0
    [[ "$FDH_LAST_KNOWN" == staked ]] && fdh_viewer_watch "$1"                      # [viewers: staked only]
    fdh_readiness_watch "$1"                                                        # [ready: whatever the identity]
    if [[ "$FDH_LAST_KNOWN" == staked ]]; then
        tenure="$(( $1 - FDH_TENURE_START )) s"
        va="$(( $1 - FDH_V_RISE )) s ago"
        fa="$(( $1 - FDH_F_RISE )) s ago"
    fi
    [[ "$FDH_INADM" == 1 ]] && holds="vote account inadmissible"
    [[ "$FDH_RANK" == 18446744073709551615 ]] && holds="not in the stake set"
    log_info "heartbeat: identity $FDH_ID (last seen $FDH_LAST_KNOWN), tenure $tenure, vote slot ${FDH_V:-unreadable} (rose $va), root ${FDH_F:-unreadable} (rose $fa), holds $holds, DRY_RUN=$DRY_RUN"
    fdh_deadman                                                                     # [dead-man: with the heartbeat]
}

fdh_cycle() {
    local t0 now
    t0=$(mono_now)
    [[ -n "$FDH_PENDING" ]] && fdh_rule_r             # a failed demote: before G, too, ask whether its target is still there
    if [[ "$FDH_LAST_KNOWN" == staked && -n "$FDH_CYCLE_END" ]] && (( t0 - FDH_CYCLE_END >= GAP_SECS )); then   # [rung G]
        FDH_RUNG_TEXT="G: $(( t0 - FDH_CYCLE_END )) s between two cycles (the host was frozen or suspended)"
        fdh_demote G "$t0"                                                          # decided before any read
    else
        fdh_read_identity
        fdh_read_metrics
        now=$(mono_now)
        fdh_apply_identity "$now"
        # Rule R, before the rungs: whenever the validator cannot be read, or a demote has failed.
        if [[ "$FDH_ID" == unreadable || -z "$FDH_V" || -z "$FDH_F" || -n "$FDH_PENDING" ]]; then fdh_rule_r; fi
        if [[ "$FDH_LAST_KNOWN" == staked ]]; then                                  # [staked check]
            fdh_update_signals "$now"
            fdh_rungs "$now"
        fi
    fi
    fdh_heartbeat "$(mono_now)"
    fdh_save_tenure                                                                 # [save: at the end of a cycle]
    FDH_CYCLE_END=$(mono_now)
}

# ========================= --check ===========================================
# One read-only pass, then exit: the daemon's env file and start checks, one read of the identity and of the metrics, MainPID,
# the viewers and the bound. It never takes the lock, writes to LOG_FILE or STATE_DIR, pages or demotes, whatever DRY_RUN says.
fdh_check() {
    local looked=yes viewers runs wrong=""
    log() { printf '%s: %s\n' "$1" "${*:2}" >&2; }                                   # [check: nothing into LOG_FILE]
    fdh_refuse() { printf 'NOT OK: %s\n' "$1"; exit 1; }                              # [check: no page]
    fdh_load_env
    fdh_startup_checks
    fdh_read_identity
    fdh_read_metrics
    fdh_read_main_pid
    fdh_readiness
    # Only root sees every process: as anyone else, "no viewer open" cannot be said.
    if [[ "$(id -u)" != 0 ]]; then looked=not-root                                    # [check: root]
    else fdh_find_viewers || looked=no
    fi
    if [[ -n "$FDH_VIEWERS" ]]; then viewers=$FDH_VIEWERS
    elif [[ $looked == yes ]]; then viewers=none
    elif [[ $looked == not-root ]]; then viewers="unknown (not root)"
    else viewers=unknown
    fi
    printf 'identity: %s\n' "$FDH_ID"
    printf 'replay_last_rewarded_vote_slot: %s\n' "${FDH_V:-unreadable}"
    printf 'replay_root_slot: %s\n' "${FDH_F:-unreadable}"
    printf 'replay_is_vote_account_inadmissible: %s\n' "${FDH_INADM:-unreadable}"
    printf 'votor_rank: %s\n' "${FDH_RANK:-unreadable}"
    printf 'MainPID of %s: %s\n' "$FD_UNIT" "${FDH_MAIN_PID:-unreadable}"
    printf 'viewers: %s\n' "$viewers"
    if [[ "$FDH_RUNS" == same ]]; then runs="the running validator's"; else runs=unknown; fi   # [check: binary and config]
    printf 'binary and config: %s\n' "$runs"
    fdh_bound
    printf 'B = %s s: the spare needs AG_TAKE_MARGIN_SLOTS >= %s\n' "$FDH_B" "$FDH_SLOTS"
    if [[ "$FDH_MAIN_PID" == 0 ]]; then wrong="FD_UNIT $FD_UNIT has no main process: is that the validator's unit, and is it running?"   # [check: no main process]
    elif [[ -n "$FDH_NOT_READY" ]]; then wrong=$FDH_NOT_READY                                                  # [check: cannot demote]
    elif [[ "$FDH_ID" == unreadable ]]; then wrong="the identity cannot be read (getIdentity on $LOCAL_RPC)"   # [check: identity]
    elif [[ "$FDH_ID" == other ]]; then wrong="the node runs ${FDH_ID_PUBKEY:0:4}…, neither STAKED_PUBKEY nor the unstaked key: the fence would not protect it"   # [check: other identity]
    elif [[ -z "$FDH_V" ]]; then wrong="the vote gauge replay_last_rewarded_vote_slot cannot be read ($METRICS_URL)"   # [check: vote gauge]
    elif [[ -z "$FDH_F" ]]; then wrong="the root gauge replay_root_slot cannot be read ($METRICS_URL)"        # [check: root gauge]
    elif [[ -n "$FDH_VIEWERS" ]]; then wrong="a viewer is open: $FDH_VIEWERS"                                 # [check: viewers]
    elif [[ $looked == not-root ]]; then wrong="not run as root, so an open viewer cannot be ruled out: run it with sudo"   # [check: not root]
    elif [[ $looked == no ]]; then wrong="the look for viewers did not finish"
    fi
    if [[ -n "$wrong" ]]; then
        printf 'CHECK NOT OK: %s\n' "$wrong"
        exit 1
    fi
    printf 'CHECK OK\n'
    exit 0
}

# ========================= --test-page =======================================
# One page to Telegram, for the operator at the installation: does a page reach the phone? The env file and nothing else - no
# start checks, no lock, no demote, nothing written to LOG_FILE.
fdh_test_page() {
    local f="${FD_HOLDER_ENV:-/opt/solana-failover/fd-holder.env}" rc
    log() { printf '%s: %s\n' "$1" "${*:2}" >&2; }                                   # [test page: nothing into LOG_FILE]
    fdh_load_env
    if [[ -z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID" ]]; then                # [test page: Telegram set]
        printf 'TEST PAGE NOT SENT: Telegram is not set in %s\n' "$f"
        exit 1
    fi
    FDH_TG_WHY=""
    fdh_page_now "FD HOLDER: TEST PAGE" "a test: the pages of the FD holder fence on this host arrive here"
    rc=$?
    if [[ $rc -eq 0 ]]; then                                                         # [test page: the answer]
        printf 'TEST PAGE SENT\n'
        exit 0
    fi
    printf 'TEST PAGE NOT SENT: %s\n' "${FDH_TG_WHY:-Telegram did not accept it}"
    exit 1
}

# ========================= SIGNALS AND THE LOOP ==============================
fdh_stop() { log_info "SIG$1: stopping; the fence changes nothing on its way out"; exit 0; }
fdh_install_traps() { trap 'fdh_stop TERM' TERM; trap 'fdh_stop INT' INT; }

fdh_loop() {
    while :; do
        fdh_cycle
        sleep "$CHECK_INTERVAL" 8>&- &          # no child may keep the lock: a killed daemon must be able to restart
        wait $!
    done
}

fdh_main() {   # no argument: the daemon; --check: one read-only look; --test-page: one page to Telegram
    case "$#:${1:-}" in
        0:) ;;
        1:--check) fdh_check ;;               # exits 0 or 1
        1:--test-page) fdh_test_page ;;       # exits 0 or 1
        *) printf 'usage: %s [--check|--test-page|--version]\n' "${0##*/}" >&2
           exit 2 ;;
    esac
    fdh_install_traps
    fdh_load_env
    fdh_single_instance           # exits 3 when another copy runs
    fdh_startup_checks            # exits 1 on a bad setting
    fdh_banner
    fdh_restore_tenure            # [restore: before the first cycle]
    fdh_loop
}

# ========================= MAIN LOOP ==========================================
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then fdh_main "$@"; fi
