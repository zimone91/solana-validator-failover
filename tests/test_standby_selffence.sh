#!/bin/bash
# v0.6.9 (H1): self-fence for the PROMOTED STANDBY. Drives the REAL ported functions on a simulated
# clock, with mocks ONLY at the I/O boundary (curl, timeout, pgrep/kill, notifiers).
# harness: tests/lib/harness.sh — load_seam, harness_clock_shims, ok/bad+banners (this suite's sink
# subset + alert capture stay local). The demote path runs the REAL bounded give_back_identity.
#   (H1-a) frozen confirmed slot fires at >= SELF_FENCE_ISOLATION_SECS (30) — not before
#   (H1-b) no-answer fires ONLY with a baseline (fresh start never arms); with baseline fires at >= 30s
#   (H1-c) N6 sustained + B2 hysteresis: 1 healthy dip does NOT clear; K consecutive healthy clears;
#          the flap (old timer + dip + over-threshold) FIRES
#   (H1-d) the demote calls the REAL bounded give-back → identity flips to our own unstaked +
#          🚨 "STANDBY SELF-FENCE — SWITCHED TO UNSTAKED" page + SELF_FENCE_DEMOTE_TIME armed +
#          takeover episode state reset
#   (H1-e) RE-TAKE LOCKOUT: post-fence, the REAL attempt_takeover refuses (all other gates green)
#          until SELF_FENCE_RETAKE_COOLDOWN elapses; after expiry the take proceeds
#   (H1-f) NON-VACUOUS CONTROL: with the fence knobs zeroed/disabled (same inputs), the old
#          "hold forever unfenced" behavior returns — no demote, still staked
#   (H1-g) structural: the shipped MAIN LOOP STAKED branch dispatches check_self_fence_isolation
#          under STANDBY_SELF_FENCE (v0.6.8 baseline had zero check_self_fence references)
#   (H1-h) 6.3 fix round 2, R6: a PRESENT but non-canonical LOCAL slot / numSlotsBehind / own lastVote
#          fails toward the fencing condition (frozen / behind / lagging), never healthy, never the
#          no-answer path's returns; (H1-h4/h5) fix round 3, S1: a garbage slot is no canonical answer —
#          it keeps the no-answer clock (and a restored backdate) running, in the loop and across a restore;
#          (H1-h6/h7) fix round 4, W1: a garbage-slot cycle adds own-vote-lag (N6) evidence, never removes
#          it — its healthy vote reading neither counts toward the B2 reset nor consumes the restored backdate

set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib/harness.sh"
V068="$HARNESS_DIR/../../0.6.8/failover-v0.6.8/solana-standby-failover.sh"

load_seam "$STANDBY"

# --- fixtures / I/O-boundary mocks ---
STAKED_PUBKEY="StakedPubkey111111111111111111111111111111"
UNSTAKED_PUBKEY="UnstakedPubkey1111111111111111111111111111"
VOTE_PUBKEY="VotePubkey1111111111111111111111111111111"
LOCAL_RPC="http://mock-local"; TIER2_RPC="http://mock-t2"; TIER3_RPC="http://mock-t3"
SOLANA_PATH="/mock"; LEDGER_PATH="/mock/ledger"; VALIDATOR_TYPE="agave"; VALIDATOR_SERVICE="solana"
STANDBY_SELF_FENCE=true
SELF_FENCE_ISOLATION_SECS=30; SELF_FENCE_NOANSWER_SECS=30; SELF_FENCE_MAX_BEHIND=0
SELF_FENCE_VOTE_LAG_SLOTS=32; SELF_FENCE_VOTE_LAG_SECS=20; SELF_FENCE_VOTE_LAG_RESET_CYCLES=3
SETIDENTITY_TIMEOUT=15; SELF_FENCE_HARD_STOP=true; HARD_STOP_REVERIFY_SECS=0
SELF_FENCE_RETAKE_COOLDOWN=600; COLLISION_CHECK_INTERVAL=60; ALERT_THROTTLE=600
TG_ENABLED=false; DRY_RUN=false
KP_UNSTAKED=$(mktemp); echo '[4,5,6]' > "$KP_UNSTAKED"; UNSTAKED_KEYPAIR="$KP_UNSTAKED"
KP_STAKED=$(mktemp); echo '[1,2,3]' > "$KP_STAKED"; STAKED_KEYPAIR="$KP_STAKED"
_ID_FILE=$(mktemp)
trap 'rm -f "$KP_UNSTAKED" "$KP_STAKED" "$_ID_FILE"' EXIT

log_info(){ :; }; log_warn(){ :; }; log_error(){ :; }
send_telegram(){ return 0; }; send_webhook(){ :; }
save_state(){ :; }   # persistence exercised in test_baseline_persistence.sh
sleep(){ :; }        # simulated clock only (see date below)
_SIM_NOW=1700000000
harness_clock_shims

# alert capture (all pages routed here)
_alert_log=""
alert(){ _alert_log+="|$3"; }
alert_info(){ :; }; alert_warn(){ :; }

# identity: file-backed so the timeout mock (runs in $()-subshells) can flip it
get_local_identity(){ cat "$_ID_FILE"; }
# timeout mock — the ONLY path give_back's admin calls go through. rc-0 set-identity applies the flip.
_RC_SETID=0; _RC_REMOVE=0
timeout(){
    case "$*" in
        *set-identity*"$UNSTAKED_KEYPAIR"*) [[ $_RC_SETID -eq 0 ]] && echo "$UNSTAKED_PUBKEY" > "$_ID_FILE"; return $_RC_SETID ;;
        *remove-all*)                       return $_RC_REMOVE ;;
        *systemctl*)                        return 0 ;;
    esac
    return 0
}
pgrep(){ return 1; }; kill(){ return 0; }

# curl mock: getSlot(confirmed) → $_LOCAL_SLOT (or silence when _MODE=noanswer);
# getVoteAccounts(LOCAL, processed) → own lastVote $_OWN_LV vs cluster-max $_CLUSTER_MAX.
_MODE="slot"; _LOCAL_SLOT=100000; _OWN_LV=99995; _CLUSTER_MAX=100000
curl(){
    local data=""; while [[ $# -gt 0 ]]; do [[ "$1" == "-d" ]] && { data="$2"; shift 2; continue; }; shift; done
    case "$data" in
        *getSlot*)   [[ "$_MODE" == "noanswer" ]] && return 7; printf '{"jsonrpc":"2.0","result":%s,"id":1}' "$_LOCAL_SLOT"; return 0 ;;
        *getHealth*) if [[ -n "${_BEHIND:-}" ]]; then printf '{"jsonrpc":"2.0","error":{"code":-32005,"message":"Node is behind","data":{"numSlotsBehind":%s}},"id":1}' "$_BEHIND"; else printf '{"jsonrpc":"2.0","result":"ok","id":1}'; fi; return 0 ;;   # _BEHIND: (R6) only when a case sets it
        *getVoteAccounts*)
            printf '{"jsonrpc":"2.0","result":{"current":[{"votePubkey":"Cluster111","lastVote":%s},{"votePubkey":"%s","lastVote":%s}],"delinquent":[]},"id":1}' \
                "$_CLUSTER_MAX" "$VOTE_PUBKEY" "$_OWN_LV"; return 0 ;;
    esac
    return 7
}

reset_all(){
    echo "$STAKED_PUBKEY" > "$_ID_FILE"; CURRENT_IDENTITY="$STAKED_PUBKEY"
    _alert_log=""; _RC_SETID=0; _RC_REMOVE=0; _MODE="slot"; _BEHIND=""; _LOCAL_SLOT=100000; _OWN_LV=99995; _CLUSTER_MAX=100000
    SELF_FENCE_DEMOTE_TIME=0; _last_lockout_log=0
    _selffence_reset; _delinq_window=""
    STANDBY_SELF_FENCE=true
    SELF_FENCE_ISOLATION_SECS=30; SELF_FENCE_NOANSWER_SECS=30; SELF_FENCE_MAX_BEHIND=0
    SELF_FENCE_VOTE_LAG_SLOTS=32; SELF_FENCE_VOTE_LAG_SECS=20; SELF_FENCE_VOTE_LAG_RESET_CYCLES=3
}
# keep the frozen-slot path quiet while exercising N6 (slot advancing → healthy)
adv(){ _last_confirmed_slot=$(( _LOCAL_SLOT - 50 )); _last_confirmed_advance_ts=$_SIM_NOW; }

title_banner "STANDBY self-fence for the promoted holder (v0.6.9 H1)"

# ── (H1-a) frozen slot: fires at >= 30s, not before ──────────────────────────────────────────
echo ""; echo "─── (H1-a) frozen confirmed slot → demote at >= ${SELF_FENCE_ISOLATION_SECS}s (not before) ───"
reset_all; _SIM_NOW=1700000000
check_self_fence_isolation >/dev/null; rc0=$?           # baseline established
_SIM_NOW=$(( 1700000000 + 29 )); check_self_fence_isolation >/dev/null; rc29=$?
early_fired=$_alert_log
_SIM_NOW=$(( 1700000000 + 31 )); check_self_fence_isolation >/dev/null; rc31=$?
[[ $rc0 -eq 1 && $rc29 -eq 1 && -z "$early_fired" && $rc31 -eq 0 && "$_alert_log" == *"STANDBY SELF-FENCE — SWITCHED TO UNSTAKED"* ]] \
    && ok "(H1-a) held at 29s, fenced at 31s with the SWITCHED TO UNSTAKED page" \
    || bad "(H1-a) wrong (rc0=$rc0 rc29=$rc29 rc31=$rc31 alerts='$_alert_log')"

# ── (H1-d) the demote used the REAL give-back: identity flipped + episode reset + lockout armed ─
echo ""; echo "─── (H1-d) demote = REAL bounded give-back: identity flips, lockout + episode reset ───"
[[ "$(cat "$_ID_FILE")" == "$UNSTAKED_PUBKEY" && "$_alert_log" == *"GAVE BACK — unstaked ✅"* ]] \
    && ok "(H1-d1) real give_back_identity ran (identity=UNSTAKED, GAVE BACK ✅ page)" \
    || bad "(H1-d1) give-back not exercised (id=$(cat "$_ID_FILE") alerts='$_alert_log')"
[[ ${SELF_FENCE_DEMOTE_TIME:-0} -eq $(( 1700000000 + 31 )) && -z "$_delinq_window" && -z "$_last_confirmed_slot" ]] \
    && ok "(H1-d2) SELF_FENCE_DEMOTE_TIME armed at the demote instant; window + fence trackers reset" \
    || bad "(H1-d2) lockout/episode state wrong (t=$SELF_FENCE_DEMOTE_TIME window='$_delinq_window' slot='$_last_confirmed_slot')"

# ── (H1-b) no-answer: never without a baseline; fires with one ────────────────────────────────
echo ""; echo "─── (H1-b) no-answer arms ONLY with a baseline; fires at >= ${SELF_FENCE_NOANSWER_SECS}s ───"
reset_all; _MODE="noanswer"; _SIM_NOW=1700010000
for i in 0 10 20 40 80; do _SIM_NOW=$(( 1700010000 + i )); check_self_fence_isolation >/dev/null; done
nobase_alerts="$_alert_log"
[[ -z "$nobase_alerts" && "$(cat "$_ID_FILE")" == "$STAKED_PUBKEY" ]] \
    && ok "(H1-b1) 80s of silence on a FRESH start (no baseline) → no fence (validator-unreachable path)" \
    || bad "(H1-b1) fenced without a baseline (alerts='$nobase_alerts')"
reset_all; _MODE="slot"; _SIM_NOW=1700020000
check_self_fence_isolation >/dev/null                    # baseline
_MODE="noanswer"
_SIM_NOW=$(( 1700020000 + 5 ));  check_self_fence_isolation >/dev/null; rc_arm=$?   # silence starts
_SIM_NOW=$(( 1700020000 + 20 )); check_self_fence_isolation >/dev/null; rc_mid=$?
_SIM_NOW=$(( 1700020000 + 40 )); check_self_fence_isolation >/dev/null; rc_fire=$?  # 35s silent >= 30
[[ $rc_arm -eq 1 && $rc_mid -eq 1 && $rc_fire -eq 0 && "$_alert_log" == *"SWITCHED TO UNSTAKED"* ]] \
    && ok "(H1-b2) with a baseline the silence timer armed and fenced at ~35s" \
    || bad "(H1-b2) wrong (arm=$rc_arm mid=$rc_mid fire=$rc_fire alerts='$_alert_log')"

# ── (H1-c) N6 + B2 hysteresis on the standby port ─────────────────────────────────────────────
echo ""; echo "─── (H1-c) N6 own-vote-lag: dip does not clear; K clears; flap fires ───"
reset_all; _SIM_NOW=1700030000
healthy(){ _CLUSTER_MAX=100000; _OWN_LV=99995; _LOCAL_SLOT=100000; adv; }   # vlag 5  <= 32
overthr(){ _CLUSTER_MAX=100100; _OWN_LV=100000; _LOCAL_SLOT=100100; adv; }  # vlag 100 > 32
_selffence_votelag_baseline=1; _selffence_votelag_healthy=0
armed=$(( _SIM_NOW - 10 )); _selffence_votelag_since=$armed
healthy; check_self_fence_isolation >/dev/null
[[ "$_selffence_votelag_since" -eq "$armed" && "$_selffence_votelag_healthy" -eq 1 ]] \
    && ok "(H1-c1) ONE healthy dip kept the sustain timer armed (healthy=1 < K)" \
    || bad "(H1-c1) dip wiped the timer (since=$_selffence_votelag_since healthy=$_selffence_votelag_healthy)"
for _ in 1 2 3; do healthy; check_self_fence_isolation >/dev/null; done
[[ "$_selffence_votelag_since" -eq 0 ]] \
    && ok "(H1-c2) K=${SELF_FENCE_VOTE_LAG_RESET_CYCLES} consecutive healthy cycles cleared the timer" \
    || bad "(H1-c2) K healthy did not clear (since=$_selffence_votelag_since)"
_alert_log=""; echo "$STAKED_PUBKEY" > "$_ID_FILE"; CURRENT_IDENTITY="$STAKED_PUBKEY"
_selffence_votelag_baseline=1; _selffence_votelag_healthy=0
_selffence_votelag_since=$(( _SIM_NOW - SELF_FENCE_VOTE_LAG_SECS - 5 ))   # sustained past SECS
healthy; check_self_fence_isolation >/dev/null    # the flap dip
overthr; check_self_fence_isolation >/dev/null    # over threshold again → fires
[[ "$_alert_log" == *"SWITCHED TO UNSTAKED"* ]] \
    && ok "(H1-c3) flap (old timer + 1 dip + over-threshold) FIRED the standby N6 fence" \
    || bad "(H1-c3) flap evaded N6 (alerts='$_alert_log')"

# ── (H1-e) re-take lockout on the REAL attempt_takeover ──────────────────────────────────────
echo ""; echo "─── (H1-e) post-fence re-take lockout: refuses until ${SELF_FENCE_RETAKE_COOLDOWN}s, then takes ───"
reset_all
T_FENCE=1700040000; SELF_FENCE_DEMOTE_TIME=$T_FENCE
echo "$UNSTAKED_PUBKEY" > "$_ID_FILE"; CURRENT_IDENTITY="$UNSTAKED_PUBKEY"
# every OTHER gate green: window triggered, delay served, confirm ok, liveness frozen, no cooldown
_delinq_window="1111111111"; TAKEOVER_DELAY=60; TAKEOVER_COOLDOWN=0; LAST_TAKEOVER_TIME=0
EXTERNAL_CONFIRM_THROTTLE=0; _last_confirm_attempt=0; GOSSIP_VERIFY=false
VOTE_LIVENESS_VERIFY=true; _takeover_alert_sent=""
LAST_LIVENESS_ACTIVE_TIME=0
confirm_delinquency_external(){ return 0; }
staked_is_actively_voting(){ return 1; }   # frozen → fence clear
# v0.7 (B3 s4): pre-pin a back-dated first sample so (a) the hoisted A9a capture never runs a real
# sampler here and (b) the observation-span floor is satisfied — this case tests the H1.3 lockout,
# not the slice-4 span floor (test_blindness_is_life owns that).
_liveness_first_vote=100; _liveness_first_tip=1; _liveness_first_ts=$(( T_FENCE + 100 )); _last_blind_end=0
_takes=0; take_staked_identity(){ _takes=$((_takes+1)); return 0; }
FIRST_DELINQUENT_TIME=$(( T_FENCE + 10 ))
_SIM_NOW=$(( T_FENCE + 300 ))   # inside the lockout, delay long served
attempt_takeover; rc_locked=$?
takes_locked=$_takes
_SIM_NOW=$(( T_FENCE + 601 ))   # lockout expired
attempt_takeover; rc_free=$?
[[ $rc_locked -eq 1 && $takes_locked -eq 0 && $_takes -eq 1 ]] \
    && ok "(H1-e) locked out at +300s (no take) → took at +601s once the cooldown expired and gates re-passed" \
    || bad "(H1-e) lockout wrong (locked rc=$rc_locked takes=$takes_locked; after rc=$rc_free takes=$_takes)"

# ── (H1-f) NON-VACUOUS control: knobs zeroed/disabled → old 'hold forever unfenced' returns ───
echo ""; echo "─── (H1-f) control: fence knobs zeroed (same frozen inputs) → NO demote (old behavior) ───"
reset_all; _SIM_NOW=1700050000
SELF_FENCE_NOANSWER_SECS=0; SELF_FENCE_VOTE_LAG_SLOTS=0; SELF_FENCE_VOTE_LAG_SECS=0
SELF_FENCE_ISOLATION_SECS=99999   # effectively off (same inputs as H1-a otherwise)
check_self_fence_isolation >/dev/null
_SIM_NOW=$(( 1700050000 + 120 )); check_self_fence_isolation >/dev/null; rc_ctl=$?
[[ $rc_ctl -eq 1 && -z "$_alert_log" && "$(cat "$_ID_FILE")" == "$STAKED_PUBKEY" ]] \
    && ok "(H1-f) 120s frozen with the knobs zeroed → still staked, no page (proves H1-a/b/c bite)" \
    || bad "(H1-f) control fenced anyway (rc=$rc_ctl alerts='$_alert_log')"

# ── (H1-h) 6.3 fix round 2, R6 (REG-D): a PRESENT but non-canonical LOCAL value fails toward the fence ─
# Garbage from the holder's own node fails toward "nobody holds the stake": the fencing condition (frozen
# / behind / lagging) — never healthy, never the no-answer path that SELF_FENCE_NOANSWER_SECS=0 disables.
# Pre-fix red (f22d492, M4 "unusable" = no answer): NO fence in all three (the no-answer path at 0; the
# count ignored; "cannot determine" HOLD). Canonical inputs: unchanged (the controls).
echo ""; echo "─── (H1-h) R6: non-canonical LOCAL values → frozen / behind / lagging (never healthy, never no-answer) ───"
reset_all; _SIM_NOW=1700060000; SELF_FENCE_NOANSWER_SECS=0
check_self_fence_isolation >/dev/null                                   # canonical baseline: tracking 100000
_LOCAL_SLOT='"0100000"'                                                 # the JSON string — non-canonical
_SIM_NOW=$(( 1700060000 + 25 )); check_self_fence_isolation >/dev/null; rc1=$?; tr1="$_last_confirmed_slot"
_SIM_NOW=$(( 1700060000 + 30 )); check_self_fence_isolation >/dev/null; rc2=$?
if [[ $rc1 -eq 1 && "$tr1" == "100000" && $rc2 -eq 0 && "$(cat "$_ID_FILE")" == "$UNSTAKED_PUBKEY" && "$_alert_log" == *"SELF-FENCE"* ]]; then
    ok "(H1-h1) a NON-CANONICAL confirmed slot (the JSON string \"0100000\") at SELF_FENCE_NOANSWER_SECS=0 counts as NOT advancing: +25 s no fence (the tracker stays 100000), +30 s → REAL demote (identity flipped, page). Pre-fix: the no-answer path, disabled at 0 — NO fence"
else
    bad "(H1-h1) +25 rc=$rc1 tracker=$tr1 :: +30 rc=$rc2 id=$(cat "$_ID_FILE") alerts='$_alert_log'"
fi
reset_all; _SIM_NOW=1700070000; SELF_FENCE_MAX_BEHIND=150; adv; _BEHIND='"0000300"'
check_self_fence_isolation >/dev/null; rc1=$?; id1=$(cat "$_ID_FILE")
reset_all; _SIM_NOW=1700070000; SELF_FENCE_MAX_BEHIND=150; adv; _BEHIND=100
check_self_fence_isolation >/dev/null; rc2=$?
if [[ $rc1 -eq 0 && "$id1" == "$UNSTAKED_PUBKEY" && $rc2 -eq 1 && "$(cat "$_ID_FILE")" == "$STAKED_PUBKEY" ]]; then
    ok "(H1-h2) a NON-CANONICAL numSlotsBehind (\"0000300\") counts as BEHIND → REAL demote at once; the canonical control (100 <= 150) → still staked. Pre-fix: ignored — NO fence"
else
    bad "(H1-h2) garbage rc=$rc1 id=$id1 :: canonical-100 rc=$rc2 id=$(cat "$_ID_FILE")"
fi
reset_all; _SIM_NOW=1700080000
adv; check_self_fence_isolation >/dev/null                               # healthy N6 baseline (lag 5)
_OWN_LV='"abc"'
adv; _SIM_NOW=$(( 1700080000 + 5 )); check_self_fence_isolation >/dev/null; rc1=$?
adv; _SIM_NOW=$(( 1700080000 + 25 )); check_self_fence_isolation >/dev/null; rc2=$?
if [[ $rc1 -eq 1 && $rc2 -eq 0 && "$(cat "$_ID_FILE")" == "$UNSTAKED_PUBKEY" ]]; then
    ok "(H1-h3) a NON-CANONICAL own lastVote (\"abc\") after a healthy baseline counts as LAGGING: the N6 sustain timer runs from +5 and the REAL demote fires at +25 (>= SELF_FENCE_VOTE_LAG_SECS 20). Pre-fix: cannot determine (HOLD) — NO fence"
else
    bad "(H1-h3) +5 rc=$rc1 :: +25 rc=$rc2 id=$(cat "$_ID_FILE")"
fi

# ── (H1-h4/h5) 6.3 fix round 3, S1 (H-R6-SILENCE): a garbage slot is NOT a canonical answer ───────────
# It keeps (or starts, or backdates from the restored start) the no-answer clock and fences when that
# clock is due, while its frozen clock runs too; only a canonical answer clears either. 5 s cycles,
# NOANSWER 30, ISOLATION 30; a canonical advancing baseline from t0 (C), garbage (G), silence (S; the
# last letter repeats). Pre-fix red (e917c04): garbage CLEARED the no-answer clock and the restored
# backdate — 1..5 garbage cycles then silence fenced at 55/60/65/70/75 s where f22d492 fences at 50
# (de21927: 50 for the text class, 55..75 for the digit class); restored silence 20 s + 1 / 3 garbage
# reads fenced at 35 / 45 s where f22d492 and de21927 fence at 10.
s1_run() {   # $1 = letters, $2 = the garbage JSON token → the fence second from t0, or never
    local seq="$1" i L t0=$_SIM_NOW
    for (( i = 0; i < 40; i++ )); do
        L=${seq:$(( i < ${#seq} ? i : ${#seq} - 1 )):1}
        case "$L" in C) _MODE="slot"; _LOCAL_SLOT=$(( 100000 + i * 12 )) ;; G) _MODE="slot"; _LOCAL_SLOT="$2" ;; S) _MODE="noanswer" ;; esac
        check_self_fence_isolation >/dev/null
        [[ "$(cat "$_ID_FILE")" == "$UNSTAKED_PUBKEY" ]] && { echo $(( _SIM_NOW - t0 )); return; }
        _SIM_NOW=$(( _SIM_NOW + 5 ))
    done
    echo never
}
echo ""; echo "─── (H1-h4/h5) S1: garbage keeps the no-answer clock (in the loop and across a restore) ───"
s1_ok=1; s1_rows=""
for tok in '"abc"' '"0400000123"'; do
    for n in 1 2 3 4 5; do
        _SIM_NOW=1700090000; reset_all
        g=$(printf "%${n}s" | tr ' ' G)
        got=$(s1_run "CCCC${g}S" "$tok")
        [[ "$got" == "50" ]] || { s1_ok=0; bad "(H1-h4) CCCC${g}S $tok: fence at $got, want 50"; }
    done
    s1_rows="$s1_rows ${tok}→50;"
done
[[ $s1_ok -eq 1 ]] && ok "(H1-h4) 1..5 garbage cycles then silence fence at t50 —$s1_rows the no-answer clock starts at the first garbage read (= f22d492; de21927 50 / 55..75). Pre-fix: 55/60/65/70/75"
s1_ok=1
for n in 1 3; do
    _SIM_NOW=1700100000; reset_all; _last_confirmed_slot=100000                  # a restored baseline, restart at t0
    _selffence_noanswer_restore_pending=1; _selffence_restored_noanswer_since=$(( _SIM_NOW - 20 ))   # load_state: staked and silent 20 s at the save
    g=$(printf "%${n}s" | tr ' ' G)
    got=$(s1_run "${g}S" '"abc"')
    [[ "$got" == "10" ]] || { s1_ok=0; bad "(H1-h5) restored silence 20 s + ${n} garbage read(s) then silence: fence at $got, want 10"; }
done
_SIM_NOW=1700110000; reset_all; _last_confirmed_slot=100000
_selffence_noanswer_restore_pending=1; _selffence_restored_noanswer_since=$(( _SIM_NOW - 25 ))   # silent 25 s at the save; the stall younger than a window (no advance backdate)
got_steady=$(s1_run "G" '"abc"')
if [[ $s1_ok -eq 1 && "$got_steady" == "5" ]]; then
    ok "(H1-h5) across a restore: persisted silence 20 s + 1 / 3 garbage reads then silence → fence at t10 (= f22d492 and de21927; pre-fix 35 / 45: the garbage dropped the restored backdate); persisted silence 25 s + STEADY garbage → fence at t5, the restored clock due on a garbage read (f22d492: t5; pre-fix and the panel's one-hunk mutant: t30, via the fresh frozen clock)"
else
    [[ "$got_steady" == "5" ]] || bad "(H1-h5) restored silence 25 s + steady garbage: fence at $got_steady, want 5"
fi

# ── (H1-h6/h7) 6.3 fix round 4, W1 (H4-R6-VOTELAG): a garbage-slot cycle ADDS N6 evidence, never removes it ──
# Per-cycle letters (5 s cycles; the last repeats): C the slot advances and the own vote is current; L the
# slot advances and the own vote lags the same-payload cluster-max by 100 slots; G a garbage slot with the
# own vote current; H a garbage slot with the own vote lagging. N6 at the shipped 32 slots / 20 s /
# RESET_CYCLES 3; ISOLATION and NOANSWER 30. On a G cycle the healthy vote reading must neither count toward
# the B2 reset nor consume the restored backdate. Pre-fix red (7ab7eca; the same on e917c04, whose R6
# fall-through opened it): CCCCLGGGL 60, CCCCLGGGGL 65, CCCCLGGGLGGGL 80, CCCCLLLGGGL 70, (LLLGGG)x5 then L
# 190 (N6 never fired while the alternation lasted) where de21927 and f22d492 fence at 40 / 45 / 40 / 50 /
# 50; restored lag 100 s + GL / GGL / GGGL at grace 0 → 25 / 30 / 35 where they fence at 5 / 10 / 15.
# Controls, identical on every tree: CCCCLHHHL 40; the canonical alternation (LLLCCC)x4 then L 160.
w1_run() {   # $1 = letters, $2 = the garbage JSON token → the fence second from t0, or never
    local seq="$1" i L t0=$_SIM_NOW
    for (( i = 0; i < 60; i++ )); do
        L=${seq:$(( i < ${#seq} ? i : ${#seq} - 1 )):1}
        _MODE="slot"; _CLUSTER_MAX=$(( 200000 + i * 12 )); _OWN_LV=$(( _CLUSTER_MAX - 1 ))
        case "$L" in
            C) _LOCAL_SLOT=$(( 100000 + i * 12 )) ;;
            L) _LOCAL_SLOT=$(( 100000 + i * 12 )); _OWN_LV=$(( _CLUSTER_MAX - 100 )) ;;
            G) _LOCAL_SLOT="$2" ;;
            H) _LOCAL_SLOT="$2"; _OWN_LV=$(( _CLUSTER_MAX - 100 )) ;;
        esac
        check_self_fence_isolation >/dev/null
        [[ "$(cat "$_ID_FILE")" == "$UNSTAKED_PUBKEY" ]] && { echo $(( _SIM_NOW - t0 )); return; }
        _SIM_NOW=$(( _SIM_NOW + 5 ))
    done
    echo never
}
echo ""; echo "─── (H1-h6/h7) W1: a garbage-slot cycle adds N6 evidence, never removes it (in the loop and across a restore) ───"
w1_ok=1; w1_rows=""
for tok in '"abc"' '"0400000123"'; do
    for row in CCCCLGGGL:40 CCCCLGGGGL:45 CCCCLGGGLGGGL:40 CCCCLLLGGGL:50 CCCCLLLGGGLLLGGGLLLGGGLLLGGGLLLGGGL:50 CCCCLHHHL:40 CCCCLLLCCCLLLCCCLLLCCCLLLCCCL:160; do
        _SIM_NOW=1700120000; reset_all
        got=$(w1_run "${row%%:*}" "$tok")
        [[ "$got" == "${row##*:}" ]] || { w1_ok=0; bad "(H1-h6) ${row%%:*} $tok: fence at $got, want ${row##*:}"; }
    done
done
[[ $w1_ok -eq 1 ]] && ok "(H1-h6) in the loop, garbage \"abc\" and \"0400000123\": CCCCLGGGL → 40, CCCCLGGGGL → 45, CCCCLGGGLGGGL → 40, CCCCLLLGGGL → 50, (LLLGGG)x5 then L → 50 (= de21927 and f22d492; pre-fix 60 / 65 / 80 / 70 / 190 — the G cycles' healthy vote readings reset the sustain timer), controls CCCCLHHHL → 40 and the canonical (LLLCCC)x4 then L → 160 (every tree)"
w1_ok=1
for row in GL:5 GGL:10 GGGL:15 HL:0; do
    _SIM_NOW=1700130000; reset_all; _last_confirmed_slot=100000   # a restored baseline, restart at t0 (grace 0)
    _selffence_votelag_baseline=1; _selffence_votelag_healthy=0   # load_state: staked, lagging 100 s at the save
    _selffence_votelag_restore_pending=1; _selffence_restored_votelag_since=$(( _SIM_NOW - 100 ))
    got=$(w1_run "${row%%:*}" '"abc"')
    [[ "$got" == "${row##*:}" ]] || { w1_ok=0; bad "(H1-h7) restored lag 100 s + ${row%%:*}: fence at $got, want ${row##*:}"; }
done
[[ $w1_ok -eq 1 ]] && ok "(H1-h7) across a restore (persisted lag 100 s, grace 0): GL → 5, GGL → 10, GGGL → 15 — the garbage cycles' healthy vote readings leave the restored backdate to the first lagging read (= de21927 and f22d492; pre-fix 25 / 30 / 35: the first G consumed and dropped it); control HL → 0 (every tree)"

# ── (H1-g) structural: MAIN LOOP dispatch + v0.6.8 baseline had nothing ───────────────────────
echo ""; echo "─── (H1-g) shipped STAKED branch dispatches the fence; v0.6.8 had zero ───"
n_dispatch=$(sed -n '/MAIN LOOP/,$p' "$STANDBY" | grep -c 'check_self_fence_isolation')
# WINDOW: the branch head to the STANDBY_SELF_FENCE gate. Widened 8 → 16 in the v0.7 Block 6.2
# panel fix round, when the branch gained a comment block and the L3-N1 episode close
# (_g2_reset — a pure in-memory variable reset, zero I/O, so the self-fence is still the first
# statement that ACTS). The claim is unchanged: the STAKED branch gates the fence on the knob.
# The "first thing that ACTS" half is held separately: test_g2_provider (9d) pins the standby's
# outside-region G2 sites at exactly 3, so a future I/O-bearing insertion here is a red there.
[[ $n_dispatch -ge 1 ]] && grep -A16 '======== STAKED (took over)' "$STANDBY" | grep -q 'STANDBY_SELF_FENCE' \
    && ok "(H1-g1) main-loop STAKED branch gates check_self_fence_isolation on STANDBY_SELF_FENCE" \
    || bad "(H1-g1) dispatch missing/ungated (n=$n_dispatch)"
if [[ -f "$V068" ]]; then
    v8=$(grep -c 'check_self_fence' "$V068")
    [[ $v8 -eq 0 ]] && ok "(H1-g2) v0.6.8 baseline: 0 check_self_fence references → H1 genuinely new (non-vacuous)" \
                    || bad "(H1-g2) v0.6.8 already had a standby self-fence ($v8)"
else
    echo "  ⏭ SKIP: (H1-g2) v0.6.8 baseline not present to compare"
fi

# ── (H1-i) the re-take lockout ends with its window ───────────────────────────────────────────
# SELF_FENCE_DEMOTE_TIME is a mono stamp of one boot; load_state cannot tell how old a stamp of another boot is and re-holds
# it in full. So the main loop clears it once the window has passed. Here the REAL main loop runs one cycle, with the REAL
# save_state / load_state, <since> seconds after a self-fence; then the REAL attempt_takeover with every other gate green
# is asked once; then the host reboots (another boot id, the mono clock starts again at 50).
echo ""; echo "─── (H1-i) the lockout's mark is cleared once its window has passed: a reboot does not start it again ───"
lk_run() {   # lk_run <script> <unstaked|behind|staked> <since> → mem=<mark>|file=<mark saved>|reboot=<mark after it>|lines=<log lines>|takes=<n>|role=<saved>
    local script="$1" who="$2" since="$3" cut region d spk="$STAKED_PUBKEY" upk="$UNSTAKED_PUBKEY"
    region=$(extract_region "$script" '^while \$_running; do' '^done$') || { echo "region=EMPTY"; return 0; }
    cut=$(mktemp); sed -n '1,/MAIN LOOP/p' "$script" > "$cut"; d=$(mktemp -d)
    (
        set +e
        # shellcheck disable=SC1090
        source "$cut" > /dev/null 2>&1
        eval "run_cycle() {
$region
}"
        STAKED_PUBKEY="$spk"; UNSTAKED_PUBKEY="$upk"; VOTE_PUBKEY="VotePubkey1111111111111111111111111111111"
        STATE_DIR="$d"; STATE_FILE="$d/state-standby"; SELF_FENCE_RETAKE_COOLDOWN=600; STANDBY_SELF_FENCE=true; GIVE_BACK_MODE=manual
        CHECK_INTERVAL=1; _current_interval=1; _last_heartbeat=$(command date +%s); HEARTBEAT_INTERVAL=2000000000
        T0=1700000000; _SIM_NOW=$T0; BOOT=boot-a
        mono_now() { echo "$_SIM_NOW"; }; boot_id() { echo "$BOOT"; }
        rotate_log() { :; }; heartbeat_ping() { :; }; _alpenglow_gate_check() { :; }; _version_startup_check() { :; }; _vat_cycle() { :; }; _fence_rot_check() { :; }
        _g2_step() { :; }; _elapsed_step() { :; }; flush_pending_alerts() { :; }; display_status() { :; }; check_identity_collision() { return 0; }
        _watchdog_pet() { :; }; _watchdog_sleep() { _running=false; }; sleep() { _running=false; }; curl() { return 7; }
        LK=0; log_info() { case "$*" in *"Re-take lockout over"*) LK=$(( LK + 1 )) ;; esac; }; log_warn() { :; }; log_error() { :; }
        alert() { return 0; }; alert_warn() { :; }; alert_info() { :; }; send_telegram() { return 0; }; send_webhook() { :; }
        get_local_identity() { if [[ "$who" == staked ]]; then echo "$STAKED_PUBKEY"; else echo "$UNSTAKED_PUBKEY"; fi; }
        tier1_check_local_health() { [[ "$who" != behind ]]; }   # behind: the cycle ends early, before its own save
        local_check_delinquency() { return 1; }; check_self_fence_isolation() { return 1; }
        CURRENT_IDENTITY="$UNSTAKED_PUBKEY"; SELF_FENCE_DEMOTE_TIME=$T0; save_state            # as the self-fence demote saves it
        _SIM_NOW=$(( T0 + since ))
        _running=true; run_cycle > /dev/null 2>&1
        mem=$SELF_FENCE_DEMOTE_TIME
        file=$(grep '^SELF_FENCE_DEMOTE_MONO=' "$STATE_FILE" | cut -d= -f2)
        role=$(grep '^ROLE_AT_SAVE=' "$STATE_FILE" | cut -d= -f2)
        _delinq_window="1111111111"; TAKEOVER_DELAY=60; TAKEOVER_COOLDOWN=0; LAST_TAKEOVER_TIME=0; EXTERNAL_CONFIRM_THROTTLE=0
        _last_confirm_attempt=0; GOSSIP_VERIFY=false; VOTE_LIVENESS_VERIFY=true; _takeover_alert_sent=""; LAST_LIVENESS_ACTIVE_TIME=0
        confirm_delinquency_external() { return 0; }; staked_is_actively_voting() { return 1; }
        _liveness_first_vote=100; _liveness_first_tip=1; _liveness_first_ts=$(( _SIM_NOW - 200 )); _last_blind_end=0
        FIRST_DELINQUENT_TIME=$(( _SIM_NOW - 100 )); takes=0; take_staked_identity() { takes=$(( takes + 1 )); return 0; }
        attempt_takeover > /dev/null 2>&1
        SELF_FENCE_DEMOTE_TIME=0; BOOT=boot-b; _SIM_NOW=50; load_state > /dev/null 2>&1          # the host rebooted
        printf 'mem=%s|file=%s|reboot=%s|lines=%s|takes=%s|role=%s\n' "$mem" "$file" "$SELF_FENCE_DEMOTE_TIME" "$LK" "$takes" "$role"
    )
    rm -rf "$d" "$cut"
}
LK_OVER="mem=0|file=0|reboot=0|lines=1|takes=1|role=unstaked"                                  # cleared: no lockout after the reboot
LK_HELD="mem=1700000000|file=1700000000|reboot=50|lines=0|takes=0|role=unstaked"             # kept: no take; the reboot re-holds it in full
got=$(lk_run "$STANDBY" unstaked 600)
[[ "$got" == "$LK_OVER" ]] && ok "(H1-i1) 600 s after the self-fence, a quiet cycle: the mark cleared in memory and in the file, one log line; a reboot starts no lockout" || bad "(H1-i1) $got"
got=$(lk_run "$STANDBY" unstaked 599)
[[ "$got" == "$LK_HELD" ]] && ok "(H1-i2) 599 s: the mark kept, the take refused; a reboot holds the lockout in full" || bad "(H1-i2) $got"
got=$(lk_run "$STANDBY" unstaked 0)
[[ "$got" == "$LK_HELD" ]] && ok "(H1-i3) right after the self-fence: no re-take (as before), the mark kept" || bad "(H1-i3) $got"
got=$(lk_run "$STANDBY" behind 600)
[[ "$got" == "$LK_OVER" ]] && ok "(H1-i4) the cycle that ends early (the node behind): the mark cleared and saved all the same" || bad "(H1-i4) $got"
got=$(lk_run "$STANDBY" staked 600)
[[ "$got" == "mem=0|file=0|reboot=0|lines=1|"*"|role=staked" ]] && ok "(H1-i5) a staked node: cleared too, saved with its role" || bad "(H1-i5) $got"
got=$(lk_run "$STANDBY" staked 599)
[[ "$got" == "mem=1700000000|file=1700000000|reboot=50|lines=0|"*"|role=staked" ]] && ok "(H1-i6) a staked node before the window ends: kept" || bad "(H1-i6) $got"
lk_mutant() {   # lk_mutant <label> <sed expression> <who> <since> <what a correct daemon gives>: the mutant must give something else
    local m; m=$(mktemp)
    mutate "$STANDBY" "$2" "$m" || { rm -f "$m"; return 1; }
    got=$(lk_run "$m" "$3" "$4")
    if bash -n "$m" 2>/dev/null && [[ -n "$got" && "$got" != "$5" ]]; then ok "(H1-iM) $1: killed ($got)"; else bad "(H1-iM) $1: SURVIVED or broken ($got)"; fi
    rm -f "$m"
}
lk_mutant "the main loop never clears it"    '/# \[lockout: every cycle\]$/d'                                      unstaked 600 "$LK_OVER"
lk_mutant "cleared before its window ends"   '/# \[lockout: over\]$/ s/-ge ${SELF_FENCE_RETAKE_COOLDOWN:-600}/-ge 0/'  unstaked 599 "$LK_HELD"
lk_mutant "cleared a second late"            '/# \[lockout: over\]$/ s/-ge ${SELF_FENCE_RETAKE_COOLDOWN:-600}/-gt ${SELF_FENCE_RETAKE_COOLDOWN:-600}/'  unstaked 600 "$LK_OVER"
lk_mutant "cleared but not saved"            '/# \[lockout: saved\]$/d'                                           behind 600 "$LK_OVER"

results_banner
