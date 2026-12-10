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
#
# harness: tests/lib/harness.sh - ok/bad + banners, paths, load_seam, mutate().
set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

title_banner "FD holder fence: the four rungs, the demote, kill, DRY_RUN, start refusals (solana-fd-holder.sh)"

FDH="$HARNESS_DIR/solana-fd-holder.sh"
if [[ ! -f "$FDH" ]]; then bad "(0) solana-fd-holder.sh is missing"; results_banner; fi
if "${BASH:-bash}" -n "$FDH" 2>/dev/null; then ok "(0) solana-fd-holder.sh parses on this bash ($BASH_VERSION)"; else bad "(0) solana-fd-holder.sh does not parse on this bash"; fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fdh.XXXXXX")

# synthetic identities: 31 '1's and one digit (32 characters, not an address-length literal); UPK is the all-zero key
UPK=11111111111111111111111111111111
SPK=11111111111111111111111111111112
OPK=11111111111111111111111111111113
ULONG_MAX=18446744073709551615

# ── the world ─────────────────────────────────────────────────────────────────────────────────────────────────
world() {   # world <daemon> <scenario> [args...] -> the scenario's verdict (its last output line: "pass: ..." or "FAIL: ...")
    local d="$1"; shift
    (
        trap - EXIT
        FK=$(mktemp -d "$WORK/w.XXXXXX") || { echo "FAIL: no world directory"; exit 0; }
        load_seam "$d" > /dev/null 2>&1 || { echo "FAIL: the daemon's functions did not load"; exit 0; }
        sim_setup
        "$@"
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
    mkdir -p "$FK/state" "$FK/cg/system.slice/firebam.service"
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
    echo unstaked > "$FK/fdbin.effect"          # by default the demote works
    echo staked > "$FK/identity"
    echo 1000 > "$FK/mainpid"                   # what systemctl answers for MainPID
    : > "$FK/events"; : > "$FK/pages"; : > "$FK/log"
    FD_BIN="$FK/fdbin"; FD_CONFIG="$FK/config.toml"; UNSTAKED_KEYPAIR="$FK/unstaked.json"; FD_UNIT=firebam.service
    STAKED_PUBKEY=$SPK; FDH_UNSTAKED_PUBKEY=$UPK; VOTE_PUBKEY=fake-vote-account
    LOCAL_RPC=http://127.0.0.1:8899; METRICS_URL=http://127.0.0.1:7999/metrics
    DRY_RUN=false; ON_DEMOTE_FAIL=page
    LOG_FILE="$FK/log"; STATE_DIR="$FK/state"; FDH_CGROUP_ROOT="$FK/cg"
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
    for a in "$@"; do
        if [[ "$a" == --config ]]; then printf '%s\n' "$*" >> "$FK/tg.argv"; cat >> "$FK/tg.stdin"; printf '{"ok":true,"result":{}}'; return 0; fi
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
    t=$(grep -F -e " $FD_BIN " "$FK/timeout.args")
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
      sleep() { command sleep 2; }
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
      sleep() { command sleep 2; }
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
        && echo "pass: banner: B = 42 s and margin 218 slots in one line, pubkeys cut to 4, no token" \
        || echo "FAIL: $(echo "$l" | cut -c1-220)"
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
if command -v flock > /dev/null 2>&1; then
    mut "the pause keeps the lock" 's/sleep "$CHECK_INTERVAL" 8>&- &/sleep "$CHECK_INTERVAL" \&/'                       s_lock_dies_with_daemon
else
    echo "  ⏭ SKIP (M) the pause keeps the lock: no flock on this host"
fi

rm -rf "$WORK"
results_banner
