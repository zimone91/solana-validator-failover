#!/bin/bash
# The holder fence for a full-Firedancer holder: solana-fd-holder.sh.
#
# Deterministic: a fake clock (the daemon reads time only through mono_now), fake reads (a curl function that answers getIdentity and the
# metrics from files), a fake FD_BIN that records its argv and returns what the scenario says, fake timeout / systemctl and a fake cgroup
# tree. No network, no root, no sleeping for real seconds (one case waits in tenths of a second for a real child shell to take a SIGTERM).
# Each scenario runs the daemon's real functions in its own subshell (the seam: everything above the loop marker) and each cause has its
# control - the same world without the cause does not act.
#   (1)  V: the vote gauge stops - a demote in the first cycle at or after VOTE_STALL_SECS from the last rise
#   (2)  V is not armed before the first rise; it arms by itself at ARM_SECS
#   (3)  V is held while the vote account is inadmissible or this node is not in the stake set; F still acts
#   (4)  F: the root stops
#   (5)  H: the metrics die; one good read restarts the count
#   (6)  G: a gap of GAP_SECS between two cycles demotes before any read; one second less does not
#   (7)  not staked, or never seen staked: every cause, no action; an unknown identity: a page, no action
#   (8)  a new tenure: a stall collected while unstaked does not demote
#   (9)  the identity unreadable while last seen staked: V and F still act
#   (10) the demote and its outcomes: success, unconfirmed, already running, failure then success, timeout, a read-back that stays staked
#   (11) ON_DEMOTE_FAIL: page never calls systemctl; kill after one timeout or two other failures, checked against the unit's cgroup
#   (12) DRY_RUN: no command at all, one page per ALERT_THROTTLE
#   (13) start refusals, one per knob rule; identity_key must be the unstaked key; a second instance
#   (14) the gauge parser
#   (15) SIGTERM: exit 0, no command
#   (16) the banner's bound and margin; the Telegram token never in an argument or a log; the heartbeat
#   (17) rule R: a validator whose MainPID changed (0 included) restarted - no demote, no kill; the same or an unreadable one - the rungs act
#   (18) --check: one read-only look - its lines, CHECK OK or CHECK NOT OK, the exit status; nothing run, written or paged
#   (19) a viewer (another process of FD_BIN) on a staked node: a page per ALERT_THROTTLE, never a signal
#   (20) the helpers: both parse; systemd/fd-holder-viewers-off on a fake process list closes viewers only while no FD runs; systemd/fd-holder-vh-boot
#        renames the boot identity's .bin.bak, or the .bin.swp of a switch cut short, to .bin, and nothing else
#   (21) a restarted fence goes on with the tenure from $STATE_DIR/tenure: every timer, a pending demote, rule R; a file too old,
#        from another boot, about another process, cut or malformed -> a fresh tenure, and the log says why
#   (22) --test-page: one page to Telegram; sent, refused, no network, not set; the token in no argument and no output
#   (23) the version: --version, the start banner, and the facts job's version step, which holds the fence to the daemons'
#   (24) could it demote: its files, and the running validator's binary and config; a page once a minute at most per throttle; --check
#   (25) HEARTBEAT_URL: fetched once a minute, in the background, the URL on curl's stdin and nowhere else
#   (26) the unit never gives up on the fence; a refusal at start waits 30 s, SIGTERM ends the wait
#
# harness: tests/lib/harness.sh - ok/bad + banners, paths, load_seam, mutate().
set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

title_banner "FD holder fence: the four rungs, the demote, kill, DRY_RUN, start refusals (solana-fd-holder.sh)"

FDH="$HARNESS_DIR/solana-fd-holder.sh"
if [[ ! -f "$FDH" ]]; then bad "(0) solana-fd-holder.sh is missing"; results_banner; fi
if "${BASH:-bash}" -n "$FDH" 2>/dev/null; then ok "(0) solana-fd-holder.sh parses on this bash ($BASH_VERSION)"; else bad "(0) solana-fd-holder.sh does not parse on this bash"; fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fdh.XXXXXX") && WORK=$(cd "$WORK" && pwd -P)   # canonical: macOS's TMPDIR ends in "/"
# (20) puts the vote-history folder under WORK, and systemd/fd-holder-vh-boot takes only a plain absolute path for it. With another one it
# refuses every scenario, and each of its mutants dies by that refusal, not by the rule it breaks.
WORK_FORM='^(/[A-Za-z0-9_-][A-Za-z0-9._-]*)+$'
[[ $WORK =~ $WORK_FORM ]] || { bad "(0) the work directory [$WORK] is not a path systemd/fd-holder-vh-boot takes - set TMPDIR to plain folder names (TMPDIR=${TMPDIR:-unset})"; rm -rf "$WORK"; results_banner; }

# synthetic identities: 31 '1's and one digit (32 characters, not an address-length literal); UPK is the all-zero key
UPK=11111111111111111111111111111111
SPK=11111111111111111111111111111112
OPK=11111111111111111111111111111113
ULONG_MAX=18446744073709551615
BOOT1=00000000-0000-4000-8000-000000000001   # this boot, and another one
BOOT2=00000000-0000-4000-8000-000000000002

# ── the world ─────────────────────────────────────────────────────────────────────────────────────────────────
# A sleep in a stand-in can outlive its scenario: a daemon stopped or killed in its pause leaves the pause's child running (on a host
# systemd ends it with the unit's cgroup), and so does a fetch that is still hanging when its scenario returns. Such a stand-in sleeps
# with nap, which writes its pid down, and world ends it.
nap() { sh -c 'echo $$ >> "$1"; exec sleep "$2"' nap "$FK/naps" "$1"; }   # to its caller a plain sleep: in the foreground a trap waits for its end
end_naps() { local p; [[ -f "$FK/naps" ]] || return 0; while read -r p; do command kill "$p" 2>/dev/null; done < "$FK/naps"; }
world() {   # world <daemon> <scenario> [args...] -> the scenario's verdict (its last output line: "pass: ..." or "FAIL: ...")
    local d="$1"; shift
    (
        trap - EXIT
        FK=$(mktemp -d "$WORK/w.XXXXXX") || { echo "FAIL: no world directory"; exit 0; }
        load_seam "$d" > /dev/null 2>&1 || { echo "FAIL: the daemon's functions did not load"; exit 0; }
        sim_setup
        "$@"
        end_naps
    ) 2> "$WORK/world.err" < /dev/null | tail -1
}
check() {   # check <label> <daemon> <scenario> [args...]
    local label="$1" r; shift
    r=$(world "$@")
    case "$r" in
        pass:*) ok "$label: ${r#pass: }" ;;
        *) bad "$label: ${r:-no verdict} $(head -3 "$WORK/world.err" 2>/dev/null | tr '\n' ' ' | cut -c1-200)" ;;
    esac
}
sim_setup() {
    mkdir -p "$FK/state" "$FK/proc/sys/kernel/random" "$FK/cg/system.slice/firebam.service"
    printf '%s\n' "$BOOT1" > "$FK/proc/sys/kernel/random/boot_id"
    printf '4242\n4243\n' > "$FK/cg/system.slice/firebam.service/cgroup.procs"
    cat > "$FK/fdbin" <<'EOS'
#!/bin/bash
d=${0%/*}
{ printf 'CALL'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$d/fdbin.calls"
printf 'fdbin\n' >> "$d/events"
[ -f "$d/fdbin.out" ] && cat "$d/fdbin.out"
[ -f "$d/fdbin.effect" ] && cp "$d/fdbin.effect" "$d/identity"
rc=0; [ -f "$d/fdbin.rc" ] && rc=$(cat "$d/fdbin.rc")
exit "$rc"
EOS
    chmod +x "$FK/fdbin"
    : > "$FK/config.toml"; : > "$FK/unstaked.json"   # FD_CONFIG and UNSTAKED_KEYPAIR are there: the fence can demote (24)
    echo unstaked > "$FK/fdbin.effect"          # by default the demote works
    echo staked > "$FK/identity"
    echo 1000 > "$FK/mainpid"                   # what systemctl answers for MainPID
    : > "$FK/events"; : > "$FK/pages"; : > "$FK/log"
    FD_BIN="$FK/fdbin"; FD_CONFIG="$FK/config.toml"; UNSTAKED_KEYPAIR="$FK/unstaked.json"; FD_UNIT=firebam.service
    STAKED_PUBKEY=$SPK; FDH_UNSTAKED_PUBKEY=$UPK; VOTE_PUBKEY=fake-vote-account
    LOCAL_RPC=http://127.0.0.1:8899; METRICS_URL=http://127.0.0.1:7999/metrics
    DRY_RUN=false; ON_DEMOTE_FAIL=page
    LOG_FILE="$FK/log"; STATE_DIR="$FK/state"; FDH_CGROUP_ROOT="$FK/cg"; FDH_PROC_ROOT="$FK/proc"
    TELEGRAM_BOT_TOKEN=fake-token; TELEGRAM_CHAT_ID=100
    T0=100000; SIM_NOW=$T0; FIRST=""
    V=1000; F=2000; INADM=0; RANK=7
    mono_now() { printf '%s' "$SIM_NOW"; }
    sleep() { :; }
    timeout() { printf '%s\n' "$*" >> "$FK/timeout.args"; shift 3; "$@"; }
    curl() { sim_curl "$@"; }
    systemctl() { sim_systemctl "$@"; }
    eval "$(declare -f fdh_send_telegram | sed '1s/^fdh_send_telegram /fdh_real_send_telegram /')"
    fdh_send_telegram() { printf '%s\n' "$1" >> "$FK/pages"; }
    write_metrics
}
sim_curl() {
    local u="" a st
    if [[ "$1" == -fsS ]]; then   # the dead-man's switch: its arguments and its config are kept; hb.rc fails it, hb.hang makes it hang
        printf '%s\n' "$*" >> "$FK/hb.argv"; cat >> "$FK/hb.stdin"
        [[ -f "$FK/hb.hang" ]] && nap "$(cat "$FK/hb.hang")"
        [[ -f "$FK/hb.rc" ]] && return "$(cat "$FK/hb.rc")"
        return 0
    fi
    for a in "$@"; do
        if [[ "$a" == --config ]]; then   # Telegram: accepted, unless tg.reply says otherwise or tg.rc makes curl fail
            printf '%s\n' "$*" >> "$FK/tg.argv"; cat >> "$FK/tg.stdin"
            [[ -f "$FK/tg.rc" ]] && return "$(cat "$FK/tg.rc")"
            if [[ -f "$FK/tg.reply" ]]; then cat "$FK/tg.reply"; else printf '{"ok":true,"result":{}}'; fi
            return 0
        fi
        case "$a" in http://*|https://*) u=$a ;; esac
    done
    printf 'curl %s\n' "$u" >> "$FK/events"
    case "$u" in
        "$LOCAL_RPC")
            st=$(cat "$FK/identity")
            if [[ -s "$FK/identity.next" ]]; then
                st=$(head -1 "$FK/identity.next"); tail -n +2 "$FK/identity.next" > "$FK/identity.next.tmp"; mv "$FK/identity.next.tmp" "$FK/identity.next"
            fi
            case "$st" in
                staked)   printf '{"jsonrpc":"2.0","result":{"identity":"%s"},"id":1}\n' "$SPK" ;;
                unstaked) printf '{"jsonrpc":"2.0","result":{"identity":"%s"},"id":1}\n' "$UPK" ;;
                other)    printf '{"jsonrpc":"2.0","result":{"identity":"%s"},"id":1}\n' "$OPK" ;;
                garbage)  printf '<html>busy</html>\n' ;;
                *)        return 28 ;;
            esac ;;
        "$METRICS_URL")
            [[ -f "$FK/metrics.down" ]] && return 7
            cat "$FK/metrics" ;;
        *) return 7 ;;
    esac
}
sim_systemctl() {
    printf '%s\n' "$*" >> "$FK/systemctl.calls"
    case "$1" in
        show)
            if [[ "$3" == MainPID ]]; then
                [[ -f "$FK/mainpid.fail" ]] && return 1
                cat "$FK/mainpid"
            else printf '/system.slice/firebam.service\n'
            fi ;;
        kill)
            [[ -f "$FK/kill.fails" ]] && return 0
            rm -f "$FK/cg/system.slice/firebam.service/cgroup.procs"
            [[ -f "$FK/kill.respawn" ]] && printf '5001\n' > "$FK/cg/system.slice/firebam.service/cgroup.procs"
            echo down > "$FK/identity" ;;
    esac
    return 0
}
mkproc() {   # mkproc <pid> <what /proc/<pid>/exe points at> <argv...>: one process of the fake list; the PIDs are above Linux's pid_max
    local d="$FK/proc/$1" exe="$2"; shift 2
    mkdir -p "$d" && ln -s "$exe" "$d/exe" && printf '%s\0' "$@" > "$d/cmdline"
}
write_metrics() {   # from V F INADM RANK ("" leaves the line out)
    {
        printf '# HELP replay_root_slot the root\n# TYPE replay_root_slot gauge\n'
        [[ -n "$V" ]] && printf 'replay_last_rewarded_vote_slot{kind="replay",kind_id="0"} %s\n' "$V"
        [[ -n "$F" ]] && printf 'replay_root_slot{kind="replay",kind_id="0"} %s\n' "$F"
        [[ -n "$INADM" ]] && printf 'replay_is_vote_account_inadmissible{kind="replay",kind_id="0"} %s\n' "$INADM"
        [[ -n "$RANK" ]] && printf 'votor_rank{kind="votor",kind_id="0"} %s\n' "$RANK"
    } > "$FK/metrics"
}
ncalls()  { local n; n=$(grep -c '^CALL' "$FK/fdbin.calls" 2>/dev/null); printf '%s' "${n:-0}"; }
nkill()   { local n; n=$(grep -c '^kill ' "$FK/systemctl.calls" 2>/dev/null); printf '%s' "${n:-0}"; }
nsysact() { local n; n=$(grep -c -v '^show ' "$FK/systemctl.calls" 2>/dev/null); printf '%s' "${n:-0}"; }
npage()   { local n; n=$(grep -c -x -F -e "$1" "$FK/pages" 2>/dev/null); printf '%s' "${n:-0}"; }   # pages whose title line is exactly $1
nerr()    { local n; n=$(grep -c '\[ERROR\]' "$FK/log" 2>/dev/null); printf '%s' "${n:-0}"; }
cyc()     { fdh_cycle; wait; SIM_NOW=$(( SIM_NOW + CHECK_INTERVAL )); }
drive() {   # drive <to> <hook>: a cycle every CHECK_INTERVAL while the offset is <= <to>; <hook> <offset> sets the world first; FIRST = offset of the first FD_BIN call
    local to="$1" hook="$2" o
    while :; do
        o=$(( SIM_NOW - T0 )); (( o > to )) && break
        "$hook" "$o"; write_metrics
        cyc
        [[ -z "$FIRST" && "$(ncalls)" != 0 ]] && FIRST=$o
    done
}

# hooks: both gauges rise every cycle / one stops after +40 / one never rises
h_rise()   { V=$(( 1000 + $1 )); F=$(( 2000 + $1 )); }
h_v_to40() { (( $1 <= 40 )) && V=$(( 1000 + $1 )); F=$(( 2000 + $1 )); }
h_f_to40() { V=$(( 1000 + $1 )); (( $1 <= 40 )) && F=$(( 2000 + $1 )); }
h_v_flat() { F=$(( 2000 + $1 )); }
h_f_flat() { V=$(( 1000 + $1 )); }

# ── (1) V ─────────────────────────────────────────────────────────────────────────────────────────────────────
s_v_stall() {
    drive 120 h_v_to40
    [[ "$FIRST" == 70 && "$(ncalls)" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && grep -q 'rung V' "$FK/pages" \
        && echo "pass: last vote rise at +40 s, demote (rung V) at +70 s, once" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 70), calls $(ncalls), DEMOTED pages $(npage "FD HOLDER DEMOTED")"
}
s_quiet() {   # every cause absent: both gauges rise every cycle for 300 s
    drive 300 h_rise
    [[ "$(ncalls)" == 0 && "$(nsysact)" == 0 && "$(grep -c . "$FK/pages")" == 0 ]] && echo "pass: both gauges rise every cycle for 300 s: no action, no page" \
        || echo "FAIL: calls $(ncalls), pages $(grep -c . "$FK/pages")"
}
# ── (2) arming ────────────────────────────────────────────────────────────────────────────────────────────────
s_arm_secs() {
    ARM_SECS=60
    drive 100 h_v_flat
    [[ "$FIRST" == 60 ]] && grep -q 'rung V' "$FK/pages" && echo "pass: the vote gauge never rises: nothing before ARM_SECS 60, demote at +60 s" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 60 = ARM_SECS)"
}
s_arm_default() {
    drive 100 h_v_flat
    [[ "$FIRST" == 30 ]] && grep -q 'rung V' "$FK/pages" && echo "pass: the default ARM_SECS is 30: the vote gauge never rises, demote at +30 s" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 30)"
}
s_arm_short() {
    ARM_SECS=20
    drive 80 h_v_flat
    [[ "$FIRST" == 30 ]] && echo "pass: ARM_SECS 20 under VOTE_STALL_SECS 30: demote at +30 s, not at +20" || echo "FAIL: first demote at ${FIRST:-never} (want 30)"
}
h_one_rise() { (( $1 >= 10 )) && V=1001; F=$(( 2000 + $1 )); }
s_arm_rise() {
    ARM_SECS=60
    drive 100 h_one_rise
    [[ "$FIRST" == 40 ]] && echo "pass: one rise at +10 s arms V: demote at +40 s, before ARM_SECS 60" || echo "FAIL: first demote at ${FIRST:-never} (want 40)"
}
h_lower() { if (( $1 <= 40 )); then V=$(( 5000 + $1 )); else V=$(( 5000 - $1 )); fi; F=$(( 2000 + $1 )); }
s_lower_is_no_rise() {
    drive 120 h_lower
    [[ "$FIRST" == 70 ]] && echo "pass: a vote gauge that only falls after +40 s is no rise: demote at +70 s" || echo "FAIL: first demote at ${FIRST:-never} (want 70)"
}
h_root_falls() { V=$(( 1000 + $1 )); if (( $1 <= 40 )); then F=$(( 5000 + $1 )); else F=$(( 5000 - $1 )); fi; }
s_root_falls() {
    drive 120 h_root_falls
    [[ "$FIRST" == 70 ]] && grep -q 'rung F' "$FK/pages" && echo "pass: a root that only falls after +40 s is no rise: demote at +70 s" || echo "FAIL: first demote at ${FIRST:-never} (want 70, rung F)"
}
# ── (3) holds ─────────────────────────────────────────────────────────────────────────────────────────────────
s_held() {   # s_held <INADM> <RANK> <label>: V's cause present, the hold must keep it quiet and page once per ALERT_THROTTLE
    INADM=$1; RANK=$2
    drive 200 h_v_to40
    [[ "$(ncalls)" == 0 && "$(npage "FD HOLDER: VOTE STALL HELD")" == 1 ]] && echo "pass: $3: no demote in 200 s, one page" \
        || echo "FAIL: $3: calls $(ncalls) (first at ${FIRST:-never}), held pages $(npage "FD HOLDER: VOTE STALL HELD")"
}
s_not_held() {   # s_not_held <INADM> <RANK> <label>: values that must NOT hold
    INADM=$1; RANK=$2
    drive 100 h_v_to40
    [[ "$FIRST" == 70 && "$(npage "FD HOLDER: VOTE STALL HELD")" == 0 ]] && echo "pass: $3: V demotes at +70 s" \
        || echo "FAIL: $3: first demote at ${FIRST:-never} (want 70)"
}
h_held_froot() { (( $1 <= 40 )) && V=$(( 1000 + $1 )); (( $1 <= 100 )) && F=$(( 2000 + $1 )); }
s_held_f_fires() {
    INADM=1
    drive 160 h_held_froot
    [[ "$FIRST" == 130 ]] && grep -q 'rung F' "$FK/pages" && echo "pass: V held, the root stops at +100 s: F demotes at +130 s" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 130, rung F)"
}
# ── (4) F ─────────────────────────────────────────────────────────────────────────────────────────────────────
s_f_stall() {
    drive 120 h_f_to40
    [[ "$FIRST" == 70 && "$(ncalls)" == 1 ]] && grep -q 'rung F' "$FK/pages" && echo "pass: last root rise at +40 s, demote (rung F) at +70 s, once" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 70), calls $(ncalls)"
}
# ── (5) H ─────────────────────────────────────────────────────────────────────────────────────────────────────
h_metrics_die()  { h_rise "$1"; if (( $1 >= 20 )); then : > "$FK/metrics.down"; else rm -f "$FK/metrics.down"; fi; }
h_metrics_flap() { h_metrics_die "$1"; (( $1 == 34 )) && rm -f "$FK/metrics.down"; }
h_vote_gone()    { h_rise "$1"; (( $1 >= 20 )) && V=""; }
s_h() {   # s_h <hook> <want> <label>   (the stall rungs set far away, so only H can fire)
    VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    drive 90 "$1"
    [[ "$FIRST" == "$2" ]] && grep -q 'rung H' "$FK/pages" && echo "pass: $3: demote (rung H) at +$2 s" || echo "FAIL: $3: first demote at ${FIRST:-never} (want $2, rung H)"
}
s_h_quiet() { VOTE_STALL_SECS=600; ROOT_STALL_SECS=600; drive 200 h_rise; [[ "$(ncalls)" == 0 ]] && echo "pass: metrics readable: no action" || echo "FAIL: calls $(ncalls)"; }
# ── (6) G ─────────────────────────────────────────────────────────────────────────────────────────────────────
s_gap() {   # s_gap <seconds>
    drive 20 h_rise
    local n0 first_event
    n0=$(( $(wc -l < "$FK/events") ))
    SIM_NOW=$(( FDH_CYCLE_END + $1 )); h_rise 60; write_metrics; cyc
    first_event=$(sed -n "$(( n0 + 1 ))p" "$FK/events")
    if (( $1 >= 30 )); then
        [[ "$(ncalls)" == 1 && "$first_event" == fdbin ]] && grep -q 'rung G' "$FK/pages" && echo "pass: a $1 s gap: demote (rung G) before any read" \
            || echo "FAIL: a $1 s gap: calls $(ncalls), first event of the cycle '$first_event'"
    else
        [[ "$(ncalls)" == 0 ]] && echo "pass: a $1 s gap: no action" || echo "FAIL: a $1 s gap: calls $(ncalls)"
    fi
}
# ── (7) not staked ────────────────────────────────────────────────────────────────────────────────────────────
h_all_bad() { V=1000; F=2000; INADM=0; if (( $1 >= 200 && $1 < 280 )); then : > "$FK/metrics.down"; else rm -f "$FK/metrics.down"; fi; }
all_causes() { drive 300 h_all_bad; SIM_NOW=$(( SIM_NOW + 100 )); cyc; }
s_idle() {   # s_idle <identity: unstaked|down> <label>
    ON_DEMOTE_FAIL=kill; echo "$1" > "$FK/identity"
    all_causes
    [[ "$(ncalls)" == 0 && "$(nsysact)" == 0 && "$(grep -c . "$FK/pages")" == 0 ]] && echo "pass: $2, with every cause: no command, no systemctl, no page" \
        || echo "FAIL: $2: calls $(ncalls), pages $(grep -c . "$FK/pages")"
}
s_same_causes_staked() {
    all_causes
    [[ "$(ncalls)" -ge 1 ]] && echo "pass: the same causes on a staked node act" || echo "FAIL: no demote on a staked node"
}
s_other() {
    echo other > "$FK/identity"
    all_causes
    [[ "$(ncalls)" == 0 && "$(npage "FD HOLDER: UNKNOWN IDENTITY")" == 1 ]] && echo "pass: an unknown identity: one page in 400 s, no command" \
        || echo "FAIL: calls $(ncalls), unknown-identity pages $(npage "FD HOLDER: UNKNOWN IDENTITY")"
}
# ── (8) tenure ────────────────────────────────────────────────────────────────────────────────────────────────
h_becomes_staked() { V=1000; F=2000; if (( $1 <= 100 )); then echo unstaked > "$FK/identity"; elif (( $1 == 102 )); then echo staked > "$FK/identity"; fi; }
s_new_tenure() {
    drive 200 h_becomes_staked
    [[ "$FIRST" == 132 ]] && echo "pass: both gauges frozen while unstaked, staked at +102 s: the first demote at +132 s, none from the old stall" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 132)"
}
h_two_tenures() { V=1000; F=2000; if (( $1 == 22 )); then echo unstaked > "$FK/identity"; elif (( $1 == 42 )); then echo staked > "$FK/identity"; fi; }
s_two_tenures() {
    drive 100 h_two_tenures
    [[ "$FIRST" == 72 ]] && echo "pass: staked 0-20 s, unstaked, staked again at +42 s: the first demote at +72 s" || echo "FAIL: first demote at ${FIRST:-never} (want 72)"
}
h_tenure_rising() { h_rise "$1"; if (( $1 <= 100 )); then echo unstaked > "$FK/identity"; elif (( $1 == 102 )); then echo staked > "$FK/identity"; fi; }
s_tenure_quiet() { drive 200 h_tenure_rising; [[ "$(ncalls)" == 0 ]] && echo "pass: becoming staked with rising gauges: no action" || echo "FAIL: calls $(ncalls)"; }
# ── (9) identity unreadable ───────────────────────────────────────────────────────────────────────────────────
h_id_gone_v()     { h_v_to40 "$1"; (( $1 == 20 )) && echo down > "$FK/identity"; }
h_id_gone_f()     { h_f_to40 "$1"; (( $1 == 20 )) && echo garbage > "$FK/identity"; }
h_id_gone_quiet() { h_rise "$1"; (( $1 == 20 )) && echo down > "$FK/identity"; }
s_id_gone() {   # s_id_gone <hook> <rung>
    drive 120 "$1"
    [[ "$FIRST" == 70 ]] && grep -q "rung $2" "$FK/pages" && echo "pass: the identity unreadable from +20 s: rung $2 still demotes at +70 s" \
        || echo "FAIL: rung $2: first demote at ${FIRST:-never} (want 70)"
}
s_id_gone_quiet() { drive 200 h_id_gone_quiet; [[ "$(ncalls)" == 0 ]] && echo "pass: identity unreadable, gauges rising: no action" || echo "FAIL: calls $(ncalls)"; }
# ── (10) outcomes ─────────────────────────────────────────────────────────────────────────────────────────────
s_out_ok() {
    ROOT_STALL_SECS=10; drive 60 h_f_flat
    local want="CALL [set-identity] [$UNSTAKED_KEYPAIR] [--config] [$FD_CONFIG]" t
    t=$(grep -F -e " $FD_BIN set-identity " "$FK/timeout.args")
    [[ "$FIRST" == 10 && "$(ncalls)" == 1 && "$(cat "$FK/fdbin.calls")" == "$want" && "$t" == "-k 3 10 $FD_BIN set-identity "* && "$(npage "FD HOLDER DEMOTED")" == 1 ]] \
        && echo "pass: success: exact argv under 'timeout -k 3 10', one DEMOTED page, no second attempt" \
        || echo "FAIL: first ${FIRST:-never}, calls $(ncalls) [$(head -1 "$FK/fdbin.calls" 2>/dev/null)], timeout [$t]"
}
s_out_unconfirmed() {
    ROOT_STALL_SECS=10; echo down > "$FK/fdbin.effect"; drive 60 h_f_flat
    [[ "$(ncalls)" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && grep -q 'unconfirmed' "$FK/pages" \
        && echo "pass: exit 0, identity unreadable after: DEMOTED, saying unconfirmed" || echo "FAIL: calls $(ncalls), DEMOTED $(npage "FD HOLDER DEMOTED")"
}
s_out_already() {
    ROOT_STALL_SECS=10; echo down > "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    printf 'ERR  set-identity: already running as %s\n' "$UPK" > "$FK/fdbin.out"
    drive 60 h_f_flat
    [[ "$(ncalls)" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && grep -q 'already unstaked' "$FK/pages" && grep -q 'set-identity: ERR  set-identity: already running as' "$FK/log" \
        && echo "pass: 'already running as <unstaked>': DEMOTED; the output is logged line by line" || echo "FAIL: calls $(ncalls), DEMOTED $(npage "FD HOLDER DEMOTED")"
}
h_ok_at18() { h_f_flat "$1"; if (( $1 == 18 )); then echo unstaked > "$FK/fdbin.effect"; rm -f "$FK/fdbin.rc"; fi; }
s_out_retry() {
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    drive 60 h_ok_at18
    [[ "$(ncalls)" == 5 && "$(npage "FD HOLDER DEMOTE FAILED")" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 && "$(nsysact)" == 0 ]] \
        && echo "pass: failures at +10..+16 retried every cycle, success at +18: 5 attempts, one FAILED page, one DEMOTED" \
        || echo "FAIL: calls $(ncalls) (want 5), FAILED pages $(npage "FD HOLDER DEMOTE FAILED"), DEMOTED $(npage "FD HOLDER DEMOTED")"
}
s_out_timeout() {
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 124 > "$FK/fdbin.rc"
    drive 80 h_f_flat
    [[ "$(ncalls)" == 36 && "$(npage "FD HOLDER DEMOTE FAILED")" == 2 && "$(npage "FD HOLDER DEMOTED")" == 0 ]] \
        && echo "pass: timeouts (exit 124): an attempt in every cycle +10..+80 (36), a FAILED page at most every 60 s (2)" \
        || echo "FAIL: calls $(ncalls) (want 36), FAILED pages $(npage "FD HOLDER DEMOTE FAILED")"
}
s_out_still_staked() {
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"
    drive 30 h_f_flat
    [[ "$(ncalls)" == 11 && "$(npage "FD HOLDER DEMOTED")" == 0 && "$(npage "FD HOLDER DEMOTE FAILED")" == 1 ]] \
        && echo "pass: exit 0 but the identity reads back staked: a failure, retried every cycle" \
        || echo "FAIL: calls $(ncalls) (want 11), DEMOTED pages $(npage "FD HOLDER DEMOTED")"
}
s_out_already_but_staked() {
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    printf 'ERR  set-identity: already running as %s\n' "$UPK" > "$FK/fdbin.out"
    drive 12 h_f_flat
    [[ "$(ncalls)" == 2 && "$(npage "FD HOLDER DEMOTED")" == 0 ]] && echo "pass: 'already running' but the node reads back staked: not believed, retried" \
        || echo "FAIL: calls $(ncalls), DEMOTED pages $(npage "FD HOLDER DEMOTED")"
}
h_readback() { h_f_flat "$1"; (( $1 == 10 )) && printf 'staked\ndown\ndown\nunstaked\n' > "$FK/identity.next"; }
s_out_readback_third() {
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"
    drive 10 h_readback
    [[ "$(ncalls)" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && echo "pass: the read-back answers unstaked on its third try: DEMOTED" \
        || echo "FAIL: calls $(ncalls), DEMOTED $(npage "FD HOLDER DEMOTED")"
}
rb_reads() { awk '/^fdbin$/ { n = 0; ran = 1; next } ran && $0 == "curl http://127.0.0.1:8899" { n++ } END { print n + 0 }' "$FK/events"; }   # identity reads after FD_BIN
s_reads_after() {   # s_reads_after <FD_BIN's exit status> <reads>: the demote does not take; how often is the identity read back?
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo "$1" > "$FK/fdbin.rc"
    drive 10 h_f_flat
    [[ "$(ncalls)" == 1 && "$(rb_reads)" == "$2" ]] && echo "pass: set-identity ends with status $1: the identity is read back $2 time(s)" \
        || echo "FAIL: status $1: FD_BIN calls $(ncalls), reads after the command $(rb_reads) (want $2)"
}
s_timeout_but_done() {   # the command hangs after it did its work: the one read says unstaked
    ROOT_STALL_SECS=10; echo 124 > "$FK/fdbin.rc"
    drive 20 h_f_flat
    [[ "$(ncalls)" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 && "$(npage "FD HOLDER DEMOTE FAILED")" == 0 ]] \
        && echo "pass: a command that timed out, the one read says unstaked: DEMOTED" || echo "FAIL: calls $(ncalls), DEMOTED $(npage "FD HOLDER DEMOTED")"
}
# ── (11) ON_DEMOTE_FAIL ───────────────────────────────────────────────────────────────────────────────────────
s_page_never_kills() {
    ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 124 > "$FK/fdbin.rc"
    drive 30 h_f_flat
    [[ "$(ncalls)" -ge 5 && "$(nsysact)" == 0 ]] && echo "pass: page: $(ncalls) timed-out attempts, systemctl never asked to act" || echo "FAIL: calls $(ncalls), systemctl actions $(nsysact)"
}
s_kill_after_timeout() {   # s_kill_after_timeout <rc>
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo "$1" > "$FK/fdbin.rc"
    drive 10 h_f_flat
    local k0 want="kill --kill-whom=all -s SIGKILL firebam.service"
    k0=$(grep -v '^show ' "$FK/systemctl.calls" 2>/dev/null)
    drive 60 h_f_flat
    [[ "$k0" == "$want" && "$(nsysact)" == 1 && "$(ncalls)" == 1 && "$(npage "FD HOLDER KILLED")" == 1 && "$(npage "FD HOLDER KILL FAILED")" == 0 ]] \
        && grep -q -x -F -e '-k 1 3 systemctl show -p ControlGroup --value firebam.service' "$FK/timeout.args" \
        && echo "pass: kill: after ONE attempt that timed out (exit $1): '$want', verified, KILLED; nothing more" \
        || echo "FAIL: systemctl [$k0] actions $(nsysact), calls $(ncalls), KILLED $(npage "FD HOLDER KILLED"), KILL FAILED $(npage "FD HOLDER KILL FAILED")"
}
s_kill_after_two() {
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    drive 10 h_f_flat; local after_one; after_one=$(nkill)
    drive 12 h_f_flat; local after_two; after_two=$(nkill)
    [[ "$after_one" == 0 && "$after_two" == 1 && "$(npage "FD HOLDER KILLED")" == 1 ]] && echo "pass: kill: not after one other failure, after the second" \
        || echo "FAIL: kills after 1 attempt $after_one (want 0), after 2 $after_two (want 1)"
}
h_ok_at12() { h_f_flat "$1"; if (( $1 == 12 )); then echo unstaked > "$FK/fdbin.effect"; rm -f "$FK/fdbin.rc"; fi; }
s_kill_not_after_one() {
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    drive 40 h_ok_at12
    [[ "$(nsysact)" == 0 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && echo "pass: kill: one failure then a success: systemctl never asked to act" || echo "FAIL: systemctl actions $(nsysact)"
}
s_kill_fails() {
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 124 > "$FK/fdbin.rc"; : > "$FK/kill.fails"
    drive 20 h_f_flat
    [[ "$(npage "FD HOLDER KILL FAILED")" == 1 && "$(npage "FD HOLDER KILLED")" == 0 && "$(ncalls)" == 6 && "$(nkill)" == 6 ]] \
        && echo "pass: kill: the processes stay: KILL FAILED, and the next cycles demote and kill again" \
        || echo "FAIL: KILL FAILED $(npage "FD HOLDER KILL FAILED"), calls $(ncalls) (want 6), kills $(nkill)"
}
s_kill_nothing_seen() {
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 124 > "$FK/fdbin.rc"
    : > "$FK/cg/system.slice/firebam.service/cgroup.procs"
    drive 10 h_f_flat
    [[ "$(npage "FD HOLDER KILL FAILED")" == 1 && "$(npage "FD HOLDER KILLED")" == 0 ]] && echo "pass: kill: no process seen in the unit's cgroup: nothing proven, KILL FAILED (a wrong FD_UNIT cannot read as killed)" \
        || echo "FAIL: KILLED $(npage "FD HOLDER KILLED"), KILL FAILED $(npage "FD HOLDER KILL FAILED")"
}
s_kill_respawn() {
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 124 > "$FK/fdbin.rc"; : > "$FK/kill.respawn"
    drive 10 h_f_flat
    [[ "$(npage "FD HOLDER KILLED")" == 1 ]] && echo "pass: kill: the unit restarts at once with new processes: the old ones are gone, KILLED" \
        || echo "FAIL: KILLED $(npage "FD HOLDER KILLED"), KILL FAILED $(npage "FD HOLDER KILL FAILED")"
}
# ── (12) DRY_RUN ──────────────────────────────────────────────────────────────────────────────────────────────
s_dry() {
    DRY_RUN=true; ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; ALERT_THROTTLE=60
    drive 150 h_f_flat
    [[ "$(ncalls)" == 0 && "$(nsysact)" == 0 && "$(npage "[DRY RUN] WOULD DEMOTE")" == 3 ]] && echo "pass: DRY_RUN: no command, no systemctl; WOULD DEMOTE at +10, +70, +130 s" \
        || echo "FAIL: calls $(ncalls), systemctl actions $(nsysact), WOULD DEMOTE pages $(npage "[DRY RUN] WOULD DEMOTE")"
}
s_dry_quiet() { DRY_RUN=true; drive 200 h_rise; [[ "$(grep -c . "$FK/pages")" == 0 ]] && echo "pass: DRY_RUN with no cause: no page" || echo "FAIL: a page"; }
# ── (13) start ────────────────────────────────────────────────────────────────────────────────────────────────
start_world() {   # a valid configuration, the key helpers faked (the real ones are checked below where python3 can run them)
    command -v python3 > /dev/null 2>&1 || python3() { return 1; }   # the start checks look for it; the faked helpers below never run it
    : > "$FK/config.toml"; : > "$FK/unstaked.json"; : > "$FK/identity.json"; echo "$UPK" > "$FK/identity.pub"
    fdh_pubkey_of_keyfile() {
        if [[ "$1" == "$FK/unstaked.json" ]]; then echo "$UPK"; elif [[ "$1" == "$FK/identity.json" ]]; then cat "$FK/identity.pub"
        else echo "not a readable keypair file"; return 1; fi
    }
    fdh_config_identity_key() { echo "$FK/identity.json"; }
    fdh_is_pubkey() { local re='^[1-9A-HJ-NP-Za-km-z]{32,44}$'; [[ "$1" =~ $re ]]; }
}
s_start_accepts() {   # s_start_accepts [assignment...]
    start_world
    local a; for a in "$@"; do eval "$a"; done
    ( fdh_startup_checks ) > /dev/null 2>&1; local rc=$?
    [[ $rc == 0 && "$(nerr)" == 0 ]] && echo "pass: accepted ($*)" || echo "FAIL: refused ($*): $(grep '\[ERROR\]' "$FK/log" | cut -c1-160)"
}
s_start_refuses() {   # s_start_refuses <name the error must carry> <assignment...>
    start_world
    local named="$1" a; shift
    for a in "$@"; do eval "$a"; done
    ( fdh_startup_checks ) > /dev/null 2>&1; local rc=$? e
    e=$(grep '\[ERROR\]' "$FK/log")
    [[ $rc == 1 && "$(nerr)" == 1 && "$e" == *"$named"* && "$(npage "FD HOLDER REFUSED TO START")" == 1 ]] \
        && echo "pass: exit 1, one ERROR naming $named, one page" \
        || echo "FAIL: rc $rc, ERROR lines $(nerr), pages $(npage "FD HOLDER REFUSED TO START"): $(echo "$e" | cut -c1-160)"
}
mkkey() {   # mkkey <file> <byte>: a synthetic 64-byte keypair, all zeros but the last byte, so its public key is 31 '1's and one base58 digit
    local i
    { printf '['; for (( i = 0; i < 63; i++ )); do printf '0,'; done; printf '%s]\n' "$2"; } > "$1"
}
s_real_keys() {   # s_real_keys <variant> [name]: the REAL key and TOML helpers (python3 -I)
    FDH_UNSTAKED_PUBKEY=""   # the start checks must derive it
    mkkey "$FK/unstaked.json" 0; mkkey "$FK/identity.json" 0
    printf '[paths]\n  identity_key = "%s"\n  ledger = "/mnt/ledger"\n' "$FK/identity.json" > "$FK/config.toml"
    case "$1" in
        good) : ;;
        mismatch) mkkey "$FK/identity.json" 1 ;;
        staked-as-unstaked) mkkey "$FK/unstaked.json" 1; mkkey "$FK/identity.json" 1 ;;
        no-identity-key) printf '[paths]\n  ledger = "/mnt/ledger"\n' > "$FK/config.toml" ;;
        bad-toml) printf '[paths\n' > "$FK/config.toml" ;;
        short-key) printf '[1,2,3]\n' > "$FK/unstaked.json" ;;
        templated-path) printf '[paths]\n  identity_key = "/home/{user}/identity.json"\n' > "$FK/config.toml" ;;
        staked-not-32) STAKED_PUBKEY=1111111111111111111111111111111 ;;
    esac
    ( fdh_startup_checks && printf '%s\n' "$FDH_UNSTAKED_PUBKEY" > "$FK/derived" ) > /dev/null 2>&1; local rc=$? e
    e=$(grep '\[ERROR\]' "$FK/log")
    if [[ "$1" == good ]]; then
        [[ $rc == 0 && "$(cat "$FK/derived" 2>/dev/null)" == "$UPK" ]] && ! grep -q '0,0,0' "$FK/log" \
            && echo "pass: the key files and config.toml read: the unstaked pubkey derived, identity_key matches, no key bytes logged" \
            || echo "FAIL: rc $rc derived '$(cat "$FK/derived" 2>/dev/null)' $(echo "$e" | cut -c1-160)"
    else
        [[ $rc == 1 && "$(nerr)" == 1 && "$e" == *"$2"* ]] && ! grep -q '0,0,0' "$FK/log" && echo "pass: refused, naming $2" \
            || echo "FAIL: rc $rc: $(echo "$e" | cut -c1-200)"
    fi
}
s_real_is_pubkey() {
    local r=""
    fdh_is_pubkey "$SPK" || r="$r 32-bytes-refused"
    fdh_is_pubkey 1111111111111111111111111111111 && r="$r 31-bytes-accepted"
    fdh_is_pubkey 111111111111111111111111111111111 && r="$r 33-bytes-accepted"
    fdh_is_pubkey 1111111111111111111111111111110 && r="$r non-base58-accepted"
    [[ -z "$r" ]] && echo "pass: STAKED_PUBKEY must be base58 of exactly 32 bytes" || echo "FAIL:$r"
}
s_second_instance() {
    exec 7>>"$STATE_DIR/.fd-holder.lock"
    flock -n 7 || { echo "FAIL: the test could not take the lock"; return; }
    ( fdh_single_instance ) > /dev/null 2>&1; local rc=$?
    exec 7>&-
    [[ $rc == 3 && "$(npage "FD HOLDER SECOND INSTANCE REFUSED")" == 1 ]] && echo "pass: the lock held: exit 3, one page" || echo "FAIL: rc $rc, pages $(npage "FD HOLDER SECOND INSTANCE REFUSED")"
}
s_first_instance() {
    ( fdh_single_instance ) > /dev/null 2>&1; local rc=$?
    [[ $rc == 0 && "$(grep -c . "$FK/pages")" == 0 ]] && echo "pass: the lock free: the daemon goes on" || echo "FAIL: rc $rc"
}
s_lock_dies_with_daemon() {   # the daemon killed during its pause: the pause's child must not keep the lock, or the restart exits 3 and is not retried
    ( trap - EXIT
      sleep() { nap 2; }
      fdh_single_instance
      fdh_loop ) > /dev/null 2>&1 &
    local pid=$! i
    for (( i = 0; i < 100; i++ )); do grep -q 'curl' "$FK/events" 2>/dev/null && break; command sleep 0.1; done
    command sleep 0.5
    kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    if ( exec 7>>"$STATE_DIR/.fd-holder.lock"; flock -n 7 ); then echo "pass: the daemon killed mid-pause: its lock is free at once"
    else echo "FAIL: the lock is still held after the daemon died (a child of the pause inherited it)"; fi
}
# ── (14) the parser ───────────────────────────────────────────────────────────────────────────────────────────
s_parse() {
    local r="" n=0
    t() { n=$(( n + 1 )); fdh_parse_metrics "$2"; [[ "$FDH_F" == "$3" ]] || r="$r [$1: got '$FDH_F', want '$3']"; }
    t labelled 'replay_root_slot{kind="replay",kind_id="0"} 474546810' 474546810
    t unlabelled 'replay_root_slot 474546810' 474546810
    t help-lines $'# HELP replay_root_slot x\n# TYPE replay_root_slot gauge\nreplay_root_slot{kind="replay",kind_id="0"} 7' 7
    t no-line 'replay_reset_slot 5' ''
    t two-lines $'replay_root_slot{kind="a"} 5\nreplay_root_slot{kind="b"} 6' ''
    t labelled-and-unlabelled $'replay_root_slot{kind="a"} 5\nreplay_root_slot 5' ''
    t float 'replay_root_slot 5.5' ''
    t negative 'replay_root_slot -5' ''
    t word 'replay_root_slot NaN' ''
    t with-timestamp 'replay_root_slot 5 1700000000' ''
    t leading-zero 'replay_root_slot 007' ''
    t zero 'replay_root_slot 0' 0
    t twenty-digits 'replay_root_slot 18446744073709551615' 18446744073709551615
    t twentyone-digits 'replay_root_slot 184467440737095516150' ''
    t longer-name 'replay_root_slot_total 9' ''
    fdh_parse_metrics $'replay_last_rewarded_vote_slot 11\nreplay_root_slot 12\nreplay_is_vote_account_inadmissible 1\nvotor_rank 18446744073709551615'
    [[ "$FDH_V|$FDH_F|$FDH_INADM|$FDH_RANK" == "11|12|1|18446744073709551615" ]] || r="$r [all four: $FDH_V|$FDH_F|$FDH_INADM|$FDH_RANK]"
    fdh_gt 10 9 || r="$r [10>9]"; fdh_gt 9 10 && r="$r [9>10]"; fdh_gt 9 9 && r="$r [9>9]"
    fdh_gt 18446744073709551615 18446744073709551614 || r="$r [u64 max]"; fdh_gt 10000000000000000000 9999999999999999999 || r="$r [20 vs 19 digits]"
    [[ -z "$r" ]] && echo "pass: $n gauge shapes and string comparison of 20-digit values" || echo "FAIL:$r"
}
# ── (15) SIGTERM ──────────────────────────────────────────────────────────────────────────────────────────────
s_sigterm() {   # sent while the loop is in its pause: bash 5.2 can lose a TERM that arrives inside a $( ) (docs/SAFETY.md, Known bash behaviour)
    ( trap - EXIT
      sleep() { nap 2; }
      fdh_install_traps
      fdh_loop ) > /dev/null 2>&1 &
    local pid=$! i rc
    for (( i = 0; i < 100; i++ )); do grep -q 'heartbeat:' "$FK/log" 2>/dev/null && break; command sleep 0.1; done   # the first cycle ended
    command sleep 0.3
    kill -0 "$pid" 2>/dev/null || { echo "FAIL: the loop was not running"; return; }
    kill -TERM "$pid"
    for (( i = 0; i < 50; i++ )); do kill -0 "$pid" 2>/dev/null || break; command sleep 0.1; done
    if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid"; wait "$pid" 2>/dev/null; echo "FAIL: still running 5 s after SIGTERM"; return; fi
    wait "$pid"; rc=$?
    [[ $rc == 0 && "$(grep -c 'SIGTERM' "$FK/log")" == 1 && "$(ncalls)" == 0 ]] && echo "pass: SIGTERM to the running loop: one log line, exit 0, no command" \
        || echo "FAIL: rc $rc, SIGTERM lines $(grep -c 'SIGTERM' "$FK/log"), calls $(ncalls)"
}
# ── (16) banner, token, heartbeat ─────────────────────────────────────────────────────────────────────────────
s_banner() {
    fdh_banner
    local l; l=$(grep 'bound B' "$FK/log")
    [[ "$l" == *"max(30, 30, 30, 30, 30) + 2 + 10 = 42 s"* && "$l" == *"= 218 slots"* && "$l" == *"far less than DEMOTE_TIMEOUT"* ]] \
        && grep -q 'ARM_SECS=30 ' "$FK/log" \
        && grep -q 'DRY_RUN=false ON_DEMOTE_FAIL=page' "$FK/log" && grep -q 'staked 1111… unstaked 1111…' "$FK/log" && ! grep -q "$SPK" "$FK/log" && ! grep -q 'fake-token' "$FK/log" \
        && grep -q 'ON_DEMOTE_FAIL=page: B holds while set-identity answers within DEMOTE_TIMEOUT; a frozen validator cannot be demoted' "$FK/log" \
        && echo "pass: banner: B = 42 s and margin 218 slots in one line, what page's B rests on, pubkeys cut to 4, no token" \
        || echo "FAIL: $(echo "$l" | cut -c1-220)"
}
s_banner_kill() {
    ON_DEMOTE_FAIL=kill
    fdh_banner
    local l; l=$(grep 'bound B' "$FK/log")
    [[ "$l" == *"max(30, 30, 30, 30, 30) + 2 + 10 + 2 (one read) + 2 (the kill) = 46 s"* && "$l" == *"= 238 slots"* ]] && ! grep -q 'B holds while set-identity answers' "$FK/log" \
        && echo "pass: ON_DEMOTE_FAIL=kill: 4 s more for one read and the kill - B = 46 s, margin 238" || echo "FAIL: $(echo "$l" | cut -c1-220)"
}
s_banner_arm() {
    ARM_SECS=90
    fdh_banner
    local l; l=$(grep 'bound B' "$FK/log")
    [[ "$l" == *"max(30, 30, 30, 30, 90) + 2 + 10 = 102 s"* && "$l" == *"= 518 slots"* ]] && echo "pass: ARM_SECS is part of the bound: 90 gives B = 102 s, margin 518" \
        || echo "FAIL: $(echo "$l" | cut -c1-220)"
}
s_token() {
    TELEGRAM_BOT_TOKEN='123456:AAfake-token-value'; ROOT_STALL_SECS=10
    fdh_send_telegram() { fdh_real_send_telegram "$@"; }
    drive 12 h_f_flat
    wait
    grep -q "bot$TELEGRAM_BOT_TOKEN/sendMessage" "$FK/tg.stdin" 2>/dev/null && ! grep -q "$TELEGRAM_BOT_TOKEN" "$FK/tg.argv" "$FK/log" "$FK/fdbin.calls" 2>/dev/null \
        && grep -q 'FD HOLDER DEMOTED' "$FK/tg.argv" \
        && echo "pass: the page went to Telegram with the token only on curl's stdin: not in an argument, not in the log" \
        || echo "FAIL: stdin $(grep -c . "$FK/tg.stdin" 2>/dev/null), token in argv/log: $(grep -l "$TELEGRAM_BOT_TOKEN" "$FK/tg.argv" "$FK/log" 2>/dev/null | tr '\n' ' ')"
}
s_heartbeat() {
    drive 150 h_rise
    local n; n=$(grep -c 'heartbeat:' "$FK/log")
    [[ "$n" == 3 ]] && grep 'heartbeat:' "$FK/log" | tail -1 | grep -q 'identity staked.*tenure 120 s.*vote slot 1120.*root 2120.*DRY_RUN=false' \
        && echo "pass: one heartbeat a minute (3 in 150 s) with identity, tenure, gauges and DRY_RUN" \
        || echo "FAIL: heartbeats $n: $(grep 'heartbeat:' "$FK/log" | tail -1 | cut -c1-200)"
}
# ── (17) rule R: a restarted validator is not a hung holder ───────────────────────────────────────────────────
# From +20 s the validator answers nothing (no RPC, no metrics). What systemd says about its MainPID decides: another number, 0
# included, means that process is gone - nothing to demote; the same number, or no answer, means it hangs - H demotes.
nrestarted()   { npage "FD HOLDER: VALIDATOR RESTARTED"; }
h_silent()     { h_rise "$1"; if (( $1 >= 20 )); then echo down > "$FK/identity"; : > "$FK/metrics.down"; fi; }
h_restarts()   { h_silent "$1"; (( $1 == 30 )) && echo 2000 > "$FK/mainpid"; }
h_exits()      { h_silent "$1"; (( $1 == 30 )) && echo 0 > "$FK/mainpid"; }
h_pid_fails()  { h_silent "$1"; (( $1 == 20 )) && : > "$FK/mainpid.fail"; }
h_pid_empty()  { h_silent "$1"; (( $1 == 20 )) && : > "$FK/mainpid"; }
s_r_gone() {   # s_r_gone <hook> <label>: no demote, no kill
    ON_DEMOTE_FAIL=kill; VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    drive 120 "$1"
    [[ "$(ncalls)" == 0 && "$(nsysact)" == 0 && "$(nrestarted)" == 1 ]] && grep -q 'MainPID of firebam.service was 1000, is now' "$FK/log" \
        && echo "pass: $2: no demote and no kill in 120 s, one VALIDATOR RESTARTED page" \
        || echo "FAIL: $2: calls $(ncalls) (first at ${FIRST:-never}), systemctl actions $(nsysact), RESTARTED pages $(nrestarted)"
}
s_r_hung() {   # s_r_hung <hook> <label>: H acts at +50 s, 30 s after the silence began
    VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    drive 90 "$1"
    [[ "$FIRST" == 50 && "$(nrestarted)" == 0 ]] && grep -q 'rung H' "$FK/pages" \
        && echo "pass: $2: H demotes at +50 s" \
        || echo "FAIL: $2: first demote at ${FIRST:-never} (want 50, rung H), RESTARTED pages $(nrestarted)"
}
s_r_off() {   # s_r_off <MainPID when the tenure begins>: no usable MainPID - the rule is off for that tenure
    echo "$1" > "$FK/mainpid"
    VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    drive 90 h_restarts
    [[ "$FIRST" == 50 && "$(nrestarted)" == 0 ]] && grep -q 'rule R is off for this tenure' "$FK/log" \
        && echo "pass: MainPID '$1' when the tenure began: the rule is off, H demotes at +50 s, and the log says so" \
        || echo "FAIL: MainPID '$1' at the start: first demote at ${FIRST:-never} (want 50), RESTARTED pages $(nrestarted)"
}
h_back_then_silent() {   # restarts at +30, staked again as the new process at +60, silent again from +80
    h_rise "$1"
    (( $1 == 30 )) && echo 2000 > "$FK/mainpid"
    if (( $1 >= 20 && $1 < 60 )) || (( $1 >= 80 )); then echo down > "$FK/identity"; : > "$FK/metrics.down"
    else echo staked > "$FK/identity"; rm -f "$FK/metrics.down"
    fi
}
s_r_next_tenure() {
    VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    drive 130 h_back_then_silent
    [[ "$FIRST" == 110 && "$(nrestarted)" == 1 ]] && echo "pass: the next tenure belongs to the new process: when it hangs, H demotes at +110 s" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 110), RESTARTED pages $(nrestarted)"
}
h_restart_at12() { h_f_flat "$1"; (( $1 == 12 )) && echo 2000 > "$FK/mainpid"; }
s_r_pending() {   # s_r_pending <hook>: kill mode, the demote fails at +10 s
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    drive 20 "$1"
    if [[ "$1" == h_restart_at12 ]]; then
        [[ "$(ncalls)" == 1 && "$(nkill)" == 0 && "$(nrestarted)" == 1 ]] \
            && echo "pass: restarted after a failed demote: no second attempt and NO kill" \
            || echo "FAIL: calls $(ncalls) (want 1), kills $(nkill) (want 0), RESTARTED pages $(nrestarted)"
    else
        [[ "$(nkill)" == 1 && "$(nrestarted)" == 0 ]] && echo "pass: the same MainPID: the second failure kills" \
            || echo "FAIL: kills $(nkill) (want 1), RESTARTED pages $(nrestarted)"
    fi
}
s_r_pending_gap() {   # s_r_pending_gap <MainPID after the freeze>: a demote failed, then the host freezes for 40 s
    ON_DEMOTE_FAIL=kill; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    drive 10 h_f_flat
    SIM_NOW=$(( FDH_CYCLE_END + 40 )); echo "$1" > "$FK/mainpid"; cyc
    if [[ "$1" != 1000 ]]; then
        [[ "$(ncalls)" == 1 && "$(nkill)" == 0 && "$(nrestarted)" == 1 ]] \
            && echo "pass: restarted during a freeze after a failed demote: rule R comes before G - no demote, no kill" \
            || echo "FAIL: calls $(ncalls) (want 1), kills $(nkill) (want 0), RESTARTED pages $(nrestarted)"
    else
        [[ "$(ncalls)" == 2 && "$(nkill)" == 1 && "$(nrestarted)" == 0 ]] && grep -q 'rung G' "$FK/pages" \
            && echo "pass: the same MainPID after the freeze: G demotes, and the second failure kills" \
            || echo "FAIL: calls $(ncalls) (want 2), kills $(nkill) (want 1), RESTARTED pages $(nrestarted)"
    fi
}
s_r_asks_when_blind() {
    fdh_readiness_watch() { :; }   # it reads MainPID once a minute (24): off here, this is about rule R
    drive 300 h_rise
    local n; n=$(grep -c 'show -p MainPID' "$FK/systemctl.calls")
    [[ "$n" == 1 ]] && grep -q -x -F -e '-k 1 2 systemctl show -p MainPID --value firebam.service' "$FK/timeout.args" \
        && echo "pass: a healthy tenure reads MainPID once, when it begins, under 'timeout -k 1 2'" \
        || echo "FAIL: MainPID read $n times in 300 s (want 1)"
}
no_systemctl() { command() { [[ "$2" != systemctl ]] && builtin command "$@"; }; }
s_r_no_systemctl() { no_systemctl; s_r_hung h_restarts "no systemctl on the host"; }
s_r_start_no_systemctl() {
    start_world; no_systemctl
    ( fdh_startup_checks ) > /dev/null 2>&1; local rc=$?
    [[ $rc == 0 && "$(nerr)" == 0 ]] && grep -q 'WARN.*systemctl not found: rule R is off' "$FK/log" \
        && echo "pass: no systemctl: the daemon starts, with a warning that rule R is off" \
        || echo "FAIL: rc $rc, ERROR lines $(nerr)"
}

# ── (18) --check: one read-only look ──────────────────────────────────────────────────────────────────────────
# The env file names a log and a state directory of its own: after the look neither exists, FD_BIN was not run, nobody was paged.
run_check() {   # run_check [argument...] (none: --check): fdh_main in a subshell, as uid SIM_UID (root); stdout, stderr and CK_RC kept
    printf 'LOG_FILE=%q\nSTATE_DIR=%q\n%s\n' "$FK/check.log" "$FK/check.state" "${CK_ENV:-}" > "$FK/check.env"
    [[ $# -gt 0 ]] || set -- --check
    ( FD_HOLDER_ENV="$FK/check.env"; id() { printf '%s\n' "${SIM_UID:-0}"; }; fdh_loop() { exit 99; }; fdh_main "$@" ) > "$FK/out" 2> "$FK/err"   # 99: it ran the daemon
    CK_RC=$?
}
ck_untouched() { [[ "$(ncalls)" == 0 && "$(nsysact)" == 0 && ! -e "$FK/check.log" && ! -e "$FK/check.state" && ! -s "$FK/log" && ! -s "$FK/pages" && ! -e "$FK/tg.argv" ]]; }
ck_why() {
    printf 'exit %s, last line [%s], FD_BIN calls %s, LOG_FILE %s, STATE_DIR %s, pages %s' "$CK_RC" "$(tail -1 "$FK/out" | cut -c1-120)" "$(ncalls)" \
        "$([[ -e "$FK/check.log" || -s "$FK/log" ]] && echo written || echo untouched)" "$([[ -e "$FK/check.state" ]] && echo made || echo untouched)" "$(grep -c . "$FK/pages")"
}
s_check_ok() {
    start_world
    mkproc 1000 "$FK/fdbin" firedancer run --config "$FK/config.toml"   # FD_UNIT's main process, on the fence's binary and config
    run_check
    local want='identity: staked
replay_last_rewarded_vote_slot: 1000
replay_root_slot: 2000
replay_is_vote_account_inadmissible: 0
votor_rank: 7
MainPID of firebam.service: 1000
viewers: none
binary and config: the running validator'"'"'s
B = 42 s: the spare needs AG_TAKE_MARGIN_SLOTS >= 218
CHECK OK'
    [[ $CK_RC == 0 && "$(cat "$FK/out")" == "$want" ]] && ck_untouched && echo "pass: all readable, no viewer, the validator's binary and config: the ten lines, CHECK OK, exit 0; nothing run, written or paged" \
        || echo "FAIL: $(ck_why): $(tr '\n' '|' < "$FK/out" | cut -c1-240)"
}
s_check_unknown() {   # nothing readable about the main process: no reason, and it says so
    start_world
    run_check
    [[ $CK_RC == 0 && "$(grep -c -x -F -e 'binary and config: unknown' "$FK/out")" == 1 && "$(tail -1 "$FK/out")" == "CHECK OK" ]] && ck_untouched \
        && echo "pass: the main process cannot be looked at: 'binary and config: unknown', CHECK OK" || echo "FAIL: $(ck_why): $(grep '^binary' "$FK/out" | cut -c1-80)"
}
s_check_not_ok() {   # s_check_not_ok <setup> <a line that must be there> <how the last line goes on after "CHECK NOT OK: ">
    start_world
    eval "$1"; write_metrics
    run_check
    [[ $CK_RC == 1 && "$(grep -c -x -F -e "$2" "$FK/out")" == 1 && "$(tail -1 "$FK/out")" == "CHECK NOT OK: $3"* ]] && ck_untouched \
        && echo "pass: '$2', then 'CHECK NOT OK: $3...', exit 1; nothing run, written or paged" \
        || echo "FAIL: $(ck_why): want '$2' and 'CHECK NOT OK: $3...'"
}
s_check_bad_setting() {
    start_world
    CK_ENV=CHECK_INTERVAL=9
    run_check
    [[ $CK_RC == 1 && "$(cat "$FK/out")" == "NOT OK: CHECK_INTERVAL must be at most 5 (got 9)" ]] && ck_untouched \
        && echo "pass: a bad setting: the one line 'NOT OK: CHECK_INTERVAL ...', exit 1; no page, nothing written" \
        || echo "FAIL: $(ck_why): $(tr '\n' '|' < "$FK/out" | cut -c1-160)"
}
s_check_other() {   # an identity the fence does not know: it would not protect this node
    start_world; echo other > "$FK/identity"
    run_check
    [[ $CK_RC == 1 && "$(head -1 "$FK/out")" == "identity: other" && "$(tail -1 "$FK/out")" == "CHECK NOT OK: the node runs 1111…, neither STAKED_PUBKEY nor the unstaked key"* ]] && ck_untouched \
        && echo "pass: identity: other -> CHECK NOT OK, the key cut to 4 characters, exit 1" || echo "FAIL: $(ck_why)"
}
s_check_not_root() {   # as another user, other users' processes cannot be read: "no viewer" cannot be said
    start_world; SIM_UID=1000
    run_check
    [[ $CK_RC == 1 && "$(grep -c -x -F -e 'viewers: unknown (not root)' "$FK/out")" == 1 && "$(tail -1 "$FK/out")" == "CHECK NOT OK: not run as root"* ]] && ck_untouched \
        && echo "pass: not root: 'viewers: unknown (not root)', CHECK NOT OK, exit 1" || echo "FAIL: $(ck_why): $(grep '^viewers' "$FK/out" | cut -c1-80)"
}
s_check_unstaked() {
    start_world; echo unstaked > "$FK/identity"
    run_check
    [[ $CK_RC == 0 && "$(head -1 "$FK/out")" == "identity: unstaked" && "$(tail -1 "$FK/out")" == "CHECK OK" ]] && ck_untouched \
        && echo "pass: an unstaked node with everything readable: CHECK OK" || echo "FAIL: $(ck_why)"
}
s_check_kill() {   # the same bound as the banner's
    start_world
    CK_ENV=ON_DEMOTE_FAIL=kill
    run_check
    [[ $CK_RC == 0 && "$(grep -c -x -F -e 'B = 46 s: the spare needs AG_TAKE_MARGIN_SLOTS >= 238' "$FK/out")" == 1 ]] && ck_untouched \
        && echo "pass: ON_DEMOTE_FAIL=kill: B = 46 s, the spare needs 238" || echo "FAIL: $(ck_why): $(grep '^B = ' "$FK/out" | cut -c1-80)"
}
s_check_no_systemctl() {   # a warning the start checks log must go to stderr, never into LOG_FILE
    start_world; no_systemctl
    run_check
    [[ $CK_RC == 0 && "$(grep -c -x -F -e 'MainPID of firebam.service: unreadable' "$FK/out")" == 1 ]] && grep -q 'WARN: systemctl not found' "$FK/err" && ck_untouched \
        && echo "pass: no systemctl: MainPID unreadable, CHECK OK; the warning on stderr, nothing in LOG_FILE" || echo "FAIL: $(ck_why)"
}
s_usage() {   # s_usage <argument...>
    start_world
    run_check "$@"
    [[ $CK_RC == 2 && ! -s "$FK/out" && "$(grep -c . "$FK/err")" == 1 ]] && grep -q '^usage: .* \[--check|--test-page|--version\]$' "$FK/err" && ck_untouched \
        && echo "pass: '$*': one usage line on stderr, exit 2, nothing else" || echo "FAIL: '$*': $(ck_why), stderr [$(head -2 "$FK/err" | tr '\n' ' ' | cut -c1-120)]"
}
s_no_argument() {   # no argument is the daemon, as before: the lock, the start checks, the banner, the loop
    start_world
    printf 'LOG_FILE=%q\nSTATE_DIR=%q\n' "$FK/check.log" "$FK/check.state" > "$FK/check.env"
    ( FD_HOLDER_ENV="$FK/check.env"; fdh_loop() { echo looped > "$FK/looped"; exit 0; }; fdh_main ) > /dev/null 2>&1
    [[ -f "$FK/looped" ]] && grep -q -F "FD holder fence (solana-fd-holder.sh) v$FO_VERSION starting" "$FK/check.log" \
        && echo "pass: no argument: the daemon - its banner in LOG_FILE, then the loop" || echo "FAIL: the loop was $([[ -f "$FK/looped" ]] && echo reached || echo not reached)"
}
# ── (19) viewers ──────────────────────────────────────────────────────────────────────────────────────────────
nviewer() { npage "FD HOLDER: VIEWER OPEN"; }
nscan() { local n; n=$(grep -c -e ' -c fdh_scan_viewers ' "$FK/timeout.args" 2>/dev/null); printf '%s' "${n:-0}"; }
s_viewer_paged() {   # a `watch` open the whole time: a page at once, then one per ALERT_THROTTLE; never signalled
    mkproc 4200001 "$FD_BIN" "$FD_BIN" watch --config "$FD_CONFIG"
    ALERT_THROTTLE=120
    kill() { printf '%s\n' "$*" >> "$FK/signals"; }
    drive 300 h_rise
    [[ "$(nviewer)" == 3 && "$(ncalls)" == 0 && ! -e "$FK/signals" ]] && grep -q 'pid 4200001 (watch): the validator cannot restart after a crash until it is closed' "$FK/pages" \
        && echo "pass: a viewer open for 300 s, ALERT_THROTTLE 120: 3 pages naming its pid and subcommand; never signalled" \
        || echo "FAIL: viewer pages $(nviewer) (want 3), signals [$(cat "$FK/signals" 2>/dev/null | tr '\n' ' ')]"
}
s_viewer_sub() {   # s_viewer_sub <subcommand>: the validator, its tiles, its setup and a demote are not viewers
    mkproc 4200002 "$FD_BIN" "$FD_BIN" "$1" --config "$FD_CONFIG"
    drive 130 h_rise
    [[ "$(grep -c . "$FK/pages")" == 0 ]] && echo "pass: FD_BIN running '$1' is not a viewer: no page" || echo "FAIL: FD_BIN running '$1': viewer pages $(nviewer)"
}
s_viewer_other_binary() {
    : > "$FK/otherbin"; mkproc 4200003 "$FK/otherbin" "$FK/otherbin" watch
    drive 130 h_rise
    [[ "$(grep -c . "$FK/pages")" == 0 ]] && echo "pass: another binary running 'watch': no page" || echo "FAIL: another binary: viewer pages $(nviewer)"
}
s_viewer_idle() {   # s_viewer_idle <identity>: looked for only while staked
    mkproc 4200001 "$FD_BIN" "$FD_BIN" watch
    echo "$1" > "$FK/identity"
    drive 130 h_rise
    [[ "$(nviewer)" == 0 && "$(nscan)" == 0 ]] && echo "pass: identity $1: a viewer is not even looked for" || echo "FAIL: identity $1: looked $(nscan) times, viewer pages $(nviewer)"
}
s_viewer_once_a_minute() {
    drive 150 h_rise
    [[ "$(nscan)" == 3 ]] && grep -q -e '^-k 1 3 .* -c fdh_scan_viewers ' "$FK/timeout.args" \
        && echo "pass: looked for once a minute, with the heartbeat (3 times in 150 s), in a child under 'timeout -k 1 3'" || echo "FAIL: looked $(nscan) times (want 3) $(head -1 "$FK/timeout.args" | cut -c1-80)"
}
s_viewer_deleted() {   # the binary was replaced (an upgrade) under an open viewer: /proc names it "<path> (deleted)"
    mkproc 4200004 "$FD_BIN (deleted)" "$FD_BIN" watch
    drive 10 h_rise
    [[ "$(nviewer)" == 1 ]] && echo "pass: a viewer of a replaced binary, '... (deleted)', is still a viewer" || echo "FAIL: viewer pages $(nviewer)"
}
s_viewer_symlink() {   # FD_BIN is a symlink: /proc names the file behind it
    ln -s "$FD_BIN" "$FK/current"
    local real; real=$(readlink -f -- "$FK/current")
    FD_BIN="$FK/current"
    mkproc 4200005 "$real" firedancer watch
    drive 10 h_rise
    [[ "$(nviewer)" == 1 ]] && echo "pass: FD_BIN a symlink, the process shows the file behind it: a viewer" || echo "FAIL: viewer pages $(nviewer)"
}
s_viewer_two() {
    mkproc 4200001 "$FD_BIN" firedancer watch
    mkproc 4200006 "$FD_BIN" firedancer monitor
    drive 10 h_rise
    [[ "$(nviewer)" == 1 ]] && grep -q 'pid 4200001 (watch), pid 4200006 (monitor): the validator cannot restart after a crash until they are closed' "$FK/pages" \
        && echo "pass: two viewers: one page naming both" || echo "FAIL: viewer pages $(nviewer): $(grep -m1 'pid 42' "$FK/pages" | cut -c1-160)"
}
s_viewer_unreadable() {   # entries of /proc that cannot be read: skipped without a word
    mkdir -p "$FK/proc/4200007"                                          # no exe: a kernel thread, or a process that has just gone
    mkdir -p "$FK/proc/4200008" && ln -s "$FD_BIN" "$FK/proc/4200008/exe"   # no command line to read
    drive 130 h_rise
    [[ "$(grep -c . "$FK/pages")" == 0 && "$(grep -c -e '\[WARN\]' -e '\[ERROR\]' "$FK/log")" == 0 ]] && echo "pass: entries without exe or cmdline: skipped, nothing logged, no page" \
        || echo "FAIL: pages $(grep -c . "$FK/pages"), log [$(grep -m1 -e '\[WARN\]' -e '\[ERROR\]' "$FK/log" | cut -c1-120)]"
}
h_viewer_tenure() { h_rise "$1"; if (( $1 >= 30 && $1 < 62 )); then echo unstaked > "$FK/identity"; else echo staked > "$FK/identity"; fi; }
s_viewer_next_tenure() {
    mkproc 4200001 "$FD_BIN" firedancer watch
    drive 130 h_viewer_tenure
    [[ "$(nviewer)" == 2 ]] && echo "pass: unstaked at +30, staked again at +62: a second page at +120, ALERT_THROTTLE (600) starts over with the tenure" \
        || echo "FAIL: viewer pages $(nviewer) (want 2)"
}
# ── (20) systemd/fd-holder-viewers-off: closes the viewers before FD starts ──────────────────────────────────────────
VOFF="$HARNESS_DIR/systemd/fd-holder-viewers-off"
voffproc() {   # voffproc <pid> <subcommand> [maps]: a firedancer process; "maps": it maps FD's memory under /mnt/.fd
    mkproc "$1" /opt/firebam/bin/firedancer /opt/firebam/bin/firedancer "$2" --config /x
    if [[ "${3:-}" == maps ]]; then printf '7f00-7f01 r--s 00000000 00:2a 11 /mnt/.fd/.gigantic/fd1_shmem\n' > "$FK/proc/$1/maps"
    else printf '7f00-7f01 r-xp 00000000 08:01 22 /usr/lib/libc.so.6\n' > "$FK/proc/$1/maps"; fi
}
run_voff() {   # run_voff <helper>: on the fake list; kill and sleep are functions - a signalled process leaves, a "stubborn" one only on KILL
    (
        kill() {
            printf '%s\n' "$*" >> "$FK/signals"
            local p; for p in "${@:2}"; do [[ "$1" == -INT && -e "$FK/proc/$p/stubborn" ]] || rm -rf "$FK/proc/$p"; done
        }
        sleep() { :; }
        FDH_PROC_ROOT="$FK/proc"
        # shellcheck disable=SC1090
        . "$1"
    ) > "$FK/voff.out" 2>&1
    VOFF_RC=$?
}
signals() { [[ -f "$FK/signals" ]] && tr '\n' ' ' < "$FK/signals"; }
voff_why() { printf 'exit %s, signals [%s], said [%s]' "$VOFF_RC" "$(signals)" "$(tr '\n' ' ' < "$FK/voff.out" | cut -c1-140)"; }
s_voff_viewer() {
    voffproc 4200001 watch maps
    run_voff "$1"
    [[ $VOFF_RC == 0 && "$(signals)" == "-INT 4200001 " ]] && grep -q 'closing 4200001 (watch)' "$FK/voff.out" && grep -q 'fd-holder-viewers-off: closed' "$FK/voff.out" \
        && echo "pass: no FD runs, a viewer maps its memory: INT, closed, exit 0" || echo "FAIL: $(voff_why)"
}
s_voff_stubborn() {
    voffproc 4200001 watch maps; : > "$FK/proc/4200001/stubborn"
    run_voff "$1"
    [[ $VOFF_RC == 0 && "$(signals)" == "-INT 4200001 -KILL 4200001 " ]] && echo "pass: a viewer that ignores INT gets KILL" || echo "FAIL: $(voff_why)"
}
s_voff_fd_runs() {   # s_voff_fd_runs <helper> <run|run1>
    voffproc 4200001 watch maps; voffproc 4200002 "$2" maps
    run_voff "$1"
    [[ $VOFF_RC == 0 && -z "$(signals)" ]] && grep -q 'FD runs (pid 4200002)' "$FK/voff.out" && echo "pass: FD runs ('$2'): nothing is signalled, the viewer neither" || echo "FAIL: $(voff_why)"
}
s_voff_configure() {
    voffproc 4200001 configure maps
    run_voff "$1"
    [[ $VOFF_RC == 0 && -z "$(signals)" ]] && echo "pass: a 'configure' process that maps FD's memory: not touched" || echo "FAIL: $(voff_why)"
}
s_voff_unmapped() {
    voffproc 4200001 watch
    run_voff "$1"
    [[ $VOFF_RC == 0 && -z "$(signals)" ]] && grep -q 'nothing maps' "$FK/voff.out" && echo "pass: a viewer that maps nothing of FD: not touched" || echo "FAIL: $(voff_why)"
}
s_voff_other_binary() {
    mkproc 4200001 /usr/bin/other /usr/bin/other watch
    printf '7f00-7f01 r--s 00000000 00:2a 11 /mnt/.fd/.gigantic/fd1_shmem\n' > "$FK/proc/4200001/maps"
    run_voff "$1"
    [[ $VOFF_RC == 0 && -z "$(signals)" ]] && echo "pass: another binary that maps the same files: not touched" || echo "FAIL: $(voff_why)"
}
# ── (20) systemd/fd-holder-vh-boot: the boot identity gets its vote-history file back ────────────────────────────────
# The helper runs from a copy: a fake bin heads its PATH line (systemctl answers with firebam.service's ExecStart, python3 with the key file
# and the vote-history folder) and its process list is $FK/proc. K, the boot identity, is UPK; a file of SPK stands for another identity's.
VHB="$HARNESS_DIR/systemd/fd-holder-vh-boot"
VHB_PATH=$(sed -n 's/^PATH=//p' "$VHB")   # the helper sets its own PATH: what it would find there is asked there
# The helper is a Linux program and renames with "mv -n -T". Where that mv has no -T (macOS), (20) gives it a stand-in that drops it: the
# helper renames only onto a name nothing is at, where -T changes nothing. The stand-in refuses any other call.
: > "$WORK/mv.a"
if PATH=$VHB_PATH mv -n -T -- "$WORK/mv.a" "$WORK/mv.b" 2> /dev/null; then VHB_MV_T=1; else VHB_MV_T=0; fi
vhb_have() {   # vhb_have <words>: bin|bak|swp=<content|link|dangling|dir> is put there for K; fd=<run|run1>: FD runs; key=<name>: the key file's name; py=real: the real python3
    local w k v f
    for w in $1; do
        k=${w%%=*}; v=${w#*=}
        case "$k" in
            fd) mkproc 4200001 /opt/firebam/bin/firedancer /opt/firebam/bin/firedancer "$v" --config /x; continue ;;
            key) printf '#!/bin/sh\necho "%s %s %s"\n' "$UPK" "$FK/$v" "$FK/votor" > "$FK/bin/python3"; chmod +x "$FK/bin/python3"; continue ;;
            py) rm -f "$FK/bin/python3"; mkkey "$FK/unstaked.json" 0
                printf '[paths]\n  identity_key = "%s"\n  vote_history = "%s"\n' "$FK/unstaked.json" "$FK/votor" > "$FK/config.toml"; continue ;;
        esac
        f="$FK/votor/vote_history-$UPK.bin"; [[ $k == bin ]] || f="$f.$k"
        case "$v" in
            link) printf 'other\n' > "$FK/votor/vote_history-$SPK.bin.bak"; ln -s "$FK/votor/vote_history-$SPK.bin.bak" "$f" ;;
            dangling) ln -s "$FK/votor/nothing" "$f" ;;
            dir) mkdir "$f" ;;
            *) printf '%s\n' "$v" > "$f" ;;
        esac
    done
}
vhb_state() {   # K's three files, "bin bak swp": a file's content, "link", "dir" or "-"
    local s f out=""
    for s in "" .bak .swp; do
        f="$FK/votor/vote_history-$UPK.bin$s"
        if [[ -L "$f" ]]; then out="$out link"; elif [[ -d "$f" ]]; then out="$out dir"; elif [[ -f "$f" ]]; then out="$out $(cat "$f")"; else out="$out -"; fi
    done
    printf '%s' "${out# }"
}
s_vhb() {   # s_vhb <helper> <what is there> <the three files after> <what its one line says> <what this shows>
    local said rc
    mkdir -p "$FK/bin" "$FK/votor"
    sed -e "s|^PATH=|PATH=$FK/bin:|" -e "s|/proc/|$FK/proc/|g" "$1" > "$FK/vh-boot"
    printf '#!/bin/sh\necho "{ path=/opt/firebam/bin/firedancer ; argv[]=/opt/firebam/bin/firedancer run --config %s ; ignore_errors=no }"\n' "$FK/config.toml" > "$FK/bin/systemctl"
    chmod +x "$FK/bin/systemctl"
    [[ $VHB_MV_T == 1 ]] || { printf '#!/bin/sh\n[ "$1 $2 $3 $#" = "-n -T -- 5" ] && exec /bin/mv -n -- "$4" "$5"\nexit 64\n' > "$FK/bin/mv"; chmod +x "$FK/bin/mv"; }
    vhb_have "key=unstaked.json $2"
    said=$("${BASH:-bash}" "$FK/vh-boot" 2>&1); rc=$?
    [[ $rc == 0 && "$(vhb_state)" == "$3" && "$said" == *"$4"* && "$said" != *$'\n'* ]] && echo "pass: $5" \
        || echo "FAIL: exit $rc, bin bak swp [$(vhb_state)], want [$3]; said [$(printf '%s' "$said" | tr '\n' ' ' | cut -c1-140)]"
}
# ── (21) a restarted fence goes on with the tenure ────────────────────────────────────────────────────────────
# A fence is a process of its own: fdh_main (the lock, the start checks, the restore), then its cycles. Here it is a subshell, so what
# it keeps in memory dies with it and only the files stay (the state directory, the log, the pages). These hooks give the gauges as a
# function of the offset alone, so the validator is the same before and after a restart.
fence() {   # fence <from> <to> <hook>: a fence starts at +<from>, runs a cycle every CHECK_INTERVAL up to +<to>, then dies; sets FIRST
    FENCE_TO=$2; FENCE_HOOK=$3; FIRST=""
    SIM_NOW=$(( T0 + $1 ))
    rm -f "$FK/first"
    ( fdh_load_env() { :; }
      fdh_loop() { drive "$FENCE_TO" "$FENCE_HOOK"; printf '%s\n' "$FIRST" > "$FK/first"; }
      fdh_main ) > /dev/null 2>&1
    [[ -f "$FK/first" ]] || { echo "FAIL: the fence did not run its cycles: $(grep -m1 ERROR "$FK/log" | cut -c1-120)"; exit 0; }
    FIRST=$(cat "$FK/first")
}
h_vstop40() { V=$(( 1000 + ($1 < 40 ? $1 : 40) )); F=$(( 2000 + $1 )); }    # the vote gauge rose last at +40
h_fstop40() { V=$(( 1000 + $1 )); F=$(( 2000 + ($1 < 40 ? $1 : 40) )); }    # the root rose last at +40
h_vnever()  { V=1000; F=$(( 2000 + $1 )); }                                   # no vote at all
h_vjump()   { h_vstop40 "$1"; (( $1 >= 69 )) && V=1069; }                     # one more vote at +69
h_fjump()   { h_fstop40 "$1"; (( $1 >= 69 )) && F=2069; }                     # one more root step at +69
s_rs_resumes() {   # s_rs_resumes <hook> <dies after> <back at> <demote at> <rung> <label> [assignment]
    start_world
    [[ -n "${7:-}" ]] && eval "$7"
    fence 0 "$2" "$1"; local before; before=$(ncalls)
    fence "$3" $(( $3 + 60 )) "$1"
    [[ "$before" == 0 && "$FIRST" == "$4" && "$(ncalls)" == 1 ]] && grep -q "rung $5" "$FK/pages" \
        && grep -q "the fence restarted after $(( $3 - $2 )) s: the tenure and its timers go on" "$FK/log" \
        && echo "pass: $6: demote (rung $5) at +$4 s" \
        || echo "FAIL: $6: calls before the restart $before, first demote at ${FIRST:-never} (want $4)"
}
s_rs_frozen() {   # FD answers nothing from +20 (no RPC, no metrics); the fence dies after +40 and is back at +43: H counts from +20
    start_world; VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    fence 0 40 h_silent; local before; before=$(ncalls)
    fence 43 90 h_silent
    [[ "$before" == 0 && "$FIRST" == 51 && "$(ncalls)" == 1 ]] && grep -q 'rung H' "$FK/pages" \
        && echo "pass: FD silent from +20, the fence restarted at +43: H demotes at +51, 31 s into the silence" \
        || echo "FAIL: calls before the restart $before, first demote at ${FIRST:-never} (want 51, rung H)"
}
s_rs_healthy() {
    start_world
    fence 0 28 h_rise; fence 31 151 h_rise
    [[ "$(ncalls)" == 0 && "$(nsysact)" == 0 && "$(grep -c . "$FK/pages")" == 0 ]] && grep -q 'the tenure and its timers go on' "$FK/log" \
        && echo "pass: a healthy node, the fence restarted: no demote, no page in the 120 s after" \
        || echo "FAIL: calls $(ncalls) (first at ${FIRST:-never}), pages $(grep -c . "$FK/pages")"
}
s_rs_rose_while_down() {   # s_rs_rose_while_down <hook> <rung>: the stalled gauge rises once more, at +69, while the fence is down
    start_world
    fence 0 68 "$1"; fence 71 130 "$1"
    [[ "$FIRST" == 101 ]] && grep -q "rung $2" "$FK/pages" && grep -q 'the tenure and its timers go on' "$FK/log" \
        && echo "pass: the gauge rose while the fence was down: no demote at the restart, rung $2 30 s after it (+101)" \
        || echo "FAIL: rung $2: first demote at ${FIRST:-never} (want 101)"
}
s_rs_pending() {   # the demote fails at +10, the fence restarts; set-identity works again and the gauges look fine
    start_world; ROOT_STALL_SECS=10; rm -f "$FK/fdbin.effect"; echo 1 > "$FK/fdbin.rc"
    fence 0 10 h_f_flat; local before; before=$(ncalls)
    echo unstaked > "$FK/fdbin.effect"; rm -f "$FK/fdbin.rc"
    fence 13 13 h_rise
    [[ "$before" == 1 && "$(ncalls)" == 2 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && grep -q 'rung F: pending from before the fence restarted' "$FK/pages" \
        && echo "pass: a failed demote survives the restart: retried in the first cycle" \
        || echo "FAIL: attempts before the restart $before, in all $(ncalls) (want 2), DEMOTED pages $(npage "FD HOLDER DEMOTED")"
}
h_silent_new_pid() { h_silent "$1"; (( $1 >= 40 )) && echo 2000 > "$FK/mainpid"; }
s_rs_rule_r() {   # silent from +20, the fence restarted at +31, the validator gets a new main process at +40
    start_world; VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    fence 0 28 h_silent_new_pid; fence 31 120 h_silent_new_pid
    [[ "$(ncalls)" == 0 && "$(nrestarted)" == 1 ]] && grep -q 'the tenure and its timers go on' "$FK/log" \
        && echo "pass: the restored tenure keeps rule R: the validator restarts at +40 - no demote, one page" \
        || echo "FAIL: calls $(ncalls) (first at ${FIRST:-never}), RESTARTED pages $(nrestarted)"
}
rs_edit() { sed "$1" "$FK/state/tenure" > "$FK/t" && mv "$FK/t" "$FK/state/tenure"; }
rs_code() { rs_edit "s|^v_rise=.*|v_rise=a[\$(touch $FK/ran)]|"; }   # a value that would run a command if it reached arithmetic
nfresh() { local n; n=$(grep -c 'the saved tenure is not taken up: ' "$FK/log" 2>/dev/null); printf '%s' "${n:-0}"; }
s_rs_fresh() {   # s_rs_fresh <what happens while the fence is down> <back at> <what the reason says>: a new tenure, one INFO line
    start_world
    fence 0 68 h_vstop40
    eval "$1"
    fence "$2" $(( $2 + 60 )) h_vstop40
    [[ "$FIRST" == $(( $2 + 30 )) && "$(nfresh)" == 1 && ! -e "$FK/ran" ]] && grep -q "\[INFO\] the saved tenure is not taken up: .*$3" "$FK/log" && ! grep -q 'timers go on' "$FK/log" \
        && echo "pass: '$3': a new tenure at +$2, the demote 30 s later" \
        || echo "FAIL: '$3': first demote at ${FIRST:-never} (want $(( $2 + 30 ))), $([[ -e "$FK/ran" ]] && echo "the value RAN, ")reason lines $(nfresh): $(grep -m1 'saved tenure' "$FK/log" | cut -c22-160)"
}
s_rs_no_file() {
    start_world
    fence 0 68 h_vstop40; rm -f "$FK/state/tenure"; fence 71 131 h_vstop40
    [[ "$FIRST" == 101 && "$(nfresh)" == 0 ]] && ! grep -q 'timers go on' "$FK/log" && echo "pass: no file: a new tenure, and no line about it" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 101), reason lines $(nfresh)"
}
s_rs_file_form() {
    drive 4 h_rise
    local want="boot=$BOOT1 pid=1000 saved=$(( T0 + 4 )) start=$T0 v=1004 v_rise=$(( T0 + 4 )) v_rose=1 f=2004 f_rise=$(( T0 + 4 )) unreadable=- pending=- " got
    got=$(tr '\n' ' ' < "$FK/state/tenure" 2>/dev/null)
    [[ "$got" == "$want" && ! -e "$FK/state/tenure.tmp" ]] && echo "pass: the eleven lines in order, saved at the end of the cycle; no temporary file left" \
        || echo "FAIL: [$got]"
}
s_rs_only_staked() {
    local r="" f="$FK/state/tenure"
    echo unstaked > "$FK/identity"; drive 20 h_rise
    [[ -e "$f" ]] && r="$r [unstaked: a file]"
    echo staked > "$FK/identity"; drive 40 h_rise
    [[ -s "$f" ]] || r="$r [staked: no file]"
    echo unstaked > "$FK/identity"; drive 50 h_rise
    [[ -e "$f" ]] && r="$r [read unstaked: the file stayed]"
    echo staked > "$FK/identity"; ROOT_STALL_SECS=10; drive 80 h_f_flat
    [[ "$(npage "FD HOLDER DEMOTED")" == 1 ]] || r="$r [no demote]"
    [[ -e "$f" ]] && r="$r [demoted: the file stayed]"
    [[ -z "$r" ]] && echo "pass: a file only while staked: none before, written while staked, gone when the node leaves staked (read, or demoted)" \
        || echo "FAIL:$r"
}
s_rs_unwritable() {   # STATE_DIR is a file: nothing can be written into it
    : > "$FK/notadir"; STATE_DIR="$FK/notadir"
    drive 80 h_vstop40
    local n1 n2; n1=$(grep -c 'cannot write the tenure file' "$FK/log")
    echo staked > "$FK/identity"; drive 120 h_rise
    n2=$(grep -c 'cannot write the tenure file' "$FK/log")
    [[ "$FIRST" == 70 && "$n1" == 1 && "$n2" == 2 ]] && grep -q 'WARN.*cannot write the tenure file' "$FK/log" \
        && echo "pass: STATE_DIR not writable: the fence works (demote at +70), one WARN in each tenure" \
        || echo "FAIL: first demote at ${FIRST:-never} (want 70), warnings $n1 then $n2 (want 1, then 2)"
}
s_rs_dry() {
    start_world; DRY_RUN=true
    fence 0 68 h_vstop40; fence 71 71 h_vstop40
    [[ "$(npage "[DRY RUN] WOULD DEMOTE")" == 1 && "$(ncalls)" == 0 ]] && grep -q 'rung V' "$FK/pages" \
        && echo "pass: DRY_RUN restores the same: WOULD DEMOTE in the first cycle, +71" || echo "FAIL: WOULD DEMOTE pages $(npage "[DRY RUN] WOULD DEMOTE")"
}
# A demote can take longer than a cycle allows a saved tenure to age, so it is saved before and after the command, too.
fence_killed() {   # fence_killed <hook> <command|read-back>: a fence killed in its first demote - while set-identity runs, or in the
                   # read-back after set-identity timed out 12 s later. Writes the offset it died at to $FK/killed.
    FENCE_HOOK=$1; KILL_IN=$2; SIM_NOW=$T0; rm -f "$FK/killed"
    ( fdh_load_env() { :; }
      fdh_loop() { drive 90 "$FENCE_HOOK"; }
      timeout() {
          if [[ "$*" == *" set-identity "* ]]; then
              if [[ "$KILL_IN" == command ]]; then echo $(( SIM_NOW - T0 )) > "$FK/killed"; exit 0; fi
              SIM_NOW=$(( SIM_NOW + 12 )); return 124
          fi
          shift 3; "$@"
      }
      fdh_read_back() { echo $(( SIM_NOW - T0 )) > "$FK/killed"; exit 0; }
      fdh_main ) > /dev/null 2>&1
    [[ -f "$FK/killed" ]] || { echo "FAIL: the fence reached no demote"; exit 0; }
}
h_freeze20() { h_rise "$1"; if (( $1 == 20 )) && [[ ! -f "$FK/froze" ]]; then : > "$FK/froze"; SIM_NOW=$(( SIM_NOW + 40 )); fi; }   # the host freezes 40 s
s_rs_killed() {   # s_rs_killed <hook> <command|read-back> <dies at> <seconds later it is back> <rung> <label>
    start_world; VOTE_STALL_SECS=600; ROOT_STALL_SECS=600
    fence_killed "$1" "$2"; local at; at=$(cat "$FK/killed")
    fence $(( at + $4 )) $(( at + $4 )) "$1"
    [[ "$at" == "$3" && "$(ncalls)" == 1 && "$(npage "FD HOLDER DEMOTED")" == 1 ]] && grep -q "rung $5: pending from before the fence restarted" "$FK/pages" \
        && echo "pass: $6: back $4 s later, the demote retried in the first cycle" \
        || echo "FAIL: $6: died at +$at (want +$3), demotes $(ncalls), DEMOTED pages $(npage "FD HOLDER DEMOTED"): $(grep -m1 'saved tenure' "$FK/log" | cut -c22-130)"
}

# ── (22) --test-page: one page to Telegram ────────────────────────────────────────────────────────────────────
# The env file names a log and a state directory of its own: after the page neither exists, and the token is in no output.
TP_TOKEN='123456:AAfake-token-value'
run_testpage() {   # run_testpage [env line...]: --test-page in a subshell with its own env file; stdout, stderr and TP_RC kept
    printf 'LOG_FILE=%q\nSTATE_DIR=%q\nTELEGRAM_BOT_TOKEN=%q\nTELEGRAM_CHAT_ID=100\n' "$FK/tp.log" "$FK/tp.state" "$TP_TOKEN" > "$FK/tp.env"
    local a; for a in "$@"; do printf '%s\n' "$a" >> "$FK/tp.env"; done
    ( FD_HOLDER_ENV="$FK/tp.env"; fdh_send_telegram() { fdh_real_send_telegram "$@"; }
      fdh_startup_checks() { exit 98; }; fdh_single_instance() { exit 97; }; fdh_loop() { exit 99; }   # none of them may run
      fdh_main --test-page ) > "$FK/out" 2> "$FK/err"
    TP_RC=$?
}
tp_untouched() { [[ "$(ncalls)" == 0 && ! -e "$FK/tp.log" && ! -e "$FK/tp.state" && ! -s "$FK/log" ]] && ! grep -q "$TP_TOKEN" "$FK/out" "$FK/err" "$FK/tg.argv" 2>/dev/null; }
tp_calls() { local n; n=$(grep -c -e '--config' "$FK/tg.argv" 2>/dev/null); printf '%s' "${n:-0}"; }   # curl calls (the page's text is 3 lines)
tp_why() { printf 'exit %s, said [%s], curl calls %s' "$TP_RC" "$(tr '\n' '|' < "$FK/out" | cut -c1-140)" "$(tp_calls)"; }
s_tp_sent() {
    run_testpage
    [[ $TP_RC == 0 && "$(cat "$FK/out")" == "TEST PAGE SENT" && "$(tp_calls)" == 1 ]] && grep -q 'FD HOLDER: TEST PAGE' "$FK/tg.argv" \
        && grep -q "bot$TP_TOKEN/sendMessage" "$FK/tg.stdin" && tp_untouched \
        && echo "pass: accepted: one page titled FD HOLDER: TEST PAGE, 'TEST PAGE SENT', exit 0; the token only on curl's stdin" \
        || echo "FAIL: $(tp_why)"
}
s_tp_failed() {   # s_tp_failed <setup> <how the last line goes on after "TEST PAGE NOT SENT: ">
    eval "$1"
    run_testpage
    [[ $TP_RC == 1 && "$(cat "$FK/out")" == "TEST PAGE NOT SENT: $2" ]] && tp_untouched \
        && echo "pass: 'TEST PAGE NOT SENT: $2', exit 1" || echo "FAIL: $(tp_why)"
}
s_tp_unset() {   # s_tp_unset <env line that empties a setting>
    run_testpage "$1"
    [[ $TP_RC == 1 && "$(cat "$FK/out")" == "TEST PAGE NOT SENT: Telegram is not set in $FK/tp.env" && ! -e "$FK/tg.argv" ]] && tp_untouched \
        && echo "pass: $1: 'Telegram is not set in <the env file>', exit 1, nothing sent" || echo "FAIL: $(tp_why)"
}
# ── (23) the version: --version, the start banner, and the facts job's version step ───────────────────────────
s_version() {   # s_version <script>: --version prints "<name> <FO_VERSION>" and nothing else, exit 0, before any env file is read
    local d o rc v name
    d=$(mktemp -d "$WORK/ver.XXXXXX")
    printf ': > %q\n' "$d/env-was-read" > "$d/env"
    v=$(sed -n 's/^FO_VERSION="\([^"]*\)".*$/\1/p' "$1" | head -1); name=$(basename "$1" .sh)
    o=$(cd "$d" && env -i PATH="$PATH" HOME="$d" FD_HOLDER_ENV="$d/env" "$BASH" "$1" --version 2> "$d/err"); rc=$?
    [[ $rc == 0 && "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$ && "$o" == "$name $v" && ! -s "$d/err" && ! -e "$d/env-was-read" ]] \
        && echo "pass: --version prints '$name $v' and nothing else, exit 0, no env file read" \
        || echo "FAIL: exit $rc, said [$o], stderr [$(head -1 "$d/err" | cut -c1-80)], env file read: $([[ -e "$d/env-was-read" ]] && echo yes || echo no)"
}
s_banner_version() {
    fdh_banner
    [[ "$(head -1 "$FK/log")" == *"=== FD holder fence (solana-fd-holder.sh) v$FO_VERSION starting ===" ]] \
        && echo "pass: the banner's first line says v$FO_VERSION" || echo "FAIL: [$(head -1 "$FK/log" | cut -c1-120)]"
}
s_version_step() {   # s_version_step [another version for the fence's copy]: the facts job's version step over a copy of the files it reads
    local d="$WORK/vs.$RANDOM" body f out rc
    body=$(awk -v name="the version string is ONE value everywhere an operator reads it" \
        'index($0, "      - name: " name) == 1 { f = 1; next } f && /^      - name:/ { exit } f && /^        run: \|$/ { r = 1; next } f && r { sub(/^          /, ""); print }' \
        "$HARNESS_DIR/.github/workflows/ci.yml")
    [[ -n "$body" ]] || { echo "FAIL: the version step is not in the workflow file"; return; }
    mkdir -p "$d/docs"
    for f in solana-primary-failover.sh solana-standby-failover.sh deploy-failover.sh deploy-failover-standby.sh solana-fd-holder.sh CHANGELOG.md \
             failover.env.example failover-standby.env.example docs/DEPLOYMENT-MANUAL.md docs/NOTIFICATIONS.md; do cp "$HARNESS_DIR/$f" "$d/$f"; done
    [[ -n "${1:-}" ]] && sed "s/^FO_VERSION=\"[^\"]*\"/FO_VERSION=\"$1\"/" "$HARNESS_DIR/solana-fd-holder.sh" > "$d/solana-fd-holder.sh"
    out=$(cd "$d" && "$BASH" -e -c "$body" 2>&1); rc=$?
    if [[ -z "${1:-}" ]]; then
        [[ $rc == 0 ]] && echo "pass: the facts job's version step is green over the tree, the fence included" || echo "FAIL: rc $rc: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-180)"
    else
        [[ $rc == 1 && "$out" == *"solana-fd-holder.sh: FO_VERSION assignments=1 value='$1'"* ]] \
            && echo "pass: CONTROL: only the fence says $1: the version step is red and names it" || echo "FAIL: rc $rc: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-180)"
    fi
}
# ── (24) can it demote? FD_BIN, FD_CONFIG and the key file are there, and the validator runs that binary and config ──
NR="FD HOLDER: CANNOT DEMOTE"
fdproc() { rm -rf "$FK/proc/7000"; mkproc 7000 "$1" firedancer "${@:2}"; echo 7000 > "$FK/mainpid"; }   # fdproc <exe> <argv...>: FD_UNIT's main process
fdproc_ours() { fdproc "$FK/fdbin" run --config "$FK/config.toml"; }                                    # on the fence's own binary and config
fdproc_copy() { cp "$FK/fdbin" "$FK/fdbin.copy"; fdproc "$FK/fdbin.copy" run --config "$FK/config.toml"; }   # on another build, as after an upgrade
s_ready() {   # s_ready <setup> <the reason it gives, @ for the world's folder, "" = none> <what this shows>
    fdproc_ours
    eval "$1"
    fdh_readiness
    local want=${2//@/$FK}
    [[ "$FDH_NOT_READY" == "$want" ]] && echo "pass: $3" || echo "FAIL: $3: [$FDH_NOT_READY], want [$want]"
}
nr_why() { printf 'CANNOT DEMOTE pages %s, FD_BIN calls %s, log [%s]' "$(npage "$NR")" "$(ncalls)" "$(grep -c 'CANNOT DEMOTE is over' "$FK/log")"; }
s_nr_unstaked() {   # an upgrade happens on an unstaked node: the page comes then, not when a demote is due
    echo unstaked > "$FK/identity"; fdproc_copy
    drive 50 h_rise
    local d="the validator runs $FK/fdbin.copy, not FD_BIN $FK/fdbin: a demote may fail. Correct fd-holder.env, then restart the fence"
    [[ "$(npage "$NR")" == 1 && "$(grep -c -x -F -e "$d" "$FK/pages")" == 1 && "$(ncalls)" == 0 ]] \
        && echo "pass: unstaked, the validator on another binary: one page at once, with the reason and what to do" || echo "FAIL: $(nr_why)"
}
s_nr_throttle() {
    ALERT_THROTTLE=120; fdproc_copy
    drive 290 h_rise
    [[ "$(npage "$NR")" == 3 ]] && echo "pass: while it holds, one page per ALERT_THROTTLE: at +0, +120, +240" || echo "FAIL: $(nr_why) (want 3 pages)"
}
h_nr_fixed() { h_rise "$1"; (( $1 == 100 )) && fdproc_ours; }
s_nr_over() {
    echo unstaked > "$FK/identity"; fdproc_copy
    drive 300 h_nr_fixed
    [[ "$(npage "$NR")" == 1 && "$(grep -c '\[INFO\] CANNOT DEMOTE is over' "$FK/log")" == 1 ]] \
        && echo "pass: corrected after 100 s: one INFO line says it is over, no more pages" || echo "FAIL: $(nr_why) (want 1 page, 1 line)"
}
s_nr_demotes_anyway() {
    ROOT_STALL_SECS=10; fdproc_copy
    drive 20 h_f_flat
    [[ "$(npage "$NR")" == 1 && "$(ncalls)" == 1 ]] && echo "pass: a demote that is due is run all the same" || echo "FAIL: $(nr_why) (want 1 page, 1 call)"
}
s_nr_dry() {
    DRY_RUN=true; echo unstaked > "$FK/identity"; fdproc_copy
    drive 10 h_rise
    [[ "$(npage "$NR")" == 1 ]] && echo "pass: DRY_RUN: the page all the same" || echo "FAIL: $(nr_why)"
}
s_nr_healthy() {   # control: the validator's own binary and config, staked, 200 s
    fdproc_ours
    drive 200 h_rise
    [[ "$(grep -c . "$FK/pages")" == 0 && "$(grep -c 'CANNOT DEMOTE' "$FK/log")" == 0 ]] && echo "pass: the validator's own binary and config: no page, no line" || echo "FAIL: $(nr_why)"
}
s_nr_down() {   # a validator that is down is not a reason
    echo unstaked > "$FK/identity"; echo 0 > "$FK/mainpid"
    drive 130 h_rise
    [[ "$(npage "$NR")" == 0 ]] && echo "pass: no main process (the validator is down or restarting): no page" || echo "FAIL: $(nr_why)"
}
# ── (25) the dead-man's switch: HEARTBEAT_URL fetched once a minute, the URL in no argument and no output ──────
HB=https://hc.example.invalid/ping/s3cret-0000
nhb() { local n; n=$(grep -c . "$FK/hb.argv" 2>/dev/null); printf '%s' "${n:-0}"; }
s_hb() {   # s_hb <setup> <fetches in 150 s> <what this shows>
    HEARTBEAT_URL=$HB
    eval "$1"
    drive 150 h_rise
    local n; n=$(nhb)
    if [[ "$2" == 0 ]]; then
        [[ "$n" == 0 ]] && echo "pass: $3" || echo "FAIL: $3: $n fetches"
        return
    fi
    [[ "$n" == "$2" && "$(grep -c -x -F -e '-fsS -m 10 --config -' "$FK/hb.argv")" == "$2" && "$(grep -c -x -F -e "url = \"$HB\"" "$FK/hb.stdin")" == "$2" ]] \
        && echo "pass: $3" || echo "FAIL: $3: $n fetches (want $2), argv [$(head -1 "$FK/hb.argv" 2>/dev/null | cut -c1-60)]"
}
s_hb_silent() {   # a fetch that fails says nothing, and the URL is in no argument, no log line and no page
    HEARTBEAT_URL=$HB; echo 22 > "$FK/hb.rc"
    fdh_banner
    drive 130 h_rise
    local said; said=$(grep -c -F s3cret "$FK/log" "$FK/pages" "$FK/hb.argv" | grep -v ':0$' | tr '\n' ' ')
    [[ -z "$said" && "$(nhb)" == 3 && "$(grep -c -e '\[WARN\]' -e '\[ERROR\]' "$FK/log")" == 0 && "$(grep -c . "$FK/pages")" == 0 ]] \
        && echo "pass: curl fails: no line, no page; the URL in no argument, no log line, no page" \
        || echo "FAIL: URL in [$said], fetches $(nhb), warnings $(grep -c -e '\[WARN\]' -e '\[ERROR\]' "$FK/log"), pages $(grep -c . "$FK/pages")"
}
s_hb_hang() {   # a service that does not answer: the cycle goes on at once
    HEARTBEAT_URL=$HB; echo 6 > "$FK/hb.hang"
    local s=$SECONDS d i
    fdh_cycle
    d=$(( SECONDS - s ))
    for (( i = 0; i < 50; i++ )); do [[ -s "$FK/naps" ]] && break; command sleep 0.1; done   # the fetch is hanging by now: world can end it
    (( d < 4 )) && echo "pass: curl hangs 6 s: the cycle took $d s, the fetch runs beside it" || echo "FAIL: the cycle took $d s"
}
# ── (26) systemd never gives up on the fence, and a refusal at start waits before it exits ────────────────────
refuse_world() {   # a daemon that refuses to start (CHECK_INTERVAL=9); its page is an event too
    start_world
    printf 'LOG_FILE=%q\nSTATE_DIR=%q\nCHECK_INTERVAL=9\n' "$FK/check.log" "$FK/check.state" > "$FK/check.env"
    fdh_send_telegram() { printf '%s\n' "$1" >> "$FK/pages"; echo page >> "$FK/events"; }
}
s_refuse_waits() {
    refuse_world
    sleep() { echo "sleep $*" >> "$FK/events"; }
    ( FD_HOLDER_ENV="$FK/check.env"; fdh_loop() { exit 99; }; fdh_main ) > /dev/null 2>&1; local rc=$?
    [[ $rc == 1 && "$(npage "FD HOLDER REFUSED TO START")" == 1 && "$(tr '\n' ' ' < "$FK/events")" == "page sleep 30 " ]] \
        && echo "pass: a bad setting: one page, then 30 s, then exit 1" \
        || echo "FAIL: rc $rc, pages $(npage "FD HOLDER REFUSED TO START"), events [$(tr '\n' ' ' < "$FK/events" | cut -c1-80)]"
}
s_refuse_sigterm() {   # SIGTERM in the wait ends it at once
    refuse_world
    sleep() { : > "$FK/waiting"; nap 6; }
    ( FD_HOLDER_ENV="$FK/check.env"; fdh_loop() { exit 99; }; fdh_main ) > /dev/null 2>&1 &
    local pid=$! i s took rc
    for (( i = 0; i < 100; i++ )); do [[ -f "$FK/waiting" ]] && break; command sleep 0.1; done
    s=$SECONDS
    for (( i = 0; i < 3; i++ )); do kill -TERM "$pid" 2>/dev/null; command sleep 0.5; kill -0 "$pid" 2>/dev/null || break; done   # bash can lose a SIGTERM
    wait "$pid"; rc=$?
    took=$(( SECONDS - s ))
    [[ -f "$FK/waiting" && $rc == 0 && $took -lt 4 ]] && grep -q 'SIGTERM: stopping' "$FK/check.log" \
        && echo "pass: SIGTERM in the wait: it stops at once ($took s), exit 0" \
        || echo "FAIL: in the wait $([[ -f "$FK/waiting" ]] && echo yes || echo no), exit $rc after $took s"
}
s_no_wait_elsewhere() {   # --check and --test-page answer at once
    start_world
    sleep() { echo "sleep $*" >> "$FK/events"; }
    CK_ENV=CHECK_INTERVAL=9; run_check; local a=$CK_RC
    CK_ENV=TELEGRAM_BOT_TOKEN=; run_check --test-page; local b=$CK_RC
    [[ $a == 1 && $b == 1 && "$(grep -c '^sleep ' "$FK/events")" == 0 ]] \
        && echo "pass: --check on a bad setting and --test-page without Telegram: exit 1 at once, no wait" \
        || echo "FAIL: --check $a, --test-page $b, waits $(grep -c '^sleep ' "$FK/events")"
}
s_unit_never_gives_up() {   # s_unit_never_gives_up <unit file>
    local u; u=$(awk '/^\[/ { s = ($0 == "[Unit]") } s' "$1")
    [[ "$(printf '%s\n' "$u" | grep -c -x 'StartLimitIntervalSec=0')" == 1 && "$(grep -c -x 'Restart=always' "$1")" == 1 && "$(grep -c -x 'RestartPreventExitStatus=3' "$1")" == 1 ]] \
        && echo "pass: the unit: StartLimitIntervalSec=0 in [Unit], Restart=always, exit 3 not restarted" \
        || echo "FAIL: [Unit] is [$(printf '%s' "$u" | grep -v '^#' | tr '\n' ' ' | cut -c1-150)]"
}
s_hb_banner() {   # s_hb_banner <HEARTBEAT_URL> <what the banner says>
    HEARTBEAT_URL=$1
    fdh_banner
    [[ "$(grep -c -e "\[INFO\] dead-man's switch: $2\$" "$FK/log")" == 1 && "$(grep -c -F s3cret "$FK/log")" == 0 ]] \
        && echo "pass: the banner says \"dead-man's switch: $2\" and not the URL" || echo "FAIL: [$(grep -F "dead-man" "$FK/log" | cut -c1-120)]"
}

# ── run ───────────────────────────────────────────────────────────────────────────────────────────────────────
echo ""; echo "─── (1) V: our votes stop appearing in reward certificates ───"
check "(1) V" "$FDH" s_v_stall
check "(1) control" "$FDH" s_quiet
echo ""; echo "─── (2) arming ───"
check "(2a) ARM_SECS" "$FDH" s_arm_secs
check "(2a) the default" "$FDH" s_arm_default
check "(2b) ARM_SECS short" "$FDH" s_arm_short
check "(2c) the first rise arms" "$FDH" s_arm_rise
check "(2d) a falling vote gauge" "$FDH" s_lower_is_no_rise
check "(2e) a falling root" "$FDH" s_root_falls
echo ""; echo "─── (3) holds ───"
check "(3a) inadmissible" "$FDH" s_held 1 7 "replay_is_vote_account_inadmissible = 1"
check "(3b) not in the stake set" "$FDH" s_held 0 "$ULONG_MAX" "votor_rank = 2^64-1"
check "(3c) control" "$FDH" s_not_held 0 18446744073709551614 "rank 2^64-2, inadmissible 0"
check "(3d) control" "$FDH" s_not_held 2 7 "inadmissible = 2"
check "(3e) control" "$FDH" s_not_held "" "" "both hold gauges unreadable"
check "(3f) F during a hold" "$FDH" s_held_f_fires
echo ""; echo "─── (4) F: the root stops ───"
check "(4) F" "$FDH" s_f_stall
echo ""; echo "─── (5) H: the metrics die ───"
check "(5a) H" "$FDH" s_h h_metrics_die 50 "the metrics unreachable from +20 s"
check "(5b) one good read" "$FDH" s_h h_metrics_flap 66 "one good read at +34 s restarts the 30 s"
check "(5c) one gauge" "$FDH" s_h h_vote_gone 50 "only the vote gauge missing from +20 s"
check "(5d) control" "$FDH" s_h_quiet
echo ""; echo "─── (6) G: the host was frozen ───"
check "(6a) G" "$FDH" s_gap 30
check "(6b) control" "$FDH" s_gap 29
echo ""; echo "─── (7) not staked ───"
check "(7a) unstaked" "$FDH" s_idle unstaked "an unstaked node"
check "(7b) never read" "$FDH" s_idle down "an identity never read"
check "(7c) control" "$FDH" s_same_causes_staked
check "(7d) another identity" "$FDH" s_other
echo ""; echo "─── (8) a new tenure ───"
check "(8a)" "$FDH" s_new_tenure
check "(8b)" "$FDH" s_two_tenures
check "(8c) control" "$FDH" s_tenure_quiet
echo ""; echo "─── (9) the identity unreadable ───"
check "(9a) V" "$FDH" s_id_gone h_id_gone_v V
check "(9b) F" "$FDH" s_id_gone h_id_gone_f F
check "(9c) control" "$FDH" s_id_gone_quiet
echo ""; echo "─── (10) the demote and its outcomes ───"
check "(10a) success" "$FDH" s_out_ok
check "(10b) unconfirmed" "$FDH" s_out_unconfirmed
check "(10c) already running" "$FDH" s_out_already
check "(10d) failure then success" "$FDH" s_out_retry
check "(10e) timeout" "$FDH" s_out_timeout
check "(10f) read-back staked" "$FDH" s_out_still_staked
check "(10g) already running, staked" "$FDH" s_out_already_but_staked
check "(10h) read-back late" "$FDH" s_out_readback_third
check "(10i) timed out (124)" "$FDH" s_reads_after 124 1
check "(10i) timed out and killed (137)" "$FDH" s_reads_after 137 1
check "(10i) control: it failed" "$FDH" s_reads_after 1 3
check "(10i) control: exit 0, still staked" "$FDH" s_reads_after 0 3
check "(10j) timed out, but done" "$FDH" s_timeout_but_done
echo ""; echo "─── (11) ON_DEMOTE_FAIL ───"
check "(11a) page" "$FDH" s_page_never_kills
check "(11b) kill, exit 124" "$FDH" s_kill_after_timeout 124
check "(11c) kill, exit 137" "$FDH" s_kill_after_timeout 137
check "(11d) kill, two failures" "$FDH" s_kill_after_two
check "(11e) kill, one failure" "$FDH" s_kill_not_after_one
check "(11f) kill fails" "$FDH" s_kill_fails
check "(11g) nothing to kill" "$FDH" s_kill_nothing_seen
check "(11h) restart after kill" "$FDH" s_kill_respawn
echo ""; echo "─── (12) DRY_RUN ───"
check "(12a)" "$FDH" s_dry
check "(12b) control" "$FDH" s_dry_quiet
echo ""; echo "─── (13) start refusals ───"
check "(13) a valid configuration" "$FDH" s_start_accepts
check "(13) the lower bounds" "$FDH" s_start_accepts CHECK_INTERVAL=1 VOTE_STALL_SECS=10 ROOT_STALL_SECS=10 UNREADABLE_SECS=10 GAP_SECS=20 ARM_SECS=20 DEMOTE_TIMEOUT=5 ALERT_THROTTLE=60
check "(13) the upper bounds" "$FDH" s_start_accepts CHECK_INTERVAL=5 DEMOTE_TIMEOUT=30 ON_DEMOTE_FAIL=kill DRY_RUN=true
while read -r knob assign; do
    check "(13) $assign" "$FDH" s_start_refuses "$knob" "$assign" < /dev/null
done <<'EOS'
FD_BIN FD_BIN=
FD_BIN FD_BIN=relative/firedancer
FD_BIN FD_BIN=$FK/config.toml
FD_CONFIG FD_CONFIG=
FD_CONFIG FD_CONFIG=config.toml
FD_CONFIG FD_CONFIG=$FK/missing.toml
UNSTAKED_KEYPAIR UNSTAKED_KEYPAIR=
UNSTAKED_KEYPAIR UNSTAKED_KEYPAIR=unstaked.json
UNSTAKED_KEYPAIR UNSTAKED_KEYPAIR=$FK/missing.json
STAKED_PUBKEY STAKED_PUBKEY=
STAKED_PUBKEY STAKED_PUBKEY=not-a-pubkey
STAKED_PUBKEY STAKED_PUBKEY=$UPK
VOTE_PUBKEY VOTE_PUBKEY=
LOCAL_RPC LOCAL_RPC=http://10.0.0.5:8899
METRICS_URL METRICS_URL=http://metrics.example.com/metrics
CHECK_INTERVAL CHECK_INTERVAL=0
CHECK_INTERVAL CHECK_INTERVAL=6
CHECK_INTERVAL CHECK_INTERVAL=02
CHECK_INTERVAL CHECK_INTERVAL=
VOTE_STALL_SECS VOTE_STALL_SECS=9
VOTE_STALL_SECS VOTE_STALL_SECS=030
ROOT_STALL_SECS ROOT_STALL_SECS=9
ROOT_STALL_SECS ROOT_STALL_SECS=30s
UNREADABLE_SECS UNREADABLE_SECS=9
UNREADABLE_SECS UNREADABLE_SECS=-30
GAP_SECS GAP_SECS=19
ARM_SECS ARM_SECS=19
DEMOTE_TIMEOUT DEMOTE_TIMEOUT=4
DEMOTE_TIMEOUT DEMOTE_TIMEOUT=31
ON_DEMOTE_FAIL ON_DEMOTE_FAIL=Page
ON_DEMOTE_FAIL ON_DEMOTE_FAIL=stop
DRY_RUN DRY_RUN=True
DRY_RUN DRY_RUN=
ALERT_THROTTLE ALERT_THROTTLE=59
UNSTAKED_KEYPAIR echo "$SPK" > "$FK/identity.pub"
FD_CONFIG fdh_config_identity_key() { echo keys/identity.json; }
ON_DEMOTE_FAIL ON_DEMOTE_FAIL=kill; no_systemctl
EOS
if command -v python3 > /dev/null 2>&1 && python3 -I -c 'import tomllib' > /dev/null 2>&1; then
    check "(13k) real keys" "$FDH" s_real_keys good
    check "(13k) identity_key is another key" "$FDH" s_real_keys mismatch UNSTAKED_KEYPAIR
    check "(13k) the staked key as 'unstaked'" "$FDH" s_real_keys staked-as-unstaked STAKED_PUBKEY
    check "(13k) no identity_key" "$FDH" s_real_keys no-identity-key FD_CONFIG
    check "(13k) broken TOML" "$FDH" s_real_keys bad-toml FD_CONFIG
    check "(13k) a short key file" "$FDH" s_real_keys short-key UNSTAKED_KEYPAIR
    check "(13k) a templated identity_key" "$FDH" s_real_keys templated-path FD_CONFIG
    check "(13k) STAKED_PUBKEY of 31 bytes" "$FDH" s_real_keys staked-not-32 STAKED_PUBKEY
    check "(13k) the pubkey check" "$FDH" s_real_is_pubkey
else
    echo "  ⏭ SKIP (13k): python3 with tomllib (3.11+) is not on this host - the real key and TOML helpers are not run here"
fi
if command -v flock > /dev/null 2>&1; then
    check "(13s) second instance" "$FDH" s_second_instance
    check "(13s) control" "$FDH" s_first_instance
    check "(13s) the lock after a kill" "$FDH" s_lock_dies_with_daemon
else
    echo "  ⏭ SKIP (13s): no flock on this host - the single-instance refusal is not run here"
fi
echo ""; echo "─── (14) the gauge parser ───"
check "(14)" "$FDH" s_parse
echo ""; echo "─── (15) SIGTERM ───"
check "(15)" "$FDH" s_sigterm
echo ""; echo "─── (16) banner, token, heartbeat ───"
check "(16a)" "$FDH" s_banner
check "(16a) ARM_SECS in B" "$FDH" s_banner_arm
check "(16a) kill in B" "$FDH" s_banner_kill
check "(16b)" "$FDH" s_token
check "(16c)" "$FDH" s_heartbeat
echo ""; echo "─── (17) rule R: a restarted validator is not a hung holder ───"
check "(17a) restarted during H" "$FDH" s_r_gone h_restarts "a new MainPID 10 s into the silence"
check "(17a) control: same MainPID" "$FDH" s_r_hung h_silent "the same MainPID"
check "(17b) MainPID 0" "$FDH" s_r_gone h_exits "MainPID 0 10 s into the silence"
check "(17c) control: systemctl fails" "$FDH" s_r_hung h_pid_fails "systemctl fails"
check "(17c) control: no answer" "$FDH" s_r_hung h_pid_empty "an empty answer"
check "(17d) 0 at the start" "$FDH" s_r_off 0
check "(17d) not a number at the start" "$FDH" s_r_off "n/a"
check "(17e) the next tenure" "$FDH" s_r_next_tenure
check "(17f) failed demote, then restart" "$FDH" s_r_pending h_restart_at12
check "(17f) control" "$FDH" s_r_pending h_f_flat
check "(17g) restart during a freeze" "$FDH" s_r_pending_gap 2000
check "(17g) control" "$FDH" s_r_pending_gap 1000
check "(17h) asks only when blind" "$FDH" s_r_asks_when_blind
check "(17i) no systemctl" "$FDH" s_r_no_systemctl
check "(17i) start without systemctl" "$FDH" s_r_start_no_systemctl
echo ""; echo "─── (18) --check: one read-only look ───"
check "(18a) all good" "$FDH" s_check_ok
check "(18b) no vote gauge" "$FDH" s_check_not_ok 'V=""' "replay_last_rewarded_vote_slot: unreadable" "the vote gauge"
check "(18c) no root gauge" "$FDH" s_check_not_ok 'F=""' "replay_root_slot: unreadable" "the root gauge"
check "(18d) no identity" "$FDH" s_check_not_ok 'echo down > "$FK/identity"' "identity: unreadable" "the identity"
check "(18e) a bad setting" "$FDH" s_check_bad_setting
check "(18f) a viewer open" "$FDH" s_check_not_ok 'mkproc 4200001 "$FD_BIN" "$FD_BIN" watch' "viewers: pid 4200001 (watch)" "a viewer is open: pid 4200001 (watch)"
check "(18g) control: unstaked" "$FDH" s_check_unstaked
check "(18h) no systemctl" "$FDH" s_check_no_systemctl
check "(18i) another argument" "$FDH" s_usage --verbose
check "(18i) one more argument" "$FDH" s_usage --check --check
check "(18j) control: no argument" "$FDH" s_no_argument
check "(18k) kill in B" "$FDH" s_check_kill
check "(18l) an unknown identity" "$FDH" s_check_other
check "(18m) not root" "$FDH" s_check_not_root
echo ""; echo "─── (19) a viewer open on a staked node ───"
check "(19a) found" "$FDH" s_viewer_paged
for sub in run run1 configure set-identity; do check "(19b) control: $sub" "$FDH" s_viewer_sub "$sub"; done
check "(19c) control: another binary" "$FDH" s_viewer_other_binary
check "(19d) control: unstaked" "$FDH" s_viewer_idle unstaked
check "(19d) control: never read" "$FDH" s_viewer_idle down
check "(19e) once a minute" "$FDH" s_viewer_once_a_minute
check "(19f) a replaced binary" "$FDH" s_viewer_deleted
check "(19g) FD_BIN a symlink" "$FDH" s_viewer_symlink
check "(19h) two viewers" "$FDH" s_viewer_two
check "(19i) unreadable entries" "$FDH" s_viewer_unreadable
check "(19j) the next tenure" "$FDH" s_viewer_next_tenure
echo ""; echo "─── (20) systemd/fd-holder-viewers-off and fd-holder-vh-boot ───"
for h in fd-holder-viewers-off fd-holder-vh-boot; do
    if "${BASH:-bash}" -n "$HARNESS_DIR/systemd/$h" 2>/dev/null; then ok "(20) systemd/$h parses on this bash"; else bad "(20) systemd/$h does not parse on this bash"; fi
done
check "(20a) a viewer, no FD" "$FDH" s_voff_viewer "$VOFF"
check "(20b) a stubborn viewer" "$FDH" s_voff_stubborn "$VOFF"
check "(20c) control: FD runs" "$FDH" s_voff_fd_runs "$VOFF" run
check "(20c) control: a tile runs" "$FDH" s_voff_fd_runs "$VOFF" run1
check "(20d) control: configure" "$FDH" s_voff_configure "$VOFF"
check "(20e) control: maps nothing" "$FDH" s_voff_unmapped "$VOFF"
check "(20f) control: another binary" "$FDH" s_voff_other_binary "$VOFF"
VN=vote_history-1111.bin
check "(20g) K's .bin is there" "$FDH" s_vhb "$VHB" "bin=B bak=K swp=S" "B K S" "$VN is there: nothing to do" "nothing, whatever lies beside it"
check "(20h) a .bin.bak" "$FDH" s_vhb "$VHB" "bak=K" "K - -" "$VN.bak renamed back to $VN" "no .bin, a .bin.bak: it becomes the .bin"
check "(20i) a switch cut short" "$FDH" s_vhb "$VHB" "swp=S" "S - -" "$VN.swp renamed back to $VN" "no .bin, no .bin.bak, a .bin.swp (FD died in a switch): it becomes the .bin"
check "(20j) a .bin.bak and a .bin.swp" "$FDH" s_vhb "$VHB" "bak=K swp=S" "K - S" "$VN.bak renamed back to $VN" "the .bin.bak wins"
check "(20k) none of them" "$FDH" s_vhb "$VHB" "" "- - -" "neither $VN nor its .bin.bak or .bin.swp is there" "nothing to do"
check "(20l) control: a link at .bin.swp" "$FDH" s_vhb "$VHB" "swp=link" "- - link" "$VN.swp is not a plain file" "a link is never renamed"
check "(20l) control: a folder at .bin.swp" "$FDH" s_vhb "$VHB" "swp=dir" "- - dir" "$VN.swp is not a plain file" "only a file is renamed"
check "(20m) control: a link at .bin.bak" "$FDH" s_vhb "$VHB" "bak=dangling swp=S" "- link S" "$VN.bak is not a plain file" "something is at .bin.bak: the .bin.swp is left alone"
check "(20m) control: a folder at .bin.bak" "$FDH" s_vhb "$VHB" "bak=dir swp=S" "- dir S" "$VN.bak is not a plain file" "something is at .bin.bak: the .bin.swp is left alone"
check "(20n) control: a link at .bin" "$FDH" s_vhb "$VHB" "bin=dangling swp=S" "link - S" "$VN is there: nothing to do" "never over what is at .bin"
check "(20o) control: FD runs" "$FDH" s_vhb "$VHB" "swp=S fd=run" "- - S" "FD runs (pid 4200001)" "nothing is renamed"
check "(20o) control: a tile runs" "$FDH" s_vhb "$VHB" "swp=S fd=run1" "- - S" "FD runs (pid 4200001)" "nothing is renamed"
check "(20p) control: another key file" "$FDH" s_vhb "$VHB" "swp=S key=identity.json" "- - S" "not an unstaked one" "a key file not named unstaked*: nothing"
if PATH=$VHB_PATH python3 -I -c 'import tomllib' > /dev/null 2>&1; then   # (20q) runs the python3 the helper finds: ask that one
    check "(20q) the real key and config" "$FDH" s_vhb "$VHB" "swp=S py=real" "S - -" "$VN.swp renamed back to $VN" "the real python3 reads the key file and config.toml"
else
    echo "  ⏭ SKIP (20q): no python3 with tomllib (3.11+) on the helper's own PATH - its python is not run here"
fi
echo ""; echo "─── (21) a restarted fence goes on with the tenure ───"
check "(21a) a vote stall" "$FDH" s_rs_resumes h_vstop40 68 71 71 V "the fence dies 28 s into a vote stall, back 3 s later"
check "(21a) back after 15 s" "$FDH" s_rs_resumes h_vstop40 68 83 83 V "back after 15 s, the most a restore allows"
check "(21a) a vote seen before" "$FDH" s_rs_resumes h_vstop40 68 71 71 V "a vote seen before the restart arms V, whatever ARM_SECS" ARM_SECS=90
check "(21b) no vote yet" "$FDH" s_rs_resumes h_vnever 28 31 31 V "no vote in the tenure yet: ARM_SECS counts from its start"
check "(21c) a root stall" "$FDH" s_rs_resumes h_fstop40 68 71 71 F "a root stall"
check "(21d) FD frozen" "$FDH" s_rs_frozen
check "(21e) a healthy node" "$FDH" s_rs_healthy
check "(21f) a vote while down" "$FDH" s_rs_rose_while_down h_vjump V
check "(21f) a root step while down" "$FDH" s_rs_rose_while_down h_fjump F
check "(21g) a pending demote" "$FDH" s_rs_pending
check "(21h) rule R after" "$FDH" s_rs_rule_r
check "(21i) 16 s old" "$FDH" s_rs_fresh ':' 84 "saved 16 s ago"
check "(21i) another boot" "$FDH" s_rs_fresh 'printf "%s\n" "$BOOT2" > "$FK/proc/sys/kernel/random/boot_id"' 71 "another boot"
check "(21i) another MainPID" "$FDH" s_rs_fresh 'echo 2000 > "$FK/mainpid"' 71 "is 2000"
check "(21i) MainPID unreadable" "$FDH" s_rs_fresh ': > "$FK/mainpid.fail"' 71 "not readable"
check "(21i) a cut file" "$FDH" s_rs_fresh 'head -n 7 "$FK/state/tenure" > "$FK/t" && mv "$FK/t" "$FK/state/tenure"' 71 "line 8"
check "(21i) cut inside a line" "$FDH" s_rs_fresh 'head -c $(( $(wc -c < "$FK/state/tenure") - 2 )) "$FK/state/tenure" > "$FK/t" && mv "$FK/t" "$FK/state/tenure"' 71 "line 11"
check "(21i) a line too many" "$FDH" s_rs_fresh 'echo extra=1 >> "$FK/state/tenure"' 71 "more lines"
check "(21i) a number with a letter" "$FDH" s_rs_fresh 'rs_edit "s/^v_rise=.*/v_rise=12x/"' 71 "v_rise"
check "(21i) code in a value" "$FDH" s_rs_fresh rs_code 71 "v_rise"
check "(21i) a gauge too long" "$FDH" s_rs_fresh 'rs_edit "s/^v=.*/v=184467440737095516150/"' 71 "of v has"
check "(21i) pending of no rung" "$FDH" s_rs_fresh 'rs_edit "s/^pending=.*/pending=X/"' 71 "pending"
check "(21i) no MainPID saved" "$FDH" s_rs_fresh 'rs_edit "s/^pid=.*/pid=0/"' 71 "no MainPID"
check "(21i) saved in the future" "$FDH" s_rs_fresh 'rs_edit "s/^saved=.*/saved=$(( T0 + 500 ))/"' 71 "in the future"
check "(21i) control: no file" "$FDH" s_rs_no_file
check "(21j) the file" "$FDH" s_rs_file_form
check "(21k) only while staked" "$FDH" s_rs_only_staked
check "(21l) not writable" "$FDH" s_rs_unwritable
check "(21m) DRY_RUN" "$FDH" s_rs_dry
check "(21n) killed while set-identity runs" "$FDH" s_rs_killed h_silent command 50 14 H "FD frozen, the fence killed while set-identity runs"
check "(21n) killed after it timed out" "$FDH" s_rs_killed h_silent read-back 62 4 H "FD frozen, set-identity times out, the fence killed in the read-back"
check "(21n) a gap demote" "$FDH" s_rs_killed h_freeze20 command 60 14 G "a demote after a host freeze, the fence killed in it: rung G is not asked again"
echo ""; echo "─── (22) --test-page: one page to Telegram ───"
check "(22a) accepted" "$FDH" s_tp_sent
check "(22b) refused" "$FDH" s_tp_failed 'printf "{\"ok\":false,\"error_code\":401,\"description\":\"Unauthorized\"}" > "$FK/tg.reply"' "Telegram refused it: Unauthorized"
check "(22c) no network" "$FDH" s_tp_failed 'echo 7 > "$FK/tg.rc"' "no answer from api.telegram.org (curl exit 7)"
check "(22d) no token" "$FDH" s_tp_unset 'TELEGRAM_BOT_TOKEN=""'
check "(22d) no chat id" "$FDH" s_tp_unset 'TELEGRAM_CHAT_ID=""'
echo ""; echo "─── (23) the version ───"
check "(23a) --version" "$FDH" s_version "$FDH"
check "(23b) the banner" "$FDH" s_banner_version
check "(23c) the facts step" "$FDH" s_version_step
check "(23c) control: another version" "$FDH" s_version_step 0.8.0-rc0
echo ""; echo "─── (24) can it demote? ───"
check "(24a) control: all in order" "$FDH" s_ready "" "" "the fence's binary and config, as the validator runs them: no reason"
check "(24b) FD_BIN gone" "$FDH" s_ready 'rm -f "$FK/fdbin"' "FD_BIN @/fdbin is not an executable file" "gone"
check "(24b) FD_BIN not executable" "$FDH" s_ready 'chmod -x "$FK/fdbin"' "FD_BIN @/fdbin is not an executable file" "no x bit"
check "(24b) FD_BIN a folder" "$FDH" s_ready 'FD_BIN=$FK/state' "FD_BIN @/state is not an executable file" "not a file"
check "(24c) FD_CONFIG gone" "$FDH" s_ready 'rm -f "$FK/config.toml"' "FD_CONFIG @/config.toml cannot be read" "gone"
check "(24c) FD_CONFIG a folder" "$FDH" s_ready 'FD_CONFIG=$FK/state' "FD_CONFIG @/state cannot be read" "not a file"
check "(24d) the key file gone" "$FDH" s_ready 'rm -f "$FK/unstaked.json"' "UNSTAKED_KEYPAIR cannot be read" "gone; its path is not named"
check "(24d) the first reason" "$FDH" s_ready 'rm -f "$FK/fdbin" "$FK/config.toml"' "FD_BIN @/fdbin is not an executable file" "two gone: the first in the order"
check "(24e) a copy of FD_BIN" "$FDH" s_ready 'fdproc_copy' "the validator runs @/fdbin.copy, not FD_BIN @/fdbin" "another file, whatever its bytes"
check "(24e) a deleted binary" "$FDH" s_ready 'fdproc "$FK/fdbin (deleted)" run --config "$FK/config.toml"' "the validator runs @/fdbin (deleted), not FD_BIN @/fdbin" "the file the validator runs is gone"
check "(24e) control: a link to FD_BIN" "$FDH" s_ready 'ln -s "$FK/fdbin" "$FK/fdbin.link"; fdproc "$FK/fdbin.link" run --config "$FK/config.toml"' "" "a link to FD_BIN is FD_BIN"
check "(24e) control: FD_BIN a link" "$FDH" s_ready 'ln -s "$FK/fdbin" "$FK/fdbin.link"; FD_BIN=$FK/fdbin.link' "" "FD_BIN is a link to what runs"
check "(24f) another config" "$FDH" s_ready ': > "$FK/other.toml"; fdproc "$FK/fdbin" run --config "$FK/other.toml"' "the validator runs with @/other.toml, not FD_CONFIG @/config.toml" "--config X"
check "(24f) another config, =" "$FDH" s_ready ': > "$FK/other.toml"; fdproc "$FK/fdbin" run "--config=$FK/other.toml"' "the validator runs with @/other.toml, not FD_CONFIG @/config.toml" "--config=X"
check "(24f) control: =, the same" "$FDH" s_ready 'fdproc "$FK/fdbin" run "--config=$FK/config.toml"' "" "--config=FD_CONFIG"
check "(24f) control: a link" "$FDH" s_ready 'ln -s "$FK/config.toml" "$FK/link.toml"; fdproc "$FK/fdbin" run --config "$FK/link.toml"' "" "a link to FD_CONFIG is FD_CONFIG"
check "(24f) control: a relative path" "$FDH" s_ready 'fdproc "$FK/fdbin" run --config config.toml; ln -s "$FK" "$FK/proc/7000/cwd"' "" "a relative --config is read from the validator's folder"
check "(24f) a relative other" "$FDH" s_ready ': > "$FK/other.toml"; fdproc "$FK/fdbin" run --config other.toml; ln -s "$FK" "$FK/proc/7000/cwd"' "the validator runs with other.toml, not FD_CONFIG @/config.toml" "named as the validator has it"
check "(24f) control: no --config" "$FDH" s_ready 'fdproc "$FK/fdbin" run' "" "no --config on its command line: nothing to compare"
check "(24g) control: no main process" "$FDH" s_ready 'fdproc_copy; echo 0 > "$FK/mainpid"; mkdir -p "$FK/proc/0"; ln -s "$FK/fdbin.copy" "$FK/proc/0/exe"' "" "MainPID 0: no reason"
check "(24g) control: the process gone" "$FDH" s_ready 'fdproc_copy; rm -rf "$FK/proc/7000"' "" "gone between the two reads: no reason"
check "(24g) control: MainPID unread" "$FDH" s_ready 'fdproc_copy; : > "$FK/mainpid.fail"' "" "systemctl gives no answer: no reason"
check "(24h) unstaked" "$FDH" s_nr_unstaked
check "(24h) the throttle" "$FDH" s_nr_throttle
check "(24h) over" "$FDH" s_nr_over
check "(24h) the demote runs" "$FDH" s_nr_demotes_anyway
check "(24h) DRY_RUN" "$FDH" s_nr_dry
check "(24h) control: healthy" "$FDH" s_nr_healthy
check "(24h) control: down" "$FDH" s_nr_down
check "(24i) --check: unknown" "$FDH" s_check_unknown
check "(24i) --check: no main process" "$FDH" s_check_not_ok 'echo 0 > "$FK/mainpid"' "binary and config: unknown" "FD_UNIT firebam.service has no main process: is that the validator's unit, and is it running?"
check "(24i) --check: another binary" "$FDH" s_check_not_ok 'cp "$FK/fdbin" "$FK/fdbin.copy"; mkproc 1000 "$FK/fdbin.copy" firedancer run --config "$FK/config.toml"' "binary and config: unknown" "the validator runs "
check "(24i) --check: another config" "$FDH" s_check_not_ok ': > "$FK/other.toml"; mkproc 1000 "$FK/fdbin" firedancer run --config "$FK/other.toml"' "binary and config: unknown" "the validator runs with "
echo ""; echo "─── (25) the dead-man's switch ───"
check "(25a) set" "$FDH" s_hb "" 3 "fetched once a minute (3 times in 150 s): curl -fsS -m 10, the URL in curl's config on stdin"
check "(25a) control: not set" "$FDH" s_hb 'HEARTBEAT_URL=""' 0 "HEARTBEAT_URL empty: nothing is fetched"
check "(25b) DRY_RUN" "$FDH" s_hb 'DRY_RUN=true' 3 "DRY_RUN: fetched all the same"
check "(25b) unstaked" "$FDH" s_hb 'echo unstaked > "$FK/identity"' 3 "an unstaked node: fetched all the same"
check "(25c) the URL is a secret" "$FDH" s_hb_silent
check "(25d) curl hangs" "$FDH" s_hb_hang
check "(25e) the banner: set" "$FDH" s_hb_banner "$HB" set
check "(25e) the banner: not set" "$FDH" s_hb_banner "" "not set"
echo ""; echo "─── (26) systemd never gives up; a refusal at start waits ───"
check "(26a) a refusal" "$FDH" s_refuse_waits
check "(26b) SIGTERM in the wait" "$FDH" s_refuse_sigterm
check "(26c) --check, --test-page" "$FDH" s_no_wait_elsewhere
check "(26d) the unit" "$FDH" s_unit_never_gives_up "$HARNESS_DIR/systemd/solana-fd-holder.service.skel"

# ── (M) mutants: each rule broken on a copy of the daemon, and the scenario that holds it must turn red ───────
# A mutant counts only when it parses and its scenario answers FAIL: (a mutant that merely crashes the world is "no verdict", a red).
echo ""; echo "─── (M) MUTANTS: every one must turn its scenario red ───"
mut() {   # mut <label> <sed expression> <scenario> [args...]
    local label="$1" expr="$2" m r; shift 2
    m="$WORK/mut-$(printf '%s' "$label" | tr -c 'A-Za-z0-9' '-').sh"
    mutate "$FDH" "$expr" "$m" || return 1          # an expression that changes nothing is its own FAIL
    if ! "${BASH:-bash}" -n "$m" 2>/dev/null; then bad "(M) $label: the mutant does not parse"; return 1; fi
    r=$(world "$m" "$@")
    case "$r" in
        FAIL:*) ok "(M) $label: killed ($(printf '%s' "${r#FAIL: }" | cut -c1-90))" ;;
        pass:*) bad "(M) $label: SURVIVED ($1 still passes)" ;;
        *) bad "(M) $label: no verdict from $1 on the mutant $(head -2 "$WORK/world.err" 2>/dev/null | tr '\n' ' ' | cut -c1-150)" ;;
    esac
}
mut "G: the comparison flipped"   '/# \[rung G\]$/ s/t0 - FDH_CYCLE_END >= GAP_SECS/t0 - FDH_CYCLE_END < GAP_SECS/'   s_gap 30
mut "G: >= made >"                '/# \[rung G\]$/ s/t0 - FDH_CYCLE_END >= GAP_SECS/t0 - FDH_CYCLE_END > GAP_SECS/'   s_gap 30
mut "H: the comparison flipped"   '/# \[rung H\]$/ s/>= UNREADABLE_SECS/< UNREADABLE_SECS/'                            s_h h_metrics_die 50 "metrics die"
mut "H: >= made >"                '/# \[rung H\]$/ s/>= UNREADABLE_SECS/> UNREADABLE_SECS/'                            s_h h_metrics_die 50 "metrics die"
mut "V: the comparison flipped"   '/# \[rung V\]$/ s/now - FDH_V_RISE >= VOTE_STALL_SECS/now - FDH_V_RISE < VOTE_STALL_SECS/'  s_v_stall
mut "V: >= made >"                '/# \[rung V\]$/ s/now - FDH_V_RISE >= VOTE_STALL_SECS/now - FDH_V_RISE > VOTE_STALL_SECS/'  s_v_stall
mut "F: the comparison flipped"   '/# \[rung F\]$/ s/>= ROOT_STALL_SECS/< ROOT_STALL_SECS/'                            s_f_stall
mut "F: >= made >"                '/# \[rung F\]$/ s/>= ROOT_STALL_SECS/> ROOT_STALL_SECS/'                            s_f_stall
mut "V's arming removed"          '/# \[rung V\]$/ s/(FDH_V_ROSE == 1 || now - FDH_TENURE_START >= ARM_SECS) && //'    s_arm_secs
mut "the ARM_SECS arming removed" '/# \[rung V\]$/ s/ || now - FDH_TENURE_START >= ARM_SECS//'                         s_arm_secs
mut "the inadmissible hold removed" '/# \[hold: inadmissible\]$/d'                                                    s_held 1 7 inadmissible
mut "the not-ranked hold removed" '/# \[hold: not ranked\]$/d'                                                         s_held 0 "$ULONG_MAX" not-ranked
mut "no timers at a new tenure"   '/# \[tenure: the timers start now\]$/d'                                             s_new_tenure
mut "the old tenure's timers kept" $'/^fdh_new_tenure() {/,/^}/ {\n/^    fdh_reset_tenure$/d\ns/FDH_V_RISE=$1; FDH_F_RISE=$1/FDH_V_RISE=${FDH_V_RISE:-$1}; FDH_F_RISE=${FDH_F_RISE:-$1}/\n}\n/^fdh_leave_staked() {/,/^}/ s/^    fdh_reset_tenure$/    :/' s_two_tenures
mut "the staked check removed"    $'/# \\[staked check\\]$/ s/\\[\\[ "$FDH_LAST_KNOWN" == staked \\]\\]/true/\n/# \\[rung G\\]$/ s/"$FDH_LAST_KNOWN" == staked && //' s_idle unstaked "unstaked"
mut "DRY_RUN ignored"             '/# \[dry run\]$/ s/"$DRY_RUN" == true/"$DRY_RUN" == never/'                        s_dry
mut "the read-back ignored"       '/# \[read-back\]$/ s/"$FDH_RB" == unstaked/$rc -eq 0/'                             s_out_still_staked
mut "three reads after a timeout"  '/# \[read-back: once after a timeout\]$/d'                                         s_reads_after 124 1
mut "the kill not in B"           '/# \[bound: kill\] /d'                                                              s_banner_kill
mut "kill used under page"        '/# \[kill threshold\]$/ s/\[\[ "$ON_DEMOTE_FAIL" == kill \]\]/true/'                s_page_never_kills
mut "kill after one failure"      '/# \[kill threshold\]$/ s/FDH_OTHER_FAILS >= 2/FDH_OTHER_FAILS >= 1/'              s_kill_not_after_one
mut "systemctl stop, not kill"    '/# \[the kill\]$/ s/systemctl kill --kill-whom=all -s SIGKILL/systemctl stop/'     s_kill_after_timeout 124
mut "the identity_key check removed" '/# \[identity_key check\]$/d'                                                   s_start_refuses UNSTAKED_KEYPAIR 'echo "$SPK" > "$FK/identity.pub"'
mut "a lower vote gauge = a rise" '/# \[rise: vote\]$/ s/fdh_gt "$FDH_V" "$FDH_V_VAL"/[[ "$FDH_V" != "$FDH_V_VAL" ]]/' s_lower_is_no_rise
mut "a lower root = a rise"       '/# \[rise: root\]$/ s/fdh_gt "$FDH_F" "$FDH_F_VAL"/[[ "$FDH_F" != "$FDH_F_VAL" ]]/' s_root_falls
mut "rule R removed"              's/^fdh_rule_r() {$/fdh_rule_r() { return 0;/'                                      s_r_gone h_restarts "a new MainPID"
mut "R: the comparison flipped"   '/# \[rule R: compare\]$/ s/"$is" != "$was"/"$is" == "$was"/'                       s_r_hung h_silent "the same MainPID"
mut "R: no answer = a restart"    '/# \[rule R: unread\]$/d'                                                           s_r_hung h_pid_fails "systemctl fails"
mut "R: 0 at the start is a PID"  's/\[\[ "$FDH_MAIN_PID" != 0 \]\] && FDH_HOLDER_PID/FDH_HOLDER_PID/'                s_r_off 0
mut "R: not asked before G"       '/^    \[\[ -n "$FDH_PENDING" \]\] && fdh_rule_r /d'                                 s_r_pending_gap 2000
# --check
mut "check: logs into LOG_FILE"   '/# \[check: nothing into LOG_FILE\]$/d'                                              s_check_no_systemctl
mut "check: a refusal pages"      '/# \[check: no page\]$/d'                                                            s_check_bad_setting
mut "check: takes the lock"       '/^fdh_check() {/,/^}/ s/^    fdh_startup_checks$/    fdh_single_instance; fdh_startup_checks/'  s_check_ok
mut "check: no identity is OK"    '/# \[check: identity\]$/ s/"$FDH_ID" == unreadable/"$FDH_ID" == never/'             s_check_not_ok 'echo down > "$FK/identity"' "identity: unreadable" "the identity"
mut "check: no vote gauge is OK"  '/# \[check: vote gauge\]$/ s/-z "$FDH_V"/-n ""/'                                     s_check_not_ok 'V=""' "replay_last_rewarded_vote_slot: unreadable" "the vote gauge"
mut "check: no root gauge is OK"  '/# \[check: root gauge\]$/ s/-z "$FDH_F"/-n ""/'                                     s_check_not_ok 'F=""' "replay_root_slot: unreadable" "the root gauge"
mut "check: a viewer is OK"       '/# \[check: viewers\]$/ s/-n "$FDH_VIEWERS"/-n ""/'                                  s_check_not_ok 'mkproc 4200001 "$FD_BIN" "$FD_BIN" watch' "viewers: pid 4200001 (watch)" "a viewer is open: pid 4200001 (watch)"
mut "check: another identity is OK" '/# \[check: other identity\]$/ s/"$FDH_ID" == other/"$FDH_ID" == never/'            s_check_other
mut "check: not root is OK"       '/# \[check: not root\]$/ s/$looked == not-root/$looked == never/'                    s_check_not_root
# viewers
mut "viewer: any binary"          '/# \[viewer: this binary\]$/d'                                                       s_viewer_other_binary
mut "viewer: a replaced binary missed" '/# \[viewer: a replaced binary\]$/d'                                            s_viewer_deleted
mut "viewer: run counts"          '/# \[viewer: not these\]$/ s/run|run1|/run1|/'                                       s_viewer_sub run
mut "viewer: run1 counts"         '/# \[viewer: not these\]$/ s/|run1|/|/'                                              s_viewer_sub run1
mut "viewer: configure counts"    '/# \[viewer: not these\]$/ s/|configure|/|/'                                         s_viewer_sub configure
mut "viewer: set-identity counts" '/# \[viewer: not these\]$/ s/|set-identity)/)/'                                      s_viewer_sub set-identity
mut "viewer: looked for unstaked" '/# \[viewers: staked only\]$/ s/\[\[ "$FDH_LAST_KNOWN" == staked \]\] && //'         s_viewer_idle unstaked
mut "viewer: a page every minute" '/# \[viewer: throttle\]$/d'                                                          s_viewer_paged
mut "viewer: throttle outlives the tenure" 's/; FDH_VIEWER_PAGED_AT=""$//'                                              s_viewer_next_tenure
mut "viewer: no time limit"       's/timeout -k 1 3 "$BASH" -c/"$BASH" -c/'                                             s_viewer_once_a_minute
# the saved tenure
mut "restart: nothing restored"         '/# \[restore: before the first cycle\]$/d'                            s_rs_resumes h_vstop40 68 71 71 V x
mut "restart: nothing saved"            '/# \[save: at the end of a cycle\]$/d'                                s_rs_resumes h_vstop40 68 71 71 V x
mut "restart: the tenure begins anew"   's/FDH_TENURE_START=$t_start/FDH_TENURE_START=$now/'                   s_rs_resumes h_vnever 28 31 31 V x
mut "restart: the vote timer restarts"  's/FDH_V_RISE=$t_v_rise/FDH_V_RISE=$now/'                              s_rs_resumes h_vstop40 68 71 71 V x
mut "restart: the vote seen forgotten"  's/FDH_V_ROSE=$t_v_rose/FDH_V_ROSE=0/'                                 s_rs_resumes h_vstop40 68 71 71 V x ARM_SECS=90
mut "restart: the vote value forgotten" 's/FDH_V_VAL=$t_v;/FDH_V_VAL="";/'                                     s_rs_rose_while_down h_vjump V
mut "restart: the root timer restarts"  's/FDH_F_RISE=$t_f_rise/FDH_F_RISE=$now/'                              s_rs_resumes h_fstop40 68 71 71 F x
mut "restart: the root value forgotten" 's/FDH_F_VAL=$t_f;/FDH_F_VAL="";/'                                     s_rs_rose_while_down h_fjump F
mut "restart: the silence forgotten"    '/# \[restore: unreadable\]$/d'                                         s_rs_frozen
mut "restart: the pending demote lost"  's/FDH_PENDING=$t_pending/FDH_PENDING=""/'                             s_rs_pending
mut "restart: rule R lost"              's/FDH_HOLDER_PID=$t_pid/FDH_HOLDER_PID=""/'                           s_rs_rule_r
mut "restart: any age"                  's/(( age > FDH_RESTORE_MAX_SECS ))/(( 0 ))/'                          s_rs_fresh ':' 84 "saved 16 s ago"
mut "restart: 15 s is too old"          's/(( age > FDH_RESTORE_MAX_SECS ))/(( age >= FDH_RESTORE_MAX_SECS ))/' s_rs_resumes h_vstop40 68 83 83 V x
mut "restart: saved in the future"      's/(( age < 0 ))/(( 0 ))/'                                             s_rs_fresh 'rs_edit "s/^saved=.*/saved=$(( T0 + 500 ))/"' 71 "in the future"
mut "restart: another boot"             's/"$t_boot" != "$cur"/"" != ""/'                                      s_rs_fresh 'printf "%s\n" "$BOOT2" > "$FK/proc/sys/kernel/random/boot_id"' 71 "another boot"
mut "restart: another MainPID"          '/# \[restore: the same validator\]$/d'                                s_rs_fresh 'echo 2000 > "$FK/mainpid"' 71 "is 2000"
mut "restart: an unread MainPID"        '/# \[restore: the same validator\]$/ s/"$FDH_MAIN_PID" == "$t_pid"/-z "$FDH_MAIN_PID" || "$FDH_MAIN_PID" == "$t_pid"/'  s_rs_fresh ': > "$FK/mainpid.fail"' 71 "not readable"
mut "restart: numbers not checked"      '/# \[restore: numbers\]$/d'                                           s_rs_fresh rs_code 71 "v_rise"
mut "restart: the file kept"            '/# \[leave: the saved tenure goes\]$/d'                               s_rs_only_staked
mut "restart: saved when not staked"    '/# \[save: staked only\]$/d'                                          s_rs_only_staked
mut "restart: a warning every cycle"    '/# \[save: one warning a tenure\]$/d'                                 s_rs_unwritable
mut "restart: not saved before set-identity" '/# \[save: before the command\]$/d'                              s_rs_killed h_silent command 50 14 H x
mut "restart: not saved after set-identity"  '/# \[save: after the command\]$/d'                               s_rs_killed h_silent read-back 62 4 H x
mut "restart: saved without the demote"      '/# \[pending before the command\]$/d'                            s_rs_killed h_freeze20 command 60 14 G x
# --test-page
mut "test page: sent without Telegram set"   '/# \[test page: Telegram set\]$/ s/-z "$TELEGRAM_BOT_TOKEN" || -z "$TELEGRAM_CHAT_ID"/-n ""/'  s_tp_unset 'TELEGRAM_BOT_TOKEN=""'
mut "test page: a refusal read as sent"      '/# \[test page: the answer\]$/ s/$rc -eq 0/0 -eq 0/'             s_tp_failed 'echo 7 > "$FK/tg.rc"' "no answer from api.telegram.org (curl exit 7)"
mut "test page: writes into LOG_FILE"        '/# \[test page: nothing into LOG_FILE\]$/d'                      s_tp_sent
# can it demote
mut "ready: FD_BIN not looked at"      '/# \[ready: FD_BIN\]$/ s/! -f "$FD_BIN" || ! -x "$FD_BIN"/-n ""/'          s_ready 'rm -f "$FK/fdbin"' "FD_BIN @/fdbin is not an executable file" "gone"
mut "ready: FD_BIN need not run"       '/# \[ready: FD_BIN\]$/ s/ || ! -x "$FD_BIN"//'                             s_ready 'chmod -x "$FK/fdbin"' "FD_BIN @/fdbin is not an executable file" "no x bit"
mut "ready: FD_CONFIG not looked at"   '/# \[ready: FD_CONFIG\]$/ s/! -f "$FD_CONFIG" || ! -r "$FD_CONFIG"/-n ""/'  s_ready 'rm -f "$FK/config.toml"' "FD_CONFIG @/config.toml cannot be read" "gone"
mut "ready: the key not looked at"     '/# \[ready: the key file\]$/ s/! -f "$UNSTAKED_KEYPAIR" || ! -r "$UNSTAKED_KEYPAIR"/-n ""/'   s_ready 'rm -f "$FK/unstaked.json"' "UNSTAKED_KEYPAIR cannot be read" "gone"
mut "ready: the binary by name"        '/# \[ready: the running binary\]$/ s|"$3/exe" -ef "$1"|"$exe" == "$1"|'     s_ready 'ln -s "$FK/fdbin" "$FK/fdbin.link"; FD_BIN=$FK/fdbin.link' "" "a link"
mut "ready: the binary not compared"   '/# \[ready: the running binary\]$/ s|"$3/exe" -ef "$1"|-n "$1"|'            s_ready 'fdproc_copy' "the validator runs @/fdbin.copy, not FD_BIN @/fdbin" "a copy"
mut "ready: --config= unseen"          '/# \[ready: --config=X\]$/d'                                              s_ready ': > "$FK/other.toml"; fdproc "$FK/fdbin" run "--config=$FK/other.toml"' "the validator runs with @/other.toml, not FD_CONFIG @/config.toml" "--config=X"
mut "ready: a relative config as is"   '/# \[ready: a relative path\]$/ s|at=$3/cwd/$cfg|at=$cfg|'                 s_ready 'fdproc "$FK/fdbin" run --config config.toml; ln -s "$FK" "$FK/proc/7000/cwd"' "" "relative"
mut "ready: the config not compared"   '/# \[ready: the running config\]$/ s|"$at" -ef "$2"|-n "$2"|'                s_ready ': > "$FK/other.toml"; fdproc "$FK/fdbin" run --config "$FK/other.toml"' "the validator runs with @/other.toml, not FD_CONFIG @/config.toml" "another"
mut "ready: MainPID 0 looked up"       '/# \[ready: no main process\]$/ s/ && "$FDH_MAIN_PID" != 0//'                s_ready 'fdproc_copy; echo 0 > "$FK/mainpid"; mkdir -p "$FK/proc/0"; ln -s "$FK/fdbin.copy" "$FK/proc/0/exe"' "" "MainPID 0"
mut "ready: only while staked"         '/# \[ready: whatever the identity\]$/ s/fdh_readiness_watch/[[ "$FDH_LAST_KNOWN" == staked ]] \&\& fdh_readiness_watch/'   s_nr_unstaked
mut "ready: no throttle"               '/# \[ready: throttle\]$/d'                                                 s_nr_throttle
mut "ready: no word when it is over"   '/# \[ready: over\]$/d'                                                     s_nr_over
mut "check: no main process is OK"     '/# \[check: no main process\]$/ s/"$FDH_MAIN_PID" == 0/-z x/'                s_check_not_ok 'echo 0 > "$FK/mainpid"' "binary and config: unknown" "FD_UNIT firebam.service has no main process"
mut "check: cannot demote is OK"       '/# \[check: cannot demote\]$/ s/-n "$FDH_NOT_READY"/-n ""/'                  s_check_not_ok 'cp "$FK/fdbin" "$FK/fdbin.copy"; mkproc 1000 "$FK/fdbin.copy" firedancer run --config "$FK/config.toml"' "binary and config: unknown" "the validator runs "
mut "check: always the validator's"    '/# \[check: binary and config\]$/ s/"$FDH_RUNS" == same/-n x/'                s_check_unknown
# the dead-man's switch
mut "dead-man: never fetched"          '/# \[dead-man: with the heartbeat\]$/d'                                   s_hb "" 3 "fetched once a minute"
mut "dead-man: the URL an argument"    '/# \[dead-man: the fetch\]$/ s/curl -fsS -m 10 --config -/curl -fsS -m 10 "$HEARTBEAT_URL"/'   s_hb_silent
mut "dead-man: in the foreground"      '/# \[dead-man: the fetch\]$/ s| 2>&1 &| 2>\&1|'                            s_hb_hang
mut "dead-man: not in DRY_RUN"         '/# \[dead-man: set\]$/ s/-n "$HEARTBEAT_URL"/-n "$HEARTBEAT_URL" \&\& "$DRY_RUN" != true/'   s_hb 'DRY_RUN=true' 3 "DRY_RUN"
mut "dead-man: the URL in the banner"  's/dead-man'"'"'s switch: $dm/dead-man'"'"'s switch: $dm $HEARTBEAT_URL/'  s_hb_banner "$HB" set
# a refusal at start
mut "refuse: no wait"                  '/# \[refuse: the wait\]$/d'                                              s_refuse_waits
mut "refuse: deaf in the wait"         '/# \[refuse: the wait\]$/ s/ 8>&- &/ 8>\&-/'                             s_refuse_sigterm
if mutate "$HARNESS_DIR/systemd/solana-fd-holder.service.skel" '/^StartLimitIntervalSec=0$/d' "$WORK/unit.gives-up"; then
    r=$(world "$FDH" s_unit_never_gives_up "$WORK/unit.gives-up")
    case "$r" in FAIL:*) ok "(M) the unit gives up after five starts: killed" ;; *) bad "(M) the unit gives up after five starts: ${r:-no verdict}" ;; esac
fi
# the version
mut "the banner says no version"             's/v${FO_VERSION} starting/starting/'                              s_banner_version
if mutate "$FDH" '/^if \[\[ "\${BASH_SOURCE\[0\]}" == "\$0" && "\${1:-}" == "--version" \]\]; then$/,/^fi$/d' "$WORK/noversion.sh"; then
    r=$(world "$FDH" s_version "$WORK/noversion.sh")
    case "$r" in FAIL:*) ok "(M) --version unanswered: killed ($(printf '%s' "${r#FAIL: }" | cut -c1-90))" ;; *) bad "(M) --version unanswered: ${r:-no verdict}" ;; esac
fi
if command -v flock > /dev/null 2>&1; then
    mut "the pause keeps the lock" 's/sleep "$CHECK_INTERVAL" 8>&- &/sleep "$CHECK_INTERVAL" \&/'                       s_lock_dies_with_daemon
else
    echo "  ⏭ SKIP (M) the pause keeps the lock: no flock on this host"
fi
hmut() {   # hmut <label> <sed expression> <scenario> [args...]: a mutant of systemd/fd-holder-viewers-off, the scenario run against it
    local label="$1" expr="$2" s="$3" m r; shift 3
    m="$WORK/hmut-$(printf '%s' "$label" | tr -c 'A-Za-z0-9' '-')"
    mutate "$VOFF" "$expr" "$m" || return 1
    if ! "${BASH:-bash}" -n "$m" 2>/dev/null; then bad "(M) $label: the mutant does not parse"; return 1; fi
    r=$(world "$FDH" "$s" "$m" "$@")
    case "$r" in
        FAIL:*) ok "(M) $label: killed ($(printf '%s' "${r#FAIL: }" | cut -c1-90))" ;;
        pass:*) bad "(M) $label: SURVIVED ($s still passes)" ;;
        *) bad "(M) $label: no verdict from $s on the mutant $(head -2 "$WORK/world.err" 2>/dev/null | tr '\n' ' ' | cut -c1-150)" ;;
    esac
}
hmut "helper: acts while FD runs"      '/FD runs (pid/d'                                                                 s_voff_fd_runs run
hmut "helper: closes configure too"    '/" configure "/d'                                                                s_voff_configure
hmut "helper: whatever it maps"        '/\/maps" 2> \/dev\/null/ s/grep -q .* && left+=/left+=/'                          s_voff_unmapped
hmut "helper: any binary"              '/== \*\/firedancer \]\] || continue$/d'                                           s_voff_other_binary
vmut() {   # vmut <label> <sed expression> <what is there> <the three files a sound helper leaves> <its line>: a mutant of systemd/fd-holder-vh-boot fails there
    local label="$1" expr="$2" m r
    m="$WORK/vmut-$(printf '%s' "$label" | tr -c 'A-Za-z0-9' '-')"
    mutate "$VHB" "$expr" "$m" || return 1
    if ! "${BASH:-bash}" -n "$m" 2>/dev/null; then bad "(M) $label: the mutant does not parse"; return 1; fi
    r=$(world "$FDH" s_vhb "$m" "$3" "$4" "$5" "$label")
    case "$r" in
        FAIL:*) ok "(M) $label: killed ($(printf '%s' "${r#FAIL: }" | cut -c1-90))" ;;
        pass:*) bad "(M) $label: SURVIVED" ;;
        *) bad "(M) $label: no verdict on the mutant $(head -2 "$WORK/world.err" 2>/dev/null | tr '\n' ' ' | cut -c1-150)" ;;
    esac
}
# the third case: no .bin, nothing at .bin.bak, a plain file at .bin.swp
vmut "boot helper: no third case"                '/then from=swp; fi$/d'                                     "swp=S" "S - -" "$VN.swp renamed back"
vmut "boot helper: never mind the .bin"          '/say "\$name is there: nothing to do"; fi$/d'              "bin=B swp=S" "B - S" "$VN is there"
vmut "boot helper: the .swp before the .bak"     's/\[ ! -e "\$bin.bak" \] && \[ ! -L "\$bin.bak" \]/[ -f "$bin.swp" ]/' "bak=K swp=S" "K - S" "$VN.bak renamed back"
vmut "boot helper: a link at .bak is nothing"    's/ && \[ ! -L "\$bin.bak" \]//'                            "bak=dangling swp=S" "- link S" "$VN.bak is not a plain file"
vmut "boot helper: a folder at .bak is nothing"  's/\[ ! -e "\$bin.bak" \] && //'                            "bak=dir swp=S" "- dir S" "$VN.bak is not a plain file"
vmut "boot helper: renames a link"               's/\[ -L "\$src" \] || //'                                  "swp=link" "- - link" "$VN.swp is not a plain file"
vmut "boot helper: renames what is not a file"   's/ || \[ ! -f "\$src" \]//'                                "swp=dir" "- - dir" "$VN.swp is not a plain file"
# and what holds for every case
vmut "boot helper: acts while FD runs"           '/say "FD runs (pid/d'                                      "swp=S fd=run" "- - S" "FD runs"
vmut "boot helper: any key file"                 '/== unstaked\* \]\] || say/d'                              "swp=S key=identity.json" "- - S" "not an unstaked one"

rm -rf "$WORK"
results_banner
