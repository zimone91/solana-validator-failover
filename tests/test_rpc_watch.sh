#!/bin/bash
# test_rpc_watch.sh - the spare says when its RPC providers stop answering (solana-standby-failover.sh, _rpc_watch_check).
#
# The spare confirms a dead holder through TIER2_RPC, then TIER3_RPC; with both gone it can neither take the identity nor page a
# takeover. Every RPC_WATCH_SECS, while this node is unstaked and no delinquency episode is open, each configured provider gets one
# getSlot; two runs in a row without an answer = down, one answer = up. Pages on a change only, and every hour while all are down.
# Monitor only.
#   (1) the cadence, through the REAL main loop: the first run RPC_WATCH_SECS after the start, then every RPC_WATCH_SECS; off at 0;
#       nothing while this node holds the staked identity
#   (2) what keeps it quiet: an open delinquency episode, an identity not read
#   (3) the pages: one miss none, two one; the mirror; one per change; a flake none; the recovery
#   (4) every provider down: one urgent page, again every hour; the only provider set; the same provider twice
#   (5) the read: one getSlot{finalized}, curl -m 3, Cache-Control: no-cache, a pet after it; what is not an answer; no URL in any line
#   (M) each rule broken on a copy of the daemon turns its scenario red
#
# harness: tests/lib/harness.sh - ok/bad + banners, paths, load_seam, extract_region, mutate().
set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"

title_banner "RPC provider watch: the spare says when TIER2 and TIER3 stop answering"

U2=https://t2.example.invalid/v2/key-two-s3cret
U3=https://t3.example.invalid/key-three-s3cret
UPK=11111111111111111111111111111111
SPK=11111111111111111111111111111112
READ='{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}'
T0=1700000000

# ── the world ─────────────────────────────────────────────────────────────────────────────────────────────────
world() {   # world <daemon> <scenario> [args...] -> the scenario's verdict (its last output line)
    local d="$1"; shift
    (
        trap - EXIT
        D=$(mktemp -d "$_HARNESS_TMP/rw.XXXXXX") || { echo "FAIL: no world directory"; exit 0; }
        load_seam "$d" > /dev/null 2>&1 || { echo "FAIL: the daemon's functions did not load"; exit 0; }
        setup
        "$@"
    ) 2> "$_HARNESS_TMP/world.err" < /dev/null | tail -1
}
check() {   # check <label> <daemon> <scenario> [args...]
    local label="$1" r; shift
    r=$(world "$@")
    case "$r" in
        pass:*) ok "$label: ${r#pass: }" ;;
        *) bad "$label: ${r:-no verdict} $(head -3 "$_HARNESS_TMP/world.err" 2>/dev/null | tr '\n' ' ' | cut -c1-200)" ;;
    esac
}
setup() {
    : > "$D/log"; : > "$D/pages"; : > "$D/sent"; : > "$D/curl"; : > "$D/pets"
    _SIM_NOW=$T0; harness_clock_shims
    log_info() { printf 'INFO %s\n' "$*" >> "$D/log"; }
    log_warn() { printf 'WARN %s\n' "$*" >> "$D/log"; }
    log_error() { printf 'ERROR %s\n' "$*" >> "$D/log"; }
    send_telegram() { printf 'page\n' >> "$D/sent"; printf '%s\n' "$1" >> "$D/pages"; [[ ! -f "$D/telegram.down" ]]; }
    send_webhook() { :; }
    _watchdog_pet() { printf 'pet\n' >> "$D/pets"; }
    curl() { sim_curl "$@"; }
    TIER2_RPC=$U2; TIER3_RPC=$U3; RPC_WATCH_SECS=600; T2=up; T3=up
    STAKED_PUBKEY=$SPK; UNSTAKED_PUBKEY=$UPK; _last_known_identity=$UPK; FIRST_DELINQUENT_TIME=0; NODE_NAME=spare
}
sim_curl() {   # the two providers, by their URL: T2 / T3 = up | down | slow | error | html | text | empty
    local a url="" st
    printf '%s\n' "$*" >> "$D/curl"
    for a in "$@"; do case "$a" in https://*) url=$a ;; esac; done
    case "$url" in
        "$U2") st=$T2 ;;
        "$U3") st=$T3 ;;
        *) return 7 ;;
    esac
    case "$st" in
        up)    printf '{"jsonrpc":"2.0","result":402000000,"id":1}' ;;
        down)  return 7 ;;
        slow)  return 28 ;;
        error) printf '{"jsonrpc":"2.0","error":{"code":-32401,"message":"unauthorized"},"id":1}' ;;
        html)  printf '<html>401 Unauthorized</html>' ;;
        text)  printf '{"jsonrpc":"2.0","result":"ok","id":1}' ;;
        empty) : ;;
    esac
}
nreads() { local n; n=$(grep -c -F -e "$READ" "$D/curl"); printf '%s' "${n:-0}"; }
npages() { local n; n=$(grep -c . "$D/sent"); printf '%s' "${n:-0}"; }
nsaid() { local n; n=$(grep -c -F -e "$1" "$D/pages"); printf '%s' "${n:-0}"; }
at() { _SIM_NOW=$(( T0 + $1 )); _rpc_watch_check; }                     # one pass of the watch at +<s>
passes() { local s; for s in "$@"; do at "$s"; done; }
why() { printf 'reads %s, pages %s [%s]' "$(nreads)" "$(npages)" "$(tr '\n' ' ' < "$D/pages" | cut -c1-160)"; }
DOWN2="RPC PROVIDER DOWN: TIER2 has not answered for 10 min. TIER3 still does; a takeover would be confirmed later than usual."
DOWN3="RPC PROVIDER DOWN: TIER3 has not answered for 10 min. TIER2 still does; a takeover would be confirmed later than usual."
ALL="BOTH RPC PROVIDERS DOWN"

# ── (1) the cadence, through the real main loop ──────────────────────────────────────────────────────────────
# The loop's body runs once per call (its sleep ends the loop); everything it calls that is not the watch is quiet and healthy.
loop_world() {   # loop_world <daemon> <unstaked|staked>: sets WHO
    local region
    region=$(extract_region "$1" '^while \$_running; do' '^done$') || return 1
    eval "run_cycle() {
$region
}"
    WHO=$2
    STATE_DIR="$D"; STATE_FILE="$D/state"; CHECK_INTERVAL=1; _current_interval=1; HEARTBEAT_INTERVAL=2000000000; _last_heartbeat=$(command date +%s)
    VOTE_PUBKEY=fake-vote-account; STANDBY_SELF_FENCE=true; GIVE_BACK_MODE=manual
    rotate_log() { :; }; heartbeat_ping() { :; }; _alpenglow_gate_check() { :; }; _version_startup_check() { :; }; _vat_cycle() { :; }; _fence_rot_check() { :; }
    _g2_step() { :; }; _elapsed_step() { :; }; flush_pending_alerts() { :; }; display_status() { :; }; check_identity_collision() { return 0; }
    _watchdog_sleep() { _running=false; }; sleep() { _running=false; }
    get_local_identity() { if [[ "$WHO" == staked ]]; then echo "$STAKED_PUBKEY"; else echo "$UNSTAKED_PUBKEY"; fi; }
    tier1_check_local_health() { return 0; }; local_check_delinquency() { return 1; }; check_self_fence_isolation() { return 1; }
    save_state() { :; }
    _last_known_identity=""
}
loop() { local s; for s in "$@"; do _SIM_NOW=$(( T0 + s )); _running=true; run_cycle > /dev/null 2>&1; done; }
s_loop_cadence() {   # s_loop_cadence <daemon>
    loop_world "$1" unstaked || { echo "FAIL: no main loop region"; return; }
    local r0 r1 r2 r3 r4
    loop 0 1 599; r0=$(nreads)
    loop 600;     r1=$(nreads)
    loop 601 1199; r2=$(nreads)
    loop 1200;    r3=$(nreads)
    [[ "$r0 $r1 $r2 $r3" == "0 2 2 4" ]] \
        && echo "pass: the first run 600 s after the start, then every 600 s: one getSlot to each provider" \
        || echo "FAIL: reads by +599/+600/+1199/+1200: $r0 $r1 $r2 $r3 (want 0 2 2 4)"
}
s_loop_off() {
    loop_world "$1" unstaked || { echo "FAIL: no main loop region"; return; }
    RPC_WATCH_SECS=0; loop 0 600 1200 7200
    [[ "$(nreads)" == 0 ]] && echo "pass: RPC_WATCH_SECS=0: never read" || echo "FAIL: $(nreads) reads with RPC_WATCH_SECS=0"
}
s_loop_staked() {   # the holder does not ask; once it is unstaked again, the next pass does
    loop_world "$1" staked || { echo "FAIL: no main loop region"; return; }
    loop 0 600 1200 1800; local held; held=$(nreads)
    WHO=unstaked; loop 1801 1802
    [[ "$held" == 0 && "$(nreads)" == 2 ]] && echo "pass: while staked, nothing is read; unstaked again, the watch runs at once" \
        || echo "FAIL: reads while staked $held (want 0), after $(nreads) (want 2)"
}
# ── (2) what keeps it quiet ──────────────────────────────────────────────────────────────────────────────────
s_episode() {   # an open episode: the take path is busy with the providers itself
    passes 0
    FIRST_DELINQUENT_TIME=$(( T0 + 100 )); passes 600 1200; local held; held=$(nreads)
    FIRST_DELINQUENT_TIME=0; passes 1201
    [[ "$held" == 0 && "$(nreads)" == 2 ]] && echo "pass: while a delinquency episode is open, nothing is read; closed, the watch runs at once" \
        || echo "FAIL: reads in the episode $held (want 0), after $(nreads) (want 2)"
}
s_unread() {   # the identity never read, or an unknown one: not known to be the spare
    passes 0
    _last_known_identity=""; passes 600
    _last_known_identity=11111111111111111111111111111113; passes 1200
    [[ "$(nreads)" == 0 ]] && echo "pass: the identity not read yet, or another one: nothing is read" || echo "FAIL: $(nreads) reads"
}
# ── (3) the pages ────────────────────────────────────────────────────────────────────────────────────────────
s_one_miss() {
    T2=down; passes 0 600
    [[ "$(nreads)" == 2 && "$(npages)" == 0 ]] && echo "pass: one run without an answer: no page" || echo "FAIL: $(why)"
}
s_two_misses() {   # s_two_misses <2|3>
    if [[ $1 == 2 ]]; then T2=down; else T3=down; fi
    passes 0 600 1200
    local want; if [[ $1 == 2 ]]; then want=$DOWN2; else want=$DOWN3; fi
    [[ "$(npages)" == 1 && "$(nsaid "⚠️ $want")" == 1 ]] && echo "pass: two runs without an answer: one warning that TIER$1 is down and the other still answers" || echo "FAIL: $(why)"
}
s_once() {
    T2=down; passes 0 600 1200 1800 2400 6000 9600
    [[ "$(npages)" == 1 ]] && echo "pass: while it lasts, no second page" || echo "FAIL: $(why)"
}
s_flake() {
    passes 0; T2=down; at 600; T2=up; at 1200; T2=down; at 1800; T2=up; at 2400
    [[ "$(npages)" == 0 ]] && echo "pass: a miss between two answers, twice: no page" || echo "FAIL: $(why)"
}
s_recovery() {
    T2=down; passes 0 600 1200
    T2=up; passes 1800 2400
    local back; back=$(nsaid "✅ RPC provider TIER2 answers again")
    T2=down; passes 3000 3600
    [[ "$back" == 1 && "$(nsaid "RPC PROVIDER DOWN: TIER2")" == 2 && "$(npages)" == 3 ]] \
        && echo "pass: it answers again: one note; down again later: a new warning" || echo "FAIL: recovery notes $back, $(why)"
}
# ── (4) every provider down ──────────────────────────────────────────────────────────────────────────────────
s_all_down() {
    T2=down; T3=down; passes 0 600 1200
    local first; first=$(npages)
    passes 1800 2400 3000 3600 4200; local quiet; quiet=$(npages)
    passes 4800; local hour; hour=$(npages)
    passes 5400 6000 8400
    [[ "$first $quiet $hour $(npages)" == "1 1 2 3" && "$(nsaid "$ALL")" == 3 && "$(nsaid "RPC PROVIDER DOWN:")" == 0 ]] \
        && echo "pass: both down: one urgent page (no single warnings), again an hour later, and an hour after that" \
        || echo "FAIL: pages at +1200/+4200/+4800/+8400: $first $quiet $hour $(npages) (want 1 1 2 3), $(why)"
}
s_all_down_says() {
    T2=down; T3=down; passes 0 600 1200
    [[ "$(nsaid "$ALL")" == 1 && "$(nsaid "this spare cannot confirm a dead holder. It will not take the staked identity, and will not page a takeover, until one of them answers.")" == 1 ]] \
        && grep -q 'WARN ALERT: BOTH RPC PROVIDERS DOWN' "$D/log" && echo "pass: the urgent page says what the spare cannot do" || echo "FAIL: $(why)"
}
s_second_falls() {
    T2=down; passes 0 600 1200
    T3=down; passes 1800 2400
    [[ "$(npages)" == 2 && "$(nsaid "$DOWN2")" == 1 && "$(nsaid "$ALL")" == 1 ]] \
        && echo "pass: first one down (a warning), then the other: the urgent page" || echo "FAIL: $(why)"
}
s_one_back() {
    T2=down; T3=down; passes 0 600 1200
    T2=up; passes 1800 5400 9000
    local mid; mid=$(npages)
    T3=up; passes 9600
    [[ "$mid" == 2 && "$(nsaid "✅ RPC provider TIER2 answers again")" == 1 && "$(nsaid "✅ RPC provider TIER3 answers again")" == 1 && "$(nsaid "$ALL")" == 1 ]] \
        && echo "pass: one back: a note, and the urgent page stops repeating; the other back: a note" || echo "FAIL: pages after one back $mid (want 2), $(why)"
}
s_only_one() {   # s_only_one: TIER2 not set, TIER3 the only provider
    TIER2_RPC=""; T3=down; passes 0 600 1200
    [[ "$(nreads)" == 2 && "$(grep -c -F -e "$U2" "$D/curl")" == 0 && "$(nsaid "$ALL")" == 1 && "$(npages)" == 1 ]] \
        && echo "pass: only TIER3 set: it alone is asked, and its loss is the urgent page" || echo "FAIL: $(why)"
}
s_same_twice() {   # TIER2 and TIER3 name one provider
    TIER3_RPC=$U2; T2=down; passes 0 600 1200
    [[ "$(nreads)" == 4 && "$(nsaid "$ALL")" == 1 && "$(npages)" == 1 ]] \
        && echo "pass: one provider set twice: asked twice, its loss one urgent page" || echo "FAIL: $(why)"
}
s_retried() {   # the urgent page that Telegram did not take is kept for the retry, like any other
    : > "$D/telegram.down"; T2=down; T3=down; passes 0 600 1200
    [[ "$_pending_alert" == *"$ALL"* ]] && echo "pass: Telegram down: the page is kept and sent again later (the daemon's own retry)" || echo "FAIL: nothing kept [$(printf '%s' "$_pending_alert" | cut -c1-80)]"
}
# ── (5) the read ─────────────────────────────────────────────────────────────────────────────────────────────
s_read() {
    passes 0 600
    local a; a=$(head -1 "$D/curl")
    [[ "$(grep -c -e '-s -m 3 ' "$D/curl")" == 2 && "$(grep -c -F -e 'Cache-Control: no-cache' "$D/curl")" == 2 && "$(nreads)" == 2 && "$(grep -c . "$D/pets")" == 2 ]] \
        && echo "pass: one getSlot each, curl -m 3 with Cache-Control: no-cache, a watchdog pet after each" \
        || echo "FAIL: pets $(grep -c . "$D/pets"), call [$(printf '%s' "$a" | cut -c1-120)]"
}
s_not_an_answer() {   # s_not_an_answer <down|slow|error|html|text|empty>
    T2=$1; passes 0 600 1200
    [[ "$(npages)" == 1 && "$(nsaid "$DOWN2")" == 1 ]] && echo "pass: '$1' is not an answer" || echo "FAIL: '$1' taken as an answer, $(why)"
}
s_no_url() {
    T2=down; T3=error; passes 0 600 1200
    T2=up; T3=up; passes 1800
    T3=html; passes 2400 3000
    local n; n=$(cat "$D/log" "$D/pages" | grep -c -e s3cret -e example.invalid)
    [[ "$n" == 0 && "$(npages)" -ge 3 ]] && echo "pass: no URL in any log line or page ($(npages) pages)" || echo "FAIL: $n lines name a URL, pages $(npages)"
}

# ── run ───────────────────────────────────────────────────────────────────────────────────────────────────────
echo ""; echo "─── (1) the cadence, through the real main loop ───"
check "(1a) the first run and the cadence" "$STANDBY" s_loop_cadence "$STANDBY"
check "(1b) off at 0" "$STANDBY" s_loop_off "$STANDBY"
check "(1c) staked" "$STANDBY" s_loop_staked "$STANDBY"
echo ""; echo "─── (2) what keeps it quiet ───"
check "(2a) an episode open" "$STANDBY" s_episode
check "(2b) the identity unread or unknown" "$STANDBY" s_unread
echo ""; echo "─── (3) the pages ───"
check "(3a) one miss" "$STANDBY" s_one_miss
check "(3b) two: TIER2" "$STANDBY" s_two_misses 2
check "(3b) two: TIER3, the mirror" "$STANDBY" s_two_misses 3
check "(3c) one per change" "$STANDBY" s_once
check "(3d) control: a flake" "$STANDBY" s_flake
check "(3e) the recovery" "$STANDBY" s_recovery
echo ""; echo "─── (4) every provider down ───"
check "(4a) both: hourly" "$STANDBY" s_all_down
check "(4b) what it says" "$STANDBY" s_all_down_says
check "(4c) one, then the other" "$STANDBY" s_second_falls
check "(4d) one back" "$STANDBY" s_one_back
check "(4e) only TIER3 set" "$STANDBY" s_only_one
check "(4f) the same twice" "$STANDBY" s_same_twice
check "(4g) the retry" "$STANDBY" s_retried
echo ""; echo "─── (5) the read ───"
check "(5a) one bounded getSlot" "$STANDBY" s_read
for v in down slow error html text empty; do check "(5b) $v" "$STANDBY" s_not_an_answer "$v"; done
check "(5c) no URL" "$STANDBY" s_no_url

echo ""; echo "─── (M) MUTANTS: every one must turn its scenario red ───"
mut() {   # mut <label> <sed expression> <scenario> [args...]; an argument "@" is the mutant itself
    local label="$1" expr="$2" m r a; shift 2
    m="$_HARNESS_TMP/mut-$(printf '%s' "$label" | tr -c 'A-Za-z0-9' '-').sh"
    mutate "$STANDBY" "$expr" "$m" || return 1
    if ! "${BASH:-bash}" -n "$m" 2>/dev/null; then bad "(M) $label: the mutant does not parse"; return 1; fi
    local args=(); for a in "$@"; do if [[ "$a" == @ ]]; then args[${#args[@]}]=$m; else args[${#args[@]}]=$a; fi; done
    r=$(world "$m" "${args[@]}")
    case "$r" in
        FAIL:*) ok "(M) $label: killed ($(printf '%s' "${r#FAIL: }" | cut -c1-90))" ;;
        pass:*) bad "(M) $label: SURVIVED ($1 still passes)" ;;
        *) bad "(M) $label: no verdict from $1 on the mutant $(head -2 "$_HARNESS_TMP/world.err" 2>/dev/null | tr '\n' ' ' | cut -c1-150)" ;;
    esac
}
mut "not called from the loop"        '/^    _rpc_watch_check   # v0.8/d'                                          s_loop_cadence @
mut "0 does not switch it off"        '/# \[rpc watch: off\]$/ s/ -gt 0 \]\]/ -ge 0 ]]/'                            s_loop_off @
mut "the first run at the start"      '/# \[rpc watch: the first run\]$/ s/_rpc_watch_at=\$now; return 0;/_rpc_watch_at=0;/'  s_loop_cadence @
mut "no cadence"                      '/# \[rpc watch: cadence\]$/d'                                                s_loop_cadence @
mut "the holder asks too"             '/# \[rpc watch: unstaked\]$/d'                                               s_loop_staked @
mut "reads during an episode"         '/# \[rpc watch: no episode\]$/d'                                             s_episode
mut "one miss is down"                '/# \[rpc watch: down\]$/ s/-ge 2 /-ge 1 /'                                    s_one_miss
mut "a page every run"                '/# \[rpc watch: down\]$/ s/ && -z "\${_rpc_watch_down\[i\]:-}"//'             s_once
mut "all down is not urgent"          '/# \[rpc watch: all down\]$/ s/-eq \$configured/-eq 99/'                       s_all_down
mut "no hourly repeat"                '/# \[rpc watch: hourly\]$/ s/-ge 3600/-ge 999999999/'                          s_all_down
mut "no word when it is back"         '/# \[rpc watch: up again\]$/d'                                               s_recovery
mut "any JSON answers"                '/# \[rpc watch: an answer\]$/ s/type == "number" and . >= 0 and . == floor/. != null/'   s_not_an_answer text
mut "an unbounded read"               's/curl -s -m 3 "\$1" -X POST/curl -s "$1" -X POST/'                          s_read
mut "no pet after the read"           '/_watchdog_pet   # §5 per-op pet: a bounded op completed (curl -m 3)$/d'     s_read

results_banner
