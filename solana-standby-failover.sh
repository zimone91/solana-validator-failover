#!/bin/bash

# bash 5.2+ made "&" special in ${var//pat/replacement} (patsub_replacement, ON by default): the
# replacement's "&" expands to the matched text, which silently corrupts _html_escape's "&lt;"/"&gt;"
# on Ubuntu 24.04 / Debian 12 — broken Telegram HTML = CRITICAL alerts silently failing to send.
# This codebase is written against bash-3.2 substitution semantics; restore them everywhere.
# (No-op error on bash < 5.2, hence the || true.)
shopt -u patsub_replacement 2>/dev/null || true

# v0.7 (Block 7, B7.6): THE version string - the one the operator reads. The start banner, the start pages and --version say this constant, never a literal (they said v0.6.9 / v0.6.10 on a v0.7
# daemon). The facts job pins it equal in both daemons and both deploy scripts, equal to the version of the CHANGELOG's first release heading, and carried by the env templates' line 2, the
# manual's title and the notification entries. `--version` answers only when this file is EXECUTED (a sourced copy - the test seam, an operator's `source` - never exits here), before anything else
# runs: no environment, no file, no network.
FO_VERSION="0.8.0-rc1"
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == "--version" ]]; then
    _fo_name=${0##*/}; _fo_name=${_fo_name%.sh}
    printf '%s %s\n' "$_fo_name" "$FO_VERSION"; exit 0
fi

# Monotonic clock for every SAFETY duration. Wall clock (`date +%s`) is steppable — a single NTP
# makestep during an incident was measured to instantly mature the takeover delay, defeat the
# vote-liveness fence, and disarm the self-fence timers. /proc/uptime cannot step. Wall clock
# remains for logging/display only; no safety decision may compare wall-clock values.
# The test harness fallback (no /proc/uptime, e.g. the macOS test box) uses `date +%s`, which the
# suites already mock — a fake-clock suite therefore drives this helper through its `date` mock by
# shadowing `mono_now` (see tests). On the Linux deploy target /proc/uptime always exists.
mono_now() {
    local up
    if [[ -r /proc/uptime ]]; then
        read -r up _ < /proc/uptime
        up=${up%%.*}
        [[ $up -lt 1 ]] && up=1   # never emit 0: a 0 stamp means "unset" to the lockout/cooldown gates
        printf '%s' "$up"
    else
        date +%s
    fi
}

# v0.7 (Block 6.3 fix round, M4 — INT-4/N7): THE ONE canonical-integer validator for every EXTERNAL
# integer the take path, the proof providers and the self-fence do arithmetic on (RPC slot numbers,
# lastVote, getBlockTime, numSlotsBehind, the pairing token's fields). BYTE-IDENTICAL in both daemons.
# Returns 0 iff $1 is a canonical unsigned decimal (^(0|[1-9][0-9]{0,18})$) that bash's signed 64-bit
# arithmetic HOLDS (<= 2^63-1). Why a validator and not `^[0-9]+$` + arithmetic: bash reads a leading
# zero as OCTAL — "0005000" silently becomes 2560, and "0009999" is an arithmetic ERROR that discards
# the WHOLE enclosing top-level command (measured on 3.2.57 and 5.2.37: the main `while` loop ends,
# `Main loop exited.` runs) — and 20+ digit strings (e.g. 2^64+N) WRAP modulo 2^64 without a word.
# Only a non-agave (hostile or broken) endpoint produces either shape: a leading zero arrives only as a
# JSON STRING (a JSON number cannot carry one); an overlong value arrives as a plain JSON number too
# (jq >= 1.7 prints big literals verbatim — measured on jq 1.7.1 and 1.8.2).
# NEVER an arithmetic operand. What non-canonical MEANS is per caller class (6.3 fix round 3, S6 —
# the R5/R6/S1/S2 callers no longer treat it "like an unusable read"): the take path and the proof
# providers read it as UNUSABLE at that site (cannot-determine / blind / not-delinquent); the HOLDER
# self-fence reads a present non-canonical LOCAL value as the FENCING condition (frozen / behind /
# lagging, and no CANONICAL answer so the no-answer clock keeps running) — never healthy, never the
# no-answer early return that SELF_FENCE_NOANSWER_SECS=0 disables (R6, S1); load_state re-holds a
# non-canonical lockout/cooldown IN FULL (fail toward held), counts a non-canonical SAVE_TS as stale,
# restores a stall/silence/lag stamp as ANCIENT behind the first-read evidence and a slot as 0 with the
# backdate pending past the reference read (R5, S2; fix round 4, W2) — see _state_get for the per-value
# list; the PRIMARY's opt-in latency demote (MAX_VOTE_LATENCY > 0; its own caller class) reads a
# non-canonical LOCAL answer in tier1_get_vote_latency as ERR (-1 — no demote count), and non-canonical
# TIER2 fields in verify_latency_tiered as "Tier 2 unreachable — trusting local" (the local count
# confirms the demote). (The 19-digit bound beyond the regex closes the 2^63..10^19-1 band, which the
# regex alone admits and bash would wrap negative.)
_canon_uint() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,18})$ ]] || return 1
    [[ ${#1} -lt 19 ]] && return 0
    [[ $((10#${1:0:18})) -lt 922337203685477580 ]] && return 0
    [[ $((10#${1:0:18})) -eq 922337203685477580 && ${1:18:1} -le 7 ]]
}

# Boot identity for the cross-reboot state semantics (see load_state): mono_now stamps are only
# comparable within the boot that wrote them. save_state records BOOT_ID next to every persisted
# safety stamp; load_state compares it to the current boot and fails restored lockouts/cooldowns
# toward HELD on any mismatch. Empty when unreadable (e.g. the macOS test harness).
boot_id() {
    local b=""
    if [[ -r /proc/sys/kernel/random/boot_id ]]; then
        read -r b _ < /proc/sys/kernel/random/boot_id
    fi
    printf '%s' "$b"
}

# Rollback safety (dual-write): the LEGACY state keys keep WALL-clock values so a daemon <= v0.6.10
# reading this file after a rollback computes correct elapsed times with its wall arithmetic — no
# "delete the state files first" operator step on the one path where nobody reads instructions.
# The *_MONO twins carry the authoritative monotonic stamps this daemon uses; load_state prefers
# them and never does arithmetic on the legacy keys. Derived per save as (wall_now - mono_elapsed),
# which self-corrects for wall steps between the event and the save. 0 stays 0 ("unset" must
# survive the conversion). _SAVE_W/_SAVE_M are sampled once per save_state call.
_m2w() {
    local m="$1"
    if [[ "$m" =~ ^[0-9]+$ ]] && [[ $m -gt 0 ]]; then
        printf '%s' $(( _SAVE_W - _SAVE_M + m ))
    else
        printf '0'
    fi
}

# ============================================================================
# Solana STANDBY Node Failover Protection v0.6.10 (THREE-TIER RPC)
# Runs on HOT SPARE node. Monitors via 3-tier RPC.
#
# THREE-TIER (STANDBY perspective):
#   LOCAL RPC    : detect staked identity delinquency (FREE, every cycle)
#   Tier 1 LOCAL : check OWN health (am I caught up? can I take over?)
#   Tier 2 PAID  : confirm delinquency (only when window triggered)
#   Tier 3 PUBLIC: fallback confirmation + gossip verify PRIMARY dropped
#
# FLOW:
#   LOCAL: staked delinquent? → yes → push to window → 7/10? → yes →
#   EXTERNAL CONFIRM (T2 or T3) → gossip check → TAKE OVER
#   Alchemy only called for confirmation (saves CU)
#
# ============================================================================

set +e

# ========================= CONFIG (defaults, overridden by failover-standby.env) ==
# --- Node ---
NODE_NAME="MY_VALIDATOR-STANDBY"
VALIDATOR_TYPE="agave"

# --- Paths ---
STAKED_KEYPAIR="/root/solana/mainnet-validator-keypair.json"
UNSTAKED_KEYPAIR="/root/solana/unstaked-standby.json"
SOLANA_PATH="$HOME/.local/share/solana/install/active_release/bin"
LEDGER_PATH=""
CONFIG_TOML=""
VALIDATOR_SERVICE="solana"                # systemd unit name of the validator (ledger auto-detect fallback)

# --- Three-Tier RPC ---
LOCAL_RPC="http://127.0.0.1:8899"                                               # Tier 1: own health check
TIER2_RPC=""                                                                     # Tier 2: paid RPC (Alchemy/Helius/Triton)
TIER3_RPC="https://api.mainnet-beta.solana.com"                                  # Tier 3: confirm + gossip

# --- Monitoring ---
VOTE_PUBKEY=""                            # vote account pubkey (REQUIRED!)
STAKED_PUBKEY_OVERRIDE=""                 # if set, skip deriving from keypair

# --- Thresholds ---
CHECK_INTERVAL=5                          # seconds between checks (normal mode)
TURBO_INTERVAL=1                          # seconds between checks (turbo: when delinquency detected)
# shellcheck disable=SC2034  # reserved: legacy var still written by deploy/env, kept for compat
DELINQUENCY_RETRIES=5                     # (legacy, used by deploy) replaced by sliding window
# shellcheck disable=SC2034  # reserved: config knob (STANDBY has no ping path; honored on PRIMARY)
CONNECTIVITY_TIMEOUT=2
STARTUP_GRACE=30
TAKEOVER_COOLDOWN=120
# v0.6.1 (F2): min seconds between external re-confirm attempts while a triggered
# window is "held" because T2+T3 are unreachable. Stops turbo (1s) from hammering
# dead external RPCs every cycle. The window is preserved across the throttle.
EXTERNAL_CONFIRM_THROTTLE=12

# How far behind = delinquent (0 = use RPC delinquent list as-is)
MAX_DELINQUENT_SLOTS=0

# --- Safety ---
# v0.5.9: DRY_RUN=true is the safe default. Live mode requires explicit DRY_RUN=false in env.
DRY_RUN=true
TAKEOVER_DELAY=60                         # seconds of confirmed delinquency before takeover (v0.7 AG-3: the pairing rule: >= the holder's HOLDER_GAP_DEMOTE_SECS (30) + 30)
# v0.7 (AG-3.1): THE ARM SWITCH. Alpenglow mode is the default and the spare only PAGES (TAKEOVER WITHHELD); the ARMED cold take is an opt-in. ONLY the literal `true` arms it - any other value
# (TRUE, 1, yes, a typo, a trailing space) is NOT armed and says so once at startup. Arming is the operator's ceremony (docs/SAFETY.md, "Armed cold take"): the take is a SET-IDENTITY with an empty vote
# history, so it is safe only when both conditions of DESIGN-AG 2.3 hold at the moment of the take: (i) the holder has relinquished (demoted, or dead and not coming back staked - every restart boots
# unstaked) - what the existing gate chain proves (episode, TAKEOVER_DELAY, external confirm, gossip, vote liveness, the fresh re-check, the own-view veto) - and (ii) the spare's root is above the holder's last
# real vote by AG_TAKE_MARGIN_SLOTS (below). The pairing rule: this spare's TAKEOVER_DELAY must be >= the holder's HOLDER_GAP_DEMOTE_SECS + 30 (P cannot read this env; the defaults are 60 >= 30 + 30).
# The residual (accepted for this slice): a holder whose WHOLE HOST was frozen and thaws after the take votes for at most one monitor cycle before its gap rule demotes it.
AG_ARMED_TAKE=false
# v0.7 (AG-3.2): the readiness margin, in slots: the spare takes only if its own finalized slot (= its root under Alpenglow) is at least this far above the holder's last observed lastVote.
# Derivation: a partitioned holder keeps casting votes nobody sees until its own self-fence fires - Internet-lost at 24 to 34 s since rc2 F22 (6 failed rounds: five sleeps of 3 s and six failed checks of 1.5 to 2.5 s, 5.5 s a round measured; not pinned by a test), frozen-slot and no-answer at 30 s -
# plus one cycle (3 s) and the demote (1 s): <= 34 s (the Internet-lost rung is level with that at its latest and is not what the bound rests on: a holder cut off from the cluster is also on the frozen-slot, no-answer and vote-lag rungs); at the conservative 5 slots/s that is 170 slots; the on-chain lastVote understates the real last vote by <= ~8 slots (DESIGN-AG 1.2):
# 170 + 8 = 178, rounded up to 200. A canonical integer >= 150 (below 150 the daemon refuses to start, like the delay floor).
AG_TAKE_MARGIN_SLOTS=200
# v0.7 (Block 3, slice 4): page when a delinquency episode has been held >= this many seconds with
# no takeover (blindness re-anchors, provider flips and span-floor holds can hold the take
# SILENTLY — see _maybe_starvation_page). Repeats per ALERT_THROTTLE; 0 = off. Observability only —
# changes no verdict, triggers no action.
TAKEOVER_STARVATION_ALERT_SECS=300
GOSSIP_VERIFY=true                        # verify PRIMARY dropped via gossip
GIVE_BACK_MODE="manual"                   # "manual" = never auto give-back (the only implemented mode — v0.6.9 M6: "auto" is coerced to manual with a warning)

# --- STANDBY self-fence for the PROMOTED holder (v0.6.9 H1 — ported from the PRIMARY) ---
# After a takeover this node HOLDS and VOTES the staked identity — and inherits the PRIMARY's residual:
# a partitioned-but-voting promoted STANDBY + a BACKUP at TAKEOVER_DELAY=120s is the documented
# SPLIT-BRAIN-RESIDUAL scenario. While STAKED, watch LOCAL signals ONLY (an external-RPC outage must
# never trigger a demote) and give the identity back to our OWN unstaked key during the partition —
# before a heal can double-sign. Same signals, same knob names, same defaults as the PRIMARY:
# frozen confirmed slot / silent LOCAL RPC / N6 own-vote-lag (with B2 hysteresis) / optional getHealth.
# Fail-safe: it can ONLY ever lead to give_back_identity (the safe direction) + the re-take lockout.
STANDBY_SELF_FENCE=true                   # master kill switch (false = old v0.6.8 "hold unfenced" behavior)
SELF_FENCE_ISOLATION_SECS=30              # LOCAL getSlot(confirmed) must advance within this window
SELF_FENCE_MAX_BEHIND=150                 # optional LOCAL getHealth "behind by >N" demote (0 = off)
SELF_FENCE_NOANSWER_SECS=30               # continuous LOCAL no-answer while staked (baseline-armed; 0 = off)
SELF_FENCE_VOTE_LAG_SLOTS=32              # N6: own-vote lag past same-payload cluster-max (0 = off)
SELF_FENCE_VOTE_LAG_SECS=20               # N6: sustained seconds over threshold before demoting (0 = off)
SELF_FENCE_VOTE_LAG_RESET_CYCLES=3        # B2 hysteresis: consecutive healthy cycles to clear the sustain timer (>= 2)
# v0.6.9 (H4, B1 parity): bound every take/give-back admin-socket call (same socket get_local_identity
# wraps in `timeout 8`). On a GIVE-BACK (holder demote) timeout, escalate per SELF_FENCE_HARD_STOP; on a
# TAKE (spare promote) timeout, NEVER escalate — re-read what applied and fail toward NOT taking.
SETIDENTITY_TIMEOUT=15
# v0.6.9 (H1, B1 port): when a give-back (demote) wedges and the identity did not flip, hard-stop the
# validator (systemctl stop → SIGTERM → SIGKILL, verified + re-verified per H2) so the
# staked identity provably stops voting. false = alert only (NOT recommended — leaves the gap open).
SELF_FENCE_HARD_STOP=true
# v0.6.9 (H2): re-verify the hard-stop after this many seconds (>= typical RestartSec) — a directly-
# killed validator under Restart=always resurrects VOTING STAKED after the immediate verify passed.
# (The v0.6.9 hard stop also masked the unit with `mask --runtime`; v0.7 rc1 F18 dropped that: a runtime mask is
# shadowed by a unit file under /etc/systemd/system. The blocking `systemctl stop` is the REQUESTED STOP that
# Restart= respects - see the primary's HARD_STOP_REVERIFY_SECS comment for the measurement.)
HARD_STOP_REVERIFY_SECS=15
# v0.7 (rc1 F19): after the SIGKILL the process needs time to be GONE - a validator with a large resident set takes seconds to be torn down (~2.4 s measured for ~150 GB), and the old verify,
# ONE read 1 s after the kill, called such a stop "still running" (HARD STOP FAILED). The ladder now polls the validator once per second for up to this many seconds (floor 1) and calls the stop
# FAILED only when the process is still there at the bound; the H2 re-verify above then runs exactly as before (same knob and semantics as the primary's).
HARD_STOP_EXIT_WAIT_SECS=15
# v0.6.9 (H1.3, safety-critical): post-self-fence RE-TAKE LOCKOUT. After a self-fence demote the staked
# vote account WILL look delinquent+frozen (WE were the voter and we stopped) — every normal takeover
# gate would pass and this node would re-take the identity it just dropped. attempt_takeover refuses
# until this many seconds elapse AND all normal gates (external confirm + vote-liveness) pass fresh.
# 0 disables the lockout (NOT recommended). FAILURE DIRECTION: toward NOT taking (availability loss).
SELF_FENCE_RETAKE_COOLDOWN=600
# v0.6.9 (M5): collision detector — while STAKED, compare gossip's view of the staked pubkey's endpoint
# (T2/T3) against our OWN (LOCAL). 2 consecutive mismatch strikes → 🚨 page. DETECTION-ONLY, never demotes.
COLLISION_CHECK_INTERVAL=60

# v0.6.5 (F3): ALLOW_TAKEOVER_WHEN_EXTERNAL_RPC_DOWN is DEPRECATED and ignored. It promised an
# emergency local-only takeover when both external RPCs are down, but the authoritative vote-liveness
# fence ALSO needs T2/T3 to sample lastVote — with both externals down it returns "cannot determine →
# BLOCK", so the takeover blocks regardless. The one explicit emergency local-only path is
# ALLOW_UNFENCED_TAKEOVER=true + VOTE_LIVENESS_VERIFY=false (which removes the split-brain fence). If
# the old knob is still set true in an env, startup_checks warns and the value is otherwise unused.

# --- Vote-liveness fence (v0.6.2 C1/N4; AUTHORITATIVE in v0.6.3 Block 1) ---
# The authoritative split-brain fence: is the staked vote account producing votes RIGHT NOW?
# Topology-independent — it does not care which IP/port holds the identity or how many servers
# exist, only whether SOMEONE is voting it. ALL roles (incl. BACKUP) use it. v0.6.3 makes this
# the SINGLE authoritative gate (gossip is advisory only — a staked pubkey's gossip entry persists
# ~48h in CRDS, so a stale entry must not block a takeover that liveness has cleared).
VOTE_LIVENESS_VERIFY=true
# v0.7 (Block 3, slice 3 / AUDIT-5 A3): EPSILON 2 → 0 — ANY forward movement of lastVote is life.
# Measured: at ε=2 a still-voting holder advancing +1..+2 slots over the window read FROZEN and the
# spare TOOK under a live holder (single honest RPC, zero clock skew); at ε=0 it never took.
# DEPENDENCY: ε=0 PRESUMES the provider-pinned pair (slice 2, staked_is_actively_voting) — only a
# same-vantage pair may render FROZEN, so cross-provider lag can no longer be absorbed by (or read
# as) vote movement. Do NOT raise ε to "fix" provider flapping: unpinned, ε=0 converts absorbed
# skew into false VOTING at one re-anchored TAKEOVER_DELAY per event (under strict provider
# alternation: 0 ALLOW verdicts out of 10) — fix the provider, not the constant. Accepted cost
# The same starvation regime exists INSIDE one pinned URL: a load-balanced pool alternating a
# fresh backend with one wedged pre-burst loops VOTING/rc2 forever at eps=0 (the pin cannot see
# intra-URL backends) — availability-only, pages, and the fix is the same: a stable vantage.
# Cost bounds, honestly: +[60,70]s is PER OBSERVATION (one converged flip); an unconverged flip
# can cost ~2x TAKEOVER_DELAY. The no-deadlock claim is the load-bearing one and holds
# universally: a dead node's lastVote is a fixed number every vantage converges to.
# (measured, AUDIT-5): a DEAD holder with one stray +1 burst observed at decision time takes
# ≈ +70s longer (one N3 re-anchor + one VOTE_LIVENESS_MIN_INTERVAL) and the takeover still
# completes — a dead node's lastVote is a fixed number every provider converges to, so ε=0 cannot
# deadlock.
VOTE_LIVENESS_EPSILON=0                   # lastVote must advance > this many slots to count as "voting" (0 = ANY advance)
VOTE_LIVENESS_MIN_INTERVAL=10             # min seconds between the two lastVote samples for a valid delta
# ── v0.7 (Block 3, slice 4) — OBSERVATION-SPAN FLOOR (RATIFIED by the reviewer, 2026-08-17) ────
# A FROZEN-based take must rest on at least this many seconds of OBSERVED span since the EPISODE's
# first successful external observation (or since the end of the last blind cycle) — measured from
# _liveness_obs_since, NOT the re-basable pair pin (see _liveness_span_short for the correctness
# argument and the non-convergent first cut's history). Closes the residual A9a/S-3 tail: a
# late-observed episode (first sample only pinned after the delay already elapsed) could otherwise
# reach the frozen verdict on a pair just VOTE_LIVENESS_MIN_INTERVAL (~10s) apart — violating the
# documented claim "only a holder landing ZERO votes for the ENTIRE delay reads frozen" (measured:
# take at t0+10s). 40 makes the NORMAL live-tested path a strict no-op (first sample ≈ window
# trigger t+15, take at t+66 → span ≈ 51s > 40) — only late-observation episodes wait. Floor not
# met → "cannot determine yet" (never a verdict). 0 = disabled (the config-drift table announces
# it). Revert = delete this knob + _liveness_span_short + its call-site hunks.
VOTE_LIVENESS_MIN_SPAN=40                 # min OBSERVED seconds this episode behind a FROZEN-based take (0 = off)
# Honest cost enumeration (verifier, slice 4): the "strict no-op" holds when the episode's first
# observation lands within ~20s of first-delinquency (live-tested ~15s; a slow window fill pays the
# difference, capped +30s). Pair re-bases (tip-stall, backwards, provider flip) do NOT restart the
# span — only blindness does (and blindness already re-anchors the whole countdown, so the floor is
# a strict no-op after it). All of it fails toward NOT taking.

# v0.6.3 (Block 1): vote-liveness is REQUIRED. With VOTE_LIVENESS_VERIFY=false the daemon refuses
# to start (and never takes over) UNLESS this dangerous override is explicitly set — there is then
# NO split-brain fence at all. Leave false. (Closes the old "both fences off → unfenced takeover".)
ALLOW_UNFENCED_TAKEOVER=false

# --- Cross-node fail-over timing safety (v0.6.6 N1) ---
# The PRIMARY must RELINQUISH the staked identity (its self-fence) BEFORE any spare can take it, or
# both hold staked across a partition heal → double-sign. This script cannot read the PRIMARY's
# config, so it SEMI-ENFORCES the rule: at startup it warns loudly (+ alert_warn) when
# TAKEOVER_DELAY < EXPECTED_PRIMARY_SELF_FENCE_SECS + SELF_FENCE_MARGIN_SECS. Keep these two in sync
# with the PRIMARY's self-fence: EXPECTED = the PRIMARY's WORST-case self-fence timer (the larger of
# its SELF_FENCE_ISOLATION_SECS / SELF_FENCE_NOANSWER_SECS — both default 30 in v0.6.6).
EXPECTED_PRIMARY_SELF_FENCE_SECS=30       # PRIMARY self-fence worst case (its larger self-fence timer)
SELF_FENCE_MARGIN_SECS=30                 # cross-node safety margin (loop granularity + set-identity + clock skew + headroom)
EXPECTED_PRIMARY_VOTE_LAG_SLOTS=32        # v0.6.8 (B2): MUST match the PRIMARY's SELF_FENCE_VOTE_LAG_SLOTS; startup asserts VOTE_LIVENESS_EPSILON <= this/4 (EPSILON << band; 0 = skip)
# v0.6.9 (M9): a cross-node timing violation (TAKEOVER_DELAY < EXPECTED + MARGIN) is now FATAL at
# startup — EXPECTED_PRIMARY_SELF_FENCE_SECS is an operator-typed claim with no runtime verification,
# so this one guard must bite. Set true ONLY for lab/testing (mirrors the ALLOW_UNFENCED double-opt-in).
# FAILURE DIRECTION: refuse-to-start — a spare that would take before the holder relinquishes is more
# dangerous than an unmonitored spare.
ALLOW_UNSAFE_TIMING=false

# --- v0.6.8 (Option A): gossip identity-flip fast-path (ADDITIVE; OFF by default; fail-closed) ---
# During the takeover countdown, if we POSITIVELY observe the holder's node now advertising its KNOWN
# unstaked identity in gossip (it self-fenced), skip the remaining timer and fall through to the SAME
# authoritative gates (external-confirm + vote-liveness==frozen). The flip skips ONLY the timer; it never
# bypasses a gate, and a non-flip cycle is the exact v0.6.7 path. Keys on the unstaked pubkey APPEARING
# (its ~15s CRDS TTL ⇒ a present entry is provably recent), NEVER on the staked entry vanishing (~48h linger).
WITNESS_FASTPATH=false                     # master switch (false = pure v0.6.7 timer behavior)
PRIMARY_UNSTAKED_PUBKEY=""                 # space-separated holder unstaked pubkey(s) to watch; empty ⇒ A disabled (fail-closed)
FASTPATH_CONFIRM_SAMPLES=2                 # consecutive corroborated cycles before firing (A2 stability)
FASTPATH_STAGGER_SECS=0                    # A3: extra per-node stagger floor (rarely needed — the node computes the required floor from STANDBY_TAKEOVER_DELAY below; this is only an additional minimum)
FASTPATH_PEER_RECOVERY_MANUAL=false        # A4: affirm ALL staked-capable peers run RECOVERY_MODE=manual (no auto re-stake). Fail-closed: A never fires unless true
# v0.6.8 (S1): the FIRST spare's (STANDBY's) TAKEOVER_DELAY. MUST be set the SAME on every spare = the
# STANDBY's TAKEOVER_DELAY. The node enforces an effective stagger = max(FASTPATH_STAGGER_SECS,
# TAKEOVER_DELAY - STANDBY_TAKEOVER_DELAY), so a BACKUP cannot fast-take ahead of the STANDBY even if
# FASTPATH_STAGGER_SECS is left 0. Empty / non-numeric / > TAKEOVER_DELAY ⇒ fast-path DISABLED (fail-closed).
STANDBY_TAKEOVER_DELAY=""
# v0.6.8 (F-B, Audit-2 r2): explicit FIRST-spare role. A ZERO stagger floor (STANDBY_TAKEOVER_DELAY >=
# TAKEOVER_DELAY) means "fast-take with no delay relative to the STANDBY" — correct ONLY for the one first
# spare (the STANDBY). There is no runtime role field, so a misconfigured BACKUP (e.g. an IaC template
# setting STANDBY_TAKEOVER_DELAY=TAKEOVER_DELAY uniformly) would inherit the same floor 0 and race the
# STANDBY into a two-spare take. Set true ONLY on the STANDBY; a BACKUP must keep it false AND set
# STANDBY_TAKEOVER_DELAY to the STANDBY's (smaller) delay. A zero floor without this true ⇒ DISABLED (fail-closed).
WITNESS_FASTPATH_FIRST_SPARE=false

# v0.7 (Block 5.2, №8 — DEFAULT-OFF, LIVE-TEST-GATED): pre-warm `authorized-voter add <staked>`
# during the takeover delay window, so the eventual take collapses to a single admin call and
# the "identity applied, voter-add wedged" limbo disappears. Vote-inert by source while the
# identity is unstaked (gate B returns HotSpare — the same posture as the official Anza guide),
# BUT that claim is about agave internals on the double-sign path — so per addendum §3/№8 this
# ships false and STAYS false until a live testnet window shows a spare with the staked
# authorized voter added and an unstaked identity remaining on-chain-silent. Do not enable
# before that observation window. Hygiene: authorized-voter remove-all on episode reset
# (unless this node took staked — see _prewarm_reset). false = zero admin calls (assertable).
PREWARM_VOTER_ADD=false

# Tier-1 tolerance (slots) for agave's getHealth "behind by N" answer — since v0.7 Block 6.3.1 fix round 1 (R7 —
# the panel's L3) it enters NO decision. agave's getHealth reports a node "behind" only when it is MORE than the
# node's own --health-check-slot-distance behind (agave 4.2.1 rpc/src/rpc_health.rs check(): Behind iff my slot <
# cluster slot − distance; the default distance is DELINQUENT_VALIDATOR_SLOT_DISTANCE = 128 —
# validator/src/commands/run/args/json_rpc_config.rs) and says nothing about any lag inside it, and Tier-1 refuses
# EVERY "behind" report: the spare is ready iff getHealth answers ok — within its node's OWN distance, whatever
# this value says (fix round 2, S5 — the delta panel's DL-2/CK-5: the texts' "effective = min(configured, the
# distance)" was the post-clamp VARIABLE, which no decision reads; below the distance the real threshold is the
# distance, not the smaller value). What the knob still does: a value ABOVE the distance (read from the
# validator's command line, else agave's 128) is clamped to it with a loud startup WARN — it could never take
# effect; a value below it gets one info line saying it has no effect, and one AT it is silent (the shipped 128 at
# agave's default distance — fix round 3, the delta panel 2's CKB-6). It can neither widen Tier-1 (6.3.1
# as first shipped capped it at 128, which still admitted "behind by N <= 128" from a node run at a SMALLER
# non-default distance: a spare 110 slots behind a distance-64 node took over 40 s into the holder's voting) nor
# tighten it — to narrow the lagging-spare exposure (docs/SAFETY.md, the own view's residual 2), lower the
# validator's own --health-check-slot-distance. Clamped at startup (_clamp_local_health_max_behind); refused at
# the comparison (tier1_check_local_health).
LOCAL_HEALTH_MAX_BEHIND=128

# --- Sliding window ---
DELINQUENCY_WINDOW_SIZE=10                # last N checks to consider
DELINQUENCY_WINDOW_THRESHOLD=7            # how many must be delinquent to trigger

# --- Heartbeat ---
HEARTBEAT_INTERVAL=600                    # periodic status log (seconds, 600 = 10 min)

# --- External heartbeat watchdog (v0.6.4, "dead-man's switch") ---
# Fire-and-forget liveness ping to an external alert-on-absence monitor (healthchecks.io /
# Uptime-Kuma push / cronitor / ntfy). Signals ONLY that THIS monitor process is alive and
# looping — independent of validator health. Empty = disabled. Give PRIMARY / STANDBY / BACKUP
# each a DISTINCT URL so the operator knows which node's monitor died.
HEARTBEAT_URL=""
HEARTBEAT_PING_INTERVAL=""                # ping cadence (s); empty → defaults to HEARTBEAT_INTERVAL

# --- Alpenglow feature-gate tripwire (v0.7 AG-1.1; report only) ---
# The on-chain feature gate that flips agave to Alpenglow/votor voting. Pubkey from agave v4.4.0 and jito v4.4.0-jito
# feature-set/src/lib.rs:1286 (`pub mod alpenglow`); the facts job compares it with both tags. (The 4.2.1 id
# the first cut pinned names no account on any cluster.)
ALPENGLOW_FEATURE_ID="A1pengvuM6JEcyNuTnMqepBKhwHE3N6PmUrdATGawhJS"
ALPENGLOW_GATE_CHECK_HOURS=6              # probe cadence (hours); 0 = off (drift-announced)
RPC_WATCH_SECS=600                        # how often this spare checks that TIER2_RPC and TIER3_RPC still answer (s); 0 = off. Monitor only.
# The lowest validator version the AG page calls ready (semantic version; getVersion solana-core on LOCAL_RPC; pre-release orders
# before release). Default = the line this release is written and tested for; a lower value is drift-announced.
MIN_VALIDATOR_VERSION="4.4.0"

# --- Telegram ---
TG_ENABLED=true
TG_BOT_TOKEN=""
TG_CHAT_ID=""

# --- Webhook ---
WEBHOOK_URL=""
WEBHOOK_BODY=""

# --- Logging ---
LOG_FILE="/var/log/solana-failover-standby.log"
LOG_MAX_SIZE=52428800

# --- State persistence (v0.6.1 F7; extended v0.6.9 H3/M10) ---
# Anti-flap / anti-alert-storm timer + (v0.6.9) the promoted-holder self-fence baseline and the
# re-take lockout survive a failover-service restart (the unit is Restart=always). v0.6.9 (M10):
# role-specific default so colocated daemons (lab) cannot clobber each other's state — H3 makes this
# file load-bearing. A legacy ".../state" file is migrated once at startup (see load_state).
STATE_DIR="/var/lib/solana-failover"
STATE_FILE="/var/lib/solana-failover/state-standby"
_DEFAULT_STATE_FILE="$STATE_FILE"   # v0.6.9 (B5): the shipped default, captured BEFORE the env is sourced,
                                    # so the M10 legacy migration fires ONLY on an unmodified default path
                                    # (an operator override — even one that keeps the -standby suffix — is
                                    # never touched, matching the documented invariant).
# v0.6.9 (H3): restore the persisted self-fence baseline ONLY when the save is fresher than this many
# seconds — a stale baseline must not fire an instant false demote. FAILURE DIRECTION: discard on
# ambiguity → fresh timers (the pre-H3 behavior).
STATE_MAX_AGE_SECS=900
# v0.6.9 (H3): if the persisted state says we were STAKED (promoted holder) and the startup "waiting
# for local validator" loop exceeds this, page 🚨 once (the daemon cannot demote an unreachable
# validator; in Alpenglow mode no spare takes over by itself - the identity stays here until an operator moves it — intervene).
STARTUP_STAKED_UNREACHABLE_ALERT_SECS=60

# ========================= LOAD EXTERNAL CONFIG ===============================
CONFIG_FILE="$(dirname "$(readlink -f "$0")")/failover-standby.env"
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

# v0.6.4: heartbeat ping cadence defaults to the (possibly env-overridden) status-log interval.
# Coerce empty OR a non-numeric env typo (e.g. "off", "10s") back to the default, so a bad value
# can't be read as 0 in the throttle arithmetic and fire the ping every loop.
: "${HEARTBEAT_PING_INTERVAL:=$HEARTBEAT_INTERVAL}"
[[ "$HEARTBEAT_PING_INTERVAL" =~ ^[0-9]+$ ]] || HEARTBEAT_PING_INTERVAL=$HEARTBEAT_INTERVAL

# ========================= RUNTIME STATE ======================================
STAKED_PUBKEY=""
UNSTAKED_PUBKEY=""
CURRENT_IDENTITY=""
LAST_TAKEOVER_TIME=0
FIRST_DELINQUENT_TIME=0
# v0.6.7 (N3): last wall-clock time the staked holder was OBSERVED actively voting (vote-liveness
# returned "active"). The takeover delay is anchored to the LATER of this and FIRST_DELINQUENT_TIME,
# so the full delay re-elapses from the holder's last seen vote — a long "delinquent-but-still-voting"
# episode can no longer pre-consume the delay and let STANDBY take ~immediately once it goes silent.
LAST_LIVENESS_ACTIVE_TIME=0
_last_confirm_attempt=0                   # v0.6.1 (F2): last external-confirm timestamp (throttle)
# shellcheck disable=SC2034  # reserved: set for diagnostics; not currently read
SCRIPT_START_TIME=$(date +%s)

# Sliding window for delinquency detection
# "7 out of 10" — survives brief recoveries during DDoS flickering
_delinq_window=""

# Adaptive interval: turbo mode when delinquency detected
_turbo_mode=false
_current_interval=$CHECK_INTERVAL          # effective sleep interval (turbo changes this)

# Pre-fetched gossip result (opt #6)
_gossip_prefetched=false
_gossip_result=""

# Vote-liveness sampling (v0.6.2 C1): first lastVote sample + its wall-clock timestamp.
# v0.6.3 (Block 1): also remember a cluster-wide freshness reference (the MAX lastVote from the same
# getVoteAccounts payload) at the first sample, so the second sample can verify the RPC's view
# actually advanced (RPC-freshness guard: a stalled/cached/lagging payload serving a frozen lastVote
# across both samples would otherwise read as a false "frozen" → ALLOW).
# v0.7 (Block 3, slice 2 / AUDIT-5 A2): also remember WHICH provider tier ("T2"/"T3") served each
# sample. A liveness pair is only comparable same-vantage: a fresh-T2 first sample paired with a
# lagging-T3 second sample collapses a live holder's advance to ≤ EPSILON (false FROZEN → take under
# a live holder). _liveness_first_provider pins the pair's vantage; _liveness_sample_provider is the
# sampler's per-call answer (re-derived by $() callers from the sample's third field).
_liveness_first_vote=""
_liveness_first_tip=""
_liveness_first_ts=0
_liveness_first_provider=""
_liveness_sample_provider=""
# v0.7 (Block 3, slice 4 / AUDIT-5 S-3): mono time of the last take-path cycle on which NO external
# provider yielded a usable observation of the holder (liveness sampler empty on both tiers, or
# external confirm returned "cannot confirm"). Third input to the N3 takeover anchor — see
# INVARIANT(blindness-is-life) in attempt_takeover. 0 = no blind cycle observed this episode;
# reset with the episode (window_reset / the main-loop delinquency-cleared reset).
_last_blind_end=0
# v0.7 (Block 3, slice-4 rework): mono time of the EPISODE's first successful external observation
# (0 = none yet). Pinned by _note_observation on every successful sampler observation; reset ONLY
# by episode resets (every _last_blind_end=0 site), by blind cycles (_note_blind_cycle), and by
# the VOTING re-base (slice 5: staked_is_actively_voting's ADVANCED path and the fresh-proof
# re-check re-pin it to the verdict instant — observed LIFE restarts the observed-silence span) —
# NEVER by the non-verdict pair re-bases (tip-stall / backwards / provider flip). The
# observation-span floor measures from this, not the pair pin.
_liveness_obs_since=0
# v0.7 (Block 3, slice-4 rework): per-episode hold diagnostics for the starvation page — reset at
# every _last_blind_end=0 site (episode boundaries), incremented in the byte-identical helpers.
_ep_blind_cycles=0
_ep_provider_flips=0
_ep_floor_holds=0
# v0.7 (Block 3, slice 5): mono time of the last re-check abort page (0 = none yet). GLOBAL
# storm guard for _recheck_abort_alert — not episode state, never reset with the episode.
_recheck_abort_alert_ts=0
# v0.7 (pre-Block-4, №9): Alpenglow feature-gate tripwire state. _alpenglow_gate_state = last
# KNOWN on-chain gate state (absent|pending|active; empty = never determined) — persisted by
# save_state, restored by load_state. _last_alpenglow_check = mono time of the last probe
# (0 = never → the FIRST check runs immediately, whatever the host uptime).
_alpenglow_gate_state=""
_last_alpenglow_check=0
# v0.7 (pre-Block-4, №9 fix A/B): probe-failure streak + blind-page throttle stamp. A failed
# probe retries on a short floor and pages once the streak says the blindness is not a blip.
_alpenglow_fail_streak=0
_last_alpenglow_blind_alert=0

_running=true
_last_status_log=0
_takeover_alert_sent=""
# v0.7 (Block 3, slice-4 rework): takeover-starvation paging state (see _maybe_starvation_page).
# Deliberately SEPARATE from _takeover_alert_sent — that latch covers the one-shot fence alert;
# starvation must keep paging (throttled by ALERT_THROTTLE).
_last_starvation_alert=0                  # mono time of the last starvation page (0 = none)
_starvation_paged=""                      # non-empty = this episode paged starvation (close notice on episode end)
# v0.6.9 (H1): promoted-holder self-fence trackers (byte-for-byte semantics of the PRIMARY's; see the
# STANDBY SELF-FENCE section). All re-armed by _selffence_reset (demote / manual change / startup).
_last_confirmed_slot=""
_last_confirmed_advance_ts=0
_selffence_noanswer_since=0
_selffence_votelag_since=0
_selffence_votelag_baseline=""
_selffence_votelag_healthy=0
# v0.6.9 (H3): restart-continuity restore hooks (see load_state / check_self_fence_isolation): the
# persisted stall/silence/lag clocks are inherited ONLY on positive first-read evidence that the
# condition is continuous; ambiguity drops them (fresh timers — never an invented stall).
_selffence_restore_pending=0
_selffence_restored_advance_ts=0
_selffence_noanswer_restore_pending=0
_selffence_restored_noanswer_since=0
_selffence_votelag_restore_pending=0
_selffence_restored_votelag_since=0
# v0.7 (Block 6.3 fix round 4, W2 — H4-RP2-HEALTHY-PAUSE): the unknown-slot restore's REFERENCE read and its
# live-evidence floor. BYTE-IDENTICAL block in both daemons — SELFFENCE_RESTORE_CONFIRM_SECS is a constant
# at this ONE derivation site (assigned after the env source: not an operator knob).
# When the persisted baseline SLOT was non-canonical (load_state restores it as 0: a baseline existed, its
# value is unknown), the first canonical answer after the restore is only the REFERENCE (stamped in
# _selffence_restore_ref_ts); the stall backdate — or, over a YOUNG stall stamp, the anchor at the restore
# instant — stays pending until a later answer shows the slot NOT past that reference with the reference at
# least SELFFENCE_RESTORE_CONFIRM_SECS old (applied), or an answer past it (dropped); a non-canonical answer
# applies it at once (the rp=1 rule). The constant must be:
#   (1) ABOVE the longest hold a HEALTHY confirmed slot shows — round 3 decided at the very next read (3-5 s
#       later, 1 s in turbo) and fenced a HEALTHY holder whose confirmed slot paused for one cycle. ASSUMED
#       hold budget (not measured in this repo): 5 consecutive fully-skipped leader windows (4 slots each)
#       + 2 slots of optimistic-confirmation jitter = 22 slots = 8.8 s at 2.5 slots/s, 5.9 s at the measured
#       mainnet 3.7 slots/s (docs/SAFETY.md, Slot time). The decision compares two CHECK-START stamps, and
#       the reference's own answer may land up to its curl -m 5 after its stamp, plus 1 s of mono_now
#       truncation, so a floor F guarantees only F - 6 s between the two OBSERVATIONS: F >= 8.8 + 6 → 15 s;
#   (2) BELOW SELF_FENCE_ISOLATION_SECS (30 by default — the BACKUP timing contract): a still-frozen holder
#       with an unknown slot over a stall stamp a window old fences at the first read at or after reference
#       + 15 s — up to one LOOP CYCLE past it (the free-read harness: 45 / 15 s at grace 30 / 0 at
#       CHECK_INTERVAL 1, 3 and 5; 51 / 21 s at 7) — earlier than the plain frozen clock's reference + 30 s (e917c04's timing); over a
#       YOUNG stall stamp at max(reference + 15 s, restore + SELF_FENCE_ISOLATION_SECS), about restore + 30 s
#       at a short grace (6.3 fix round 5 — P5T-FLOOR-EVERY-CADENCE, H5-W2-YOUNG-BOUND-COMMENT). The plain
#       frozen clock keeps running from the reference meanwhile, so an ISOLATION set below 15 still fires
#       first — this floor never delays a fence past it.
# 15 s = 37 slots at 2.5 slots/s, 55 at 3.7; after the 6 s read-timing term it tolerates a healthy hold of
# 9 s = 22 / 33 slots. RESIDUAL, named: a HEALTHY holder whose confirmed slot holds longer than that right
# after such a restart is fenced (availability; a corrupted slot + a restart needed); a still-frozen one
# fences 10-14 s later than round 3's read-2 decision (which fenced the paused healthy holder too; measured
# at CHECK_INTERVAL 1/3/4/5/7/10); and a monitor restart inside the ~15 s window defers the fence to the
# next instance (the pending is not persisted — H5-W2-RESTART-WINDOW), which fences at its first read if
# the reference stamp is SELF_FENCE_ISOLATION_SECS old by its restore, else at its first read at or after
# restore + SELF_FENCE_ISOLATION_SECS: +25..+59 s later than round 3 for stops of 0-20 s, equal to e917c04.
_selffence_restore_ref_ts=0
SELFFENCE_RESTORE_CONFIRM_SECS=15
_persisted_role=""                        # role recorded in the last persisted save ("staked"/"unstaked"/"")
# v0.6.9 (H1.3): wall-clock of the last SELF-FENCE demote (0 = none). Gates attempt_takeover for
# SELF_FENCE_RETAKE_COOLDOWN seconds; persisted (a Restart=always monitor restart must not clear the
# lockout — the fenced vote account still looks delinquent, and re-taking it is the exact hazard).
SELF_FENCE_DEMOTE_TIME=0
_last_lockout_log=0                       # throttle for the lockout log line (turbo would spam it): the mono_now stamp of its last WARN, 0 = none yet; the cycles in between log it at INFO (v0.7 B7.5)
_last_cooldown_log=0                      # v0.7 (B7.5): the same for the takeover-cooldown line - its own stamp, in memory
_last_known_identity=""                   # v0.6.9 (H1): last successfully-read identity (drives the staked-unreachable URGENT page)
# v0.6.9 (M5): collision-detector state — consecutive non-self-endpoint strikes + throttle stamps.
_collision_strikes=0
_last_collision_check=0
_last_collision_alert=0
# v0.6.8 (Option A): gossip identity-flip fast-path state (per-episode; reset in window_reset).
_fastpath_absent_seen=0                   # A2: observed the holder's unstaked pubkey ABSENT at least once this episode
_fastpath_confirm=0                       # A2: consecutive cycles the flip was corroborated on >=2 vantage points
# v0.6.8 (S1): config-derived at startup (NOT per-episode — do NOT reset in window_reset).
_fastpath_stagger_floor=0                 # effective stagger = max(FASTPATH_STAGGER_SECS, TAKEOVER_DELAY - STANDBY_TAKEOVER_DELAY)
_fastpath_disabled=""                     # non-empty reason ⇒ fast-path is fail-closed OFF (bad stagger config)
_last_heartbeat=0
_last_hb_ping=0                           # v0.6.4: last external watchdog ping (own timer)
_pending_alert=""                         # v0.6.1 (N3): retry a critical alert if Telegram blips
_unknown_identity_since=0                 # unknown-identity episode start (0 = classified)
_last_unknown_alert=0                     # re-page throttle inside an unknown-identity episode

STAT_CHECKS=0
STAT_DELINQUENT_SEEN=0
STAT_TAKEOVERS=0
STAT_TIER1_HEALTH=0
STAT_LOCAL_DELINQ=0
STAT_TIER2_CHECKS=0
STAT_TIER3_CHECKS=0

# Alert throttling (seconds between repeated alerts)
ALERT_THROTTLE=600                        # 10 minutes
_last_unreachable_alert=0
_last_behind_alert=0
_last_t2_alert=0                          # Alchemy health alert

# ========================= SIGNAL HANDLING ====================================

cleanup() {
    _running=false
    log_info "Shutdown signal received."
    send_telegram "🛑 STANDBY failover stopped (signal)" 2>/dev/null || true
    exit 0
}

trap cleanup SIGTERM SIGINT SIGHUP

# ========================= FUNCTIONS ==========================================

log() {
    local level="$1"; shift
    local msg; msg="[$(date -u +"%F %T")] [$level] $*"   # split decl/assign (SC2155)
    echo "$msg" >> "$LOG_FILE" 2>/dev/null
    [[ -t 1 ]] && echo "$msg" || true
}
log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

rotate_log() {
    [[ -f "$LOG_FILE" ]] || return
    local size; size=$(stat -c%s "$LOG_FILE" 2>/dev/null) || return
    [[ $size -gt $LOG_MAX_SIZE ]] && mv "$LOG_FILE" "${LOG_FILE}.old" && log_info "Log rotated"
}

# v0.6.5 (F5): escape helpers for notification payloads. A raw & / < / > / " / newline in a dynamic
# field (NODE_NAME, switch reason, identity, status) could otherwise break Telegram HTML parsing,
# split an HTTP header, or emit invalid webhook JSON → a CRITICAL alert SILENTLY fails to send.
_html_escape() { local s="$1"; s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"; printf '%s' "$s"; }
# Strip <tag> markup for PLAINTEXT sinks (the log); Telegram (parse_mode=HTML) still gets the tagged
# form. Single left-to-right pass: a "<" opens a tag only when a ">" follows with no other "<" in
# between, so comparison text like "lag (> 32)" or "delta < 5" passes through verbatim. The previous
# strip-and-rejoin loop DIVERGED when a bare ">" preceded a real <tag> (the string GREW each round and
# the monitor hung inside a log call — and a hung monitor never self-fences). This form provably
# terminates: every iteration consumes at least one character of the remainder.
_strip_html() {
    local rest="$1" out="" seg body
    while [[ "$rest" == *"<"*">"* ]]; do
        seg="${rest%%<*}"          # text before the next "<"
        rest="${rest#*<}"          # consume that "<"
        body="${rest%%>*}"         # candidate tag body, up to the next ">"
        if [[ "$body" == *"<"* ]]; then
            out="$out$seg<"        # another "<" arrives before any ">": that "<" was literal text
        else
            rest="${rest#*>}"      # real tag: drop its body and the closing ">"
            out="$out$seg"
        fi
    done
    printf '%s' "$out$rest"
}
_header_sanitize() { printf '%s' "$1" | tr -d '\000-\037\177'; }   # strip CR/LF/control for HTTP headers
_json_escape_inner() {   # value escaped for embedding INSIDE a JSON string (no surrounding quotes)
    local q; q=$(printf '%s' "$1" | jq -Rsa .); q="${q%\"}"; q="${q#\"}"; printf '%s' "$q"
}

send_telegram() {
    [[ "$TG_ENABLED" != "true" ]] && return 0
    [[ -z "$TG_BOT_TOKEN" || -z "$TG_CHAT_ID" ]] && return 0

    # v0.6.5 (F5): HTML-escape the NODE_NAME prefix (callers escape the dynamic fields inside $1).
    local msg="[$(_html_escape "$NODE_NAME")] $1"
    local result
    # v0.6.5 (F5): --data-urlencode the text/chat_id so a raw '&' or newline in a field can't truncate
    # the form body (a bare '&' under -d starts a new form field → the message is silently cut off).
    result=$(curl -s -m 10 -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=$TG_CHAT_ID" --data-urlencode "text=$msg" -d parse_mode="HTML" 2>&1)
    local rc=$?
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    [[ $rc -ne 0 ]] && { log_warn "Telegram failed (curl $rc)"; return 1; }
    echo "$result" | jq -e '.ok' &>/dev/null || { log_warn "Telegram API error"; return 1; }
    return 0
}

# v0.6.4: optional 4th arg = level. "critical" (default) → urgent ntfy priority (switch/takeover
# alerts — unchanged). "WARN" → high priority (warning-level events). The identity suffix is
# omitted when no identity is supplied (warnings pass none); for critical alerts (identity always
# set) the emitted payload is byte-identical to pre-v0.6.4.
send_webhook() {
    [[ -z "$WEBHOOK_URL" ]] && return
    local reason="$1" identity="$2" status="$3" level="${4:-critical}"

    local priority="urgent"
    [[ "$level" == "WARN" ]] && priority="high"

    if [[ "$WEBHOOK_URL" == *"ntfy"* ]]; then
        local detail="$reason"
        [[ -n "$identity" ]] && detail="$reason | Identity: ${identity:0:16}..."
        # v0.6.5 (F5): the ntfy Title is an HTTP HEADER — strip CR/LF/control chars from NODE_NAME and
        # status so a newline in either can't split the header / drop the alert.
        curl -s -m 10 -X POST "$WEBHOOK_URL" \
            -H "Title: [$(_header_sanitize "$NODE_NAME")] $(_header_sanitize "$status")" \
            -H "Priority: $priority" \
            -H "Tags: warning" \
            -d "$detail" >/dev/null 2>&1 || true
    elif [[ -n "$WEBHOOK_BODY" ]]; then
        # v0.6.5 (F5): JSON-escape the substituted values so a quote/newline/backslash in a field
        # can't break the operator's JSON template.
        local body="$WEBHOOK_BODY" er ei es
        er=$(_json_escape_inner "$reason"); ei=$(_json_escape_inner "$identity"); es=$(_json_escape_inner "$status")
        body="${body//\{reason\}/$er}"; body="${body//\{identity\}/$ei}"; body="${body//\{status\}/$es}"
        curl -s -m 10 -X POST "$WEBHOOK_URL" -H "Content-Type: application/json" -d "$body" >/dev/null 2>&1 || true
    else
        # v0.6.5 (F5): build the JSON with jq -n --arg so any &/</>/"/newline in the fields yields
        # valid JSON (string interpolation could emit a malformed body the receiver silently drops).
        local jtext body
        if [[ -n "$identity" ]]; then
            jtext="[$NODE_NAME] $status: $reason | Identity: $identity"
        else
            jtext="[$NODE_NAME] $status: $reason"
        fi
        body=$(jq -nc --arg text "$jtext" '{text: $text}')
        curl -s -m 10 -X POST "$WEBHOOK_URL" -H "Content-Type: application/json" -d "$body" >/dev/null 2>&1 || true
    fi
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
}

alert() {
    local reason="$1" identity="$2" status="$3"
    log_warn "ALERT: $status — $reason (identity: $identity)"
    # v0.6.1 (N3): if Telegram is momentarily down (a blip at the instant of takeover could lose the
    # critical "STANDBY TOOK STAKED" alert), stash it and re-send next cycle.
    # v0.6.5 (F5): HTML-escape the dynamic fields before building the parse_mode=HTML message; use real
    # newlines (send_telegram --data-urlencode encodes them) so the alert can't silently fail to parse.
    local msg
    msg=$(printf '🚨 <b>%s</b>\nReason: %s\nIdentity: <code>%s</code>' \
        "$(_html_escape "$status")" "$(_html_escape "$reason")" "$(_html_escape "$identity")")
    if ! send_telegram "$msg"; then
        _pending_alert="$msg"
    fi
    send_webhook "$reason" "$identity" "$status"
}

alert_info() { local msg="$1"; log_info "$(_strip_html "$msg")"; send_telegram "ℹ️ $msg"; }

# v0.6.4: warning-level events — log_warn + Telegram (⚠️) + ntfy/webhook at high (non-urgent)
# priority. Middle tier between alert() (🚨 critical switch/takeover, urgent on both) and
# alert_info() (ℹ️ Telegram-only). Does NOT queue _pending_alert (reserved for critical alerts).
alert_warn() { local msg="$1"; log_warn "$msg"; send_telegram "⚠️ $msg"; send_webhook "$msg" "" "WARN" "WARN"; }

# v0.6.1 (N3): re-send a stored alert once Telegram is reachable again.
flush_pending_alerts() {
    [[ -n "$_pending_alert" ]] && send_telegram "$_pending_alert" && _pending_alert=""
}

# v0.6.4: external heartbeat watchdog ("dead-man's switch"). See HEARTBEAT_URL in CONFIG.
# Fire-and-forget: time-bounded (-m 10), backgrounded, and never blocks or aborts the loop;
# throttled by HEARTBEAT_PING_INTERVAL; a no-op when HEARTBEAT_URL is empty. Scope is narrow —
# "this monitor is alive and looping", NOT "everything is healthy". Fires in DRY_RUN too.
heartbeat_ping() {
    [[ -z "$HEARTBEAT_URL" ]] && return 0
    local now; now=$(date +%s)
    [[ $(( now - _last_hb_ping )) -ge $HEARTBEAT_PING_INTERVAL ]] || return 0
    _last_hb_ping=$now
    curl -fsS -m 10 "$HEARTBEAT_URL" >/dev/null 2>&1 &
    return 0
}

# ── RPC provider watch: the spare says when its providers stop answering ─────────────────────
# The spare confirms a dead holder through TIER2_RPC, then TIER3_RPC; with both gone it cannot take the identity or page a takeover,
# and in quiet times nothing said so (the start reads both, the Alpenglow tripwire every 6 hours asks TIER2 first: a dead TIER3 was
# never noticed). So every RPC_WATCH_SECS, while this node is unstaked and no delinquency episode is open, each configured provider
# gets one getSlot. Two runs in a row without an answer: down. One answer: up. It pages on a change only, and again every hour while
# every provider is down. Monitor only: it decides nothing. No URL in any page or log line (a key is often part of it).
_rpc_watch_at=""                          # mono second of the last run; "" = none yet: the first comes RPC_WATCH_SECS after the start
_rpc_watch_miss=(); _rpc_watch_since=()   # per tier (2, 3): runs in a row without an answer, and the mono second of the first of them
_rpc_watch_down=()                        # per tier: 1 = down
_rpc_watch_all_paged=0                    # mono second of the last page that every provider is down; 0 = not all down
_rpc_watch_answers() {   # <url>: one getSlot{finalized} (what the confirm reads ask for), at most 3 s; an answer is a whole number in .result
    local out rc
    out=$(curl -s -m 3 "$1" -X POST -H "Content-Type: application/json" -H "Cache-Control: no-cache" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null)
    rc=$?
    _watchdog_pet   # §5 per-op pet: a bounded op completed (curl -m 3)
    [[ $rc -eq 0 && -n "$out" ]] || return 1
    printf '%s' "$out" | jq -e '.result | type == "number" and . >= 0 and . == floor' >/dev/null 2>&1                  # [rpc watch: an answer]
}
_rpc_watch_check() {
    [[ "${RPC_WATCH_SECS:-0}" =~ ^[0-9]+$ && $((10#$RPC_WATCH_SECS)) -gt 0 ]] || return 0                       # [rpc watch: off]
    local now i url configured=0 down=0 newly=""
    now=$(mono_now)
    [[ -n "$_rpc_watch_at" ]] || { _rpc_watch_at=$now; return 0; }                                              # [rpc watch: the first run]
    [[ $(( now - _rpc_watch_at )) -ge $((10#$RPC_WATCH_SECS)) ]] || return 0                                    # [rpc watch: cadence]
    [[ -n "$UNSTAKED_PUBKEY" && "$_last_known_identity" == "$UNSTAKED_PUBKEY" ]] || return 0                    # [rpc watch: unstaked]
    [[ ${FIRST_DELINQUENT_TIME:-0} -eq 0 ]] || return 0                                                         # [rpc watch: no episode]
    _rpc_watch_at=$now
    for i in 2 3; do
        if [[ $i -eq 2 ]]; then url="$TIER2_RPC"; else url="$TIER3_RPC"; fi
        [[ -n "$url" ]] || continue
        configured=$(( configured + 1 ))
        if _rpc_watch_answers "$url"; then
            [[ -z "${_rpc_watch_down[i]:-}" ]] || alert_info "✅ RPC provider TIER${i} answers again"              # [rpc watch: up again]
            _rpc_watch_miss[i]=0; _rpc_watch_down[i]=""
            continue
        fi
        _rpc_watch_miss[i]=$(( ${_rpc_watch_miss[i]:-0} + 1 ))
        [[ ${_rpc_watch_miss[i]} -eq 1 ]] && _rpc_watch_since[i]=$now
        log_warn "[rpc-watch] TIER${i} did not answer getSlot (${_rpc_watch_miss[i]} run(s) in a row)"
        if [[ ${_rpc_watch_miss[i]} -ge 2 && -z "${_rpc_watch_down[i]:-}" ]]; then                              # [rpc watch: down]
            _rpc_watch_down[i]=1; newly="$newly $i"
        fi
        [[ -z "${_rpc_watch_down[i]:-}" ]] || down=$(( down + 1 ))
    done
    if [[ $configured -gt 0 && $down -eq $configured ]]; then                                                    # [rpc watch: all down]
        if [[ $_rpc_watch_all_paged -eq 0 || $(( now - _rpc_watch_all_paged )) -ge 3600 ]]; then                 # [rpc watch: hourly]
            _rpc_watch_all_paged=$now
            alert "this spare cannot confirm a dead holder. It will not take the staked identity, and will not page a takeover, until one of them answers." "$_last_known_identity" "BOTH RPC PROVIDERS DOWN"
        fi
        return 0
    fi
    _rpc_watch_all_paged=0
    for i in $newly; do
        alert_warn "⚠️ RPC PROVIDER DOWN: TIER${i} has not answered for $(( (now - ${_rpc_watch_since[i]}) / 60 )) min. TIER$(( 5 - i )) still does; a takeover would be confirmed later than usual."
    done
    return 0
}

validate_keypair_file() {
    local filepath="$1" label="$2"
    [[ ! -f "$filepath" ]] && { log_error "$label keypair not found: $filepath"; return 1; }
    [[ ! -s "$filepath" ]] && { log_error "$label keypair empty: $filepath"; return 1; }
    head -c 1 "$filepath" | grep -q '\[' || { log_error "$label not valid JSON: $filepath"; return 1; }
    local pubkey
    pubkey=$("$SOLANA_PATH/solana-keygen" pubkey "$filepath" 2>/dev/null)
    [[ -z "$pubkey" ]] && { log_error "$label: cannot derive pubkey"; return 1; }
    echo "$pubkey"
}

get_local_identity() {
    if [[ "$VALIDATOR_TYPE" == "frankendancer" ]]; then
        curl -s -m 5 "$LOCAL_RPC" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getIdentity"}' 2>/dev/null \
            | jq -r '.result.identity // empty' 2>/dev/null
    else
        # v0.5.9: hard timeout — contact-info uses admin RPC socket and can hang
        # indefinitely when validator is under heavy load or compacting ledger.
        timeout 8 "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" contact-info 2>/dev/null \
            | grep Identity | awk '{print $2}'
    fi
}

# ========================= SLIDING WINDOW =====================================

window_push() {
    _delinq_window="${_delinq_window}${1}"
    local len=${#_delinq_window}
    if [[ $len -gt $DELINQUENCY_WINDOW_SIZE ]]; then
        _delinq_window="${_delinq_window:$((len - DELINQUENCY_WINDOW_SIZE))}"
    fi
}

window_count() {
    local ones="${_delinq_window//0/}"
    echo "${#ones}"
}

window_triggered() {
    local count
    count=$(window_count)
    local total=${#_delinq_window}
    [[ $total -ge $DELINQUENCY_WINDOW_SIZE && $count -ge $DELINQUENCY_WINDOW_THRESHOLD ]]
}

window_reset() {
    _starvation_note_close "window reset"   # v0.7 (B3 s4 rework): FIRST — reads FIRST_DELINQUENT_TIME before it is zeroed below
    _prewarm_reset                          # v0.7 (Block 5.2, №8): episode over — the hygiene half (remove-all, only when NOT holding staked)
    _delinq_window=""
    FIRST_DELINQUENT_TIME=0
    LAST_LIVENESS_ACTIVE_TIME=0            # v0.6.7 (N3): reset with FIRST_DELINQUENT_TIME — fresh episode
    _turbo_mode=false
    _current_interval=$CHECK_INTERVAL
    _gossip_prefetched=false
    _gossip_result=""
    _last_confirm_attempt=0               # v0.6.1 (F2): fresh episode starts un-throttled
    _liveness_first_vote=""               # v0.6.2 (C1): drop stale vote-liveness sample
    _liveness_first_tip=""                # v0.6.3 (Block 1): drop stale RPC-freshness reference tip
    _liveness_first_ts=0
    _liveness_first_provider=""           # v0.7 (Block 3, slice 2): drop the provider pin with the sample
    _last_blind_end=0                     # v0.7 (Block 3, slice 4): fresh episode — no observed blind cycle yet
    _liveness_obs_since=0                 # v0.7 (B3 s4 rework): fresh episode — the observed span restarts
    _ep_blind_cycles=0; _ep_provider_flips=0; _ep_floor_holds=0   # v0.7 (B3 s4 rework): episode diagnostics reset with the episode
    _fastpath_absent_seen=0               # v0.6.8 (Option A, A5): fresh fast-path state per episode
    _fastpath_confirm=0                   # v0.6.8 (Option A): so a stale unstaked remnant cannot latch
    _own_view_reset                       # v0.7 (Block 6.3.1, D2/D4): the own-bank anchor input, the own-bank maximum and the own-head samples end with the episode
}

# Is window mostly clear? (fewer than 2 delinquent in window)
window_mostly_clear() {
    local count
    count=$(window_count)
    [[ $count -lt 2 ]]
}

# ========================= STATE PERSISTENCE (v0.6.1 F7) ======================
# Persist LAST_TAKEOVER_TIME so the TAKEOVER_COOLDOWN (anti-alert-storm / anti-flap)
# survives a service restart (Restart=always would otherwise zero it). We restore
# ONLY a genuine persisted value — we never initialize LAST_TAKEOVER_TIME to "now",
# which would enforce the cooldown right after a restart and block a legitimate
# FIRST takeover during an incident.

# v0.7 (Block 7, B7.3): is STATE_FILE cut short? save_state replaces the file atomically (tmp + mv), so a file this build wrote is always whole. One cut INSIDE a
# line is what the older writer ("> $STATE_FILE": truncate, then print) left when it died mid-write - and half a number reads as a smaller, canonical one (4200 cut to 42:
# a lockout that looks long expired). Every line the writer prints ends in a newline, so a file that is empty or does not end with one is cut short. A cut exactly at a
# line boundary is a valid shorter file and loads like any other: the loader reads keys in any order, and a file from before v0.6.9 has no SAVE_TS at all. rc 0 = not cut.
_state_complete() {
    [[ "$(tail -c 1 "$STATE_FILE" 2>/dev/null | wc -l | tr -d ' ')" == "1" ]]
}

# v0.6.9 (H3): fetch one numeric field from STATE_FILE (the key's LAST line wins).
# v0.7 (Block 6.3 fix round 2, R5 — P2-INERT-4): through the ONE canonical-integer validator. rc 0 +
# the value when that line holds a canonical integer; rc 1 (nothing printed) when the key is absent or
# its value empty (save_state writes "" for "none"); rc 2 (nothing printed) when a value is PRESENT but
# non-canonical — a hand edit or corruption: "0777" is read by bash as OCTAL 511 (a lockout/cooldown
# that silently expired while the log said it was restored), "0999" is an arithmetic error that discards
# the rest of the enclosing startup command (on an armed holder: READY never sent), 20 digits wrap.
# The caller picks the fail-toward direction for rc 2, per value (see load_state): a lockout/cooldown
# re-holds IN FULL; a SAVE_TS makes the whole save stale; a stall/silence/lag STAMP restores as ANCIENT
# behind the first-read evidence (fix round 3, S2 — as does a same-boot stamp later than now, fix round 4,
# W4); a SLOT restores as 0 with the stall backdate pending past the reference read (S2, W2); the vote-lag
# baseline LATCH restores SET (W4); the hysteresis streak is not restored (0). No caller ever does
# arithmetic on a raw persisted value.
_state_get() {
    local _sg_v
    _sg_v=$(grep -E "^${1}=" "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2-)
    [[ -n "$_sg_v" ]] || return 1
    _canon_uint "$_sg_v" || return 2
    printf '%s' "$_sg_v"
    return 0
}

load_state() {
    # v0.6.9 (M10): one-time migration of the legacy shared ".../state" file to the role-specific
    # default. Only when STATE_FILE still IS the role default (operator overrides are left alone),
    # the new file is absent, and the legacy file exists. Best-effort: a failed/missed migration is
    # benign (the H3 freshness gate simply restores nothing).
    # v0.6.9 (B5): gate on the EXACT shipped default (captured pre-env-source), not merely the -standby
    # suffix — so an operator override like /custom/state-standby is never migrated.
    local _legacy="${STATE_FILE%-standby}"
    if [[ "$STATE_FILE" == "$_DEFAULT_STATE_FILE" && "$_legacy" != "$STATE_FILE" && ! -e "$STATE_FILE" && -f "$_legacy" ]]; then
        if mv "$_legacy" "$STATE_FILE" 2>/dev/null; then
            log_info "State migrated (v0.6.9 M10, one-time): $_legacy → $STATE_FILE"
        else
            log_warn "State migration $_legacy → $STATE_FILE failed — starting with fresh state (benign)"
        fi
    fi
    [[ -r "$STATE_FILE" ]] || return 0
    # v0.7 (Block 7, B7.3): a file cut short (_state_complete) is read by NOTHING - half a line is no value, and the stamps lost with it are the safety
    # ones: the self-fence re-take lockout and the takeover cooldown that the armed take leans on. The restart then HOLDS both IN FULL from now (the rule for a non-canonical
    # stamp, R5: fail toward HELD) instead of starting them at 0 = expired; ONE warning says so, and the daemon goes on. (The task text says "starts from defaults": a lost
    # lockout is the one default that can be wrong in the dangerous direction - a re-take of the identity this node just fenced.)
    if ! _state_complete; then
        log_warn "State: $STATE_FILE is cut short (it is empty or does not end with a newline: a write died half-way, or a hand edit) - nothing is restored from it; the takeover cooldown and the re-take lockout re-hold IN FULL from now (fail toward HELD)"
        LAST_TAKEOVER_TIME=$(mono_now); SELF_FENCE_DEMOTE_TIME=$LAST_TAKEOVER_TIME
        return 0
    fi
    # v0.7 (Block 3): cross-reboot semantics for the persisted MONOTONIC safety stamps. mono_now
    # values are only comparable within the boot that wrote them, so save_state records BOOT_ID and
    # this compares it to the current boot:
    #   - SAME boot (daemon restart): the restored stamps are valid — use them verbatim (as before).
    #   - DIFFERENT boot / no BOOT_ID line (pre-v0.7 state file): a LOCKOUT/COOLDOWN must fail
    #     toward HELD, never toward expired → re-stamp to mono_now so the FULL window re-elapses
    #     from this restore; the H3 stall-clock backdates are NOT armed (fresh timers — a fresh
    #     timer can only DELAY a demote, never fabricate one).
    #   - Harness fallback (BOTH boot-ids empty AND no /proc/uptime → mono_now IS `date +%s`):
    #     stamps stay comparable across restarts exactly as pre-v0.7 → treat as same-boot.
    local _mono_now _same_boot=0 _cur_boot _saved_boot
    _mono_now=$(mono_now)
    _cur_boot=$(boot_id)
    if [[ -z "$_cur_boot" && -r /proc/uptime ]]; then
        log_warn "boot_id unreadable on a monotonic host — cross-restart timer continuity is disabled: lockouts/cooldowns re-hold in full on every monitor restart (safe direction, but persistent)"
    fi
    if grep -q '^BOOT_ID=' "$STATE_FILE" 2>/dev/null; then
        _saved_boot=$(grep '^BOOT_ID=' "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2-)
        if [[ -n "$_cur_boot" && "$_saved_boot" == "$_cur_boot" ]]; then
            _same_boot=1
        elif [[ -z "$_saved_boot" && -z "$_cur_boot" && ! -r /proc/uptime ]]; then
            _same_boot=1   # harness fallback: mono_now == wall clock → values comparable
        fi
    fi
    local v _sg
    # v0.7 (Block 3, dual-write): prefer the *_MONO twin; the legacy key now carries a WALL value
    # for rollback compatibility and is never used in mono arithmetic — on an old-format file
    # (no twin) it serves only as a >0 signal and the stamp re-holds from now.
    # v0.7 (Block 6.3 fix round 2, R5): a value PRESENT but non-canonical (_state_get rc 2) re-holds the
    # cooldown IN FULL from now — fail toward HELD, the cross-boot rule's direction — and says so.
    v=$(_state_get LAST_TAKEOVER_MONO); _sg=$?
    if [[ $_sg -eq 1 ]]; then
        v=$(_state_get LAST_TAKEOVER_TIME); _sg=$?
        [[ $_sg -eq 0 && $v -gt 0 ]] && v=$_mono_now
    fi
    if [[ $_sg -eq 2 ]]; then
        v=$_mono_now
        log_warn "State: a persisted LAST_TAKEOVER stamp in $STATE_FILE is NON-CANONICAL (a hand edit or corruption) — the takeover cooldown re-holds IN FULL from now (fail toward HELD; never arithmetic on the raw value)"
    fi
    if [[ -n "$v" ]]; then
        # v0.7 (Block 3): different boot + a real (>0) stamp → cooldown re-held in full from now (see
        # above). A 0 stamp ("no takeover yet") restores as 0 — never invent a cooldown that would
        # block a legitimate FIRST takeover during an incident (the original F7 rule).
        [[ $_same_boot -eq 0 && $v -gt 0 ]] && v=$_mono_now
        LAST_TAKEOVER_TIME="$v"; log_info "State restored: LAST_TAKEOVER_TIME=$LAST_TAKEOVER_TIME"
    fi
    # v0.6.9 (H1.3): restore the self-fence re-take lockout UNCONDITIONALLY (like LAST_TAKEOVER_TIME —
    # a stale value is benign: the cooldown has long expired; a fresh one MUST survive Restart=always,
    # else the monitor restart re-opens the take-back-what-we-just-fenced hazard). FAILURE DIRECTION:
    # restoring can only ever BLOCK a take, never cause one.
    v=$(_state_get SELF_FENCE_DEMOTE_MONO); _sg=$?
    if [[ $_sg -eq 1 ]]; then
        v=$(_state_get SELF_FENCE_DEMOTE_TIME); _sg=$?
        [[ $_sg -eq 0 && $v -gt 0 ]] && v=$_mono_now
    fi
    if [[ $_sg -eq 2 ]]; then   # v0.7 (Block 6.3 fix round 2, R5): present but non-canonical → the lockout re-holds IN FULL (fail toward HELD)
        v=$_mono_now
        log_warn "State: a persisted SELF_FENCE_DEMOTE stamp in $STATE_FILE is NON-CANONICAL (a hand edit or corruption) — the re-take lockout re-holds IN FULL from now (fail toward HELD; never arithmetic on the raw value)"
    fi
    if [[ -n "$v" && $v -gt 0 ]]; then
        [[ $_same_boot -eq 0 ]] && v=$_mono_now   # v0.7 (Block 3): reboot → the FULL lockout re-elapses (fail toward HELD)
        SELF_FENCE_DEMOTE_TIME="$v"; log_info "State restored: SELF_FENCE_DEMOTE_TIME=$SELF_FENCE_DEMOTE_TIME (re-take lockout survives the restart)"
    fi

    # v0.7 (pre-Block-4, №9): last KNOWN alpenglow gate state — a plain STRING, not a timer, so it
    # restores VERBATIM: no *_MONO twin (nothing does clock arithmetic on it — the boot-id rules
    # above are about mono stamps) and no freshness gate (a stale value at worst logs one already-
    # seen transition as unchanged; a garbled/absent line restores nothing). _state_get is
    # numeric-only, hence the enumerated grep (the ROLE_AT_SAVE idiom). AG-1.1: the 4.2.1-era value `inactive` restores
    # nothing — this run's first determination is then the first one.
    v=$(grep -E '^ALPENGLOW_GATE_STATE=(absent|pending|active)$' "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2)
    [[ -n "$v" ]] && _alpenglow_gate_state="$v"

    # v0.6.9 (H3): promoted-holder self-fence baseline continuity across a monitor restart. Freshness-
    # gated (a save older than STATE_MAX_AGE_SECS is discarded — a stale baseline must not fire an
    # instant false demote). Canonical slot/latch VALUES restore verbatim (a non-canonical or future one:
    # per value, below); TIMESTAMPS restart — EXCEPT that a
    # persisted-STAKED stall/silence/lag arms a pending backdate which check_self_fence_isolation
    # applies only on positive first-read evidence the condition is CONTINUOUS.
    local save_ts role now age
    save_ts=$(_state_get SAVE_TS); _sg=$?
    role=$(grep -E '^ROLE_AT_SAVE=(staked|unstaked)$' "$STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2)
    [[ -n "$role" ]] && _persisted_role="$role"   # read regardless of age: drives the startup staked-unreachable page
    if [[ $_sg -eq 2 ]]; then   # v0.7 (Block 6.3 fix round 2, R5): a non-canonical SAVE_TS counts as STALE — no restore, never arithmetic
        log_warn "State: SAVE_TS in $STATE_FILE is NON-CANONICAL (a hand edit or corruption) — the persisted self-fence baseline counts as STALE and is NOT restored (timers start fresh)"
        return 0
    fi
    [[ -n "$save_ts" ]] || return 0
    now=$(date +%s)
    age=$(( now - save_ts ))
    # v0.6.9 (B4): STATE_MAX_AGE_SECS=0 is a HARD disable (the documented "0 = never restore"); and the
    # freshness bound is EXCLUSIVE (>=) so a save exactly at the boundary — incl. a same-second age==0
    # restart under max==0 — is discarded, not restored. "Fresher than" means strictly younger.
    if [[ $STATE_MAX_AGE_SECS -eq 0 || $age -lt 0 || $age -ge $STATE_MAX_AGE_SECS ]]; then
        log_info "Persisted self-fence baseline NOT restored (age ${age}s, STATE_MAX_AGE_SECS=${STATE_MAX_AGE_SECS}s) — timers start fresh (H3 freshness gate; 0 = restore disabled)"
        return 0
    fi
    if [[ "$STANDBY_SELF_FENCE" == "true" ]]; then
        local ps pa pn pv pb ph _sg_bad="" _sg_k _sg_ps=0 _sg_pb=0 _sg_fut=""
        # v0.7 (Block 6.3 fix round 2, R5): a non-canonical baseline value never reaches arithmetic
        # (_state_get prints nothing for it) and is handled PER VALUE — the rest of this fresh save
        # restores as usual (discarding the whole snapshot for one bad value made the holder fence LATER
        # or NEVER where the pre-fix tree fenced: a non-canonical SF_NOANSWER_MONO over a silent LOCAL
        # 30 s → never, SF_VOTELAG_HEALTHY over a frozen slot 0 → 30 s). A non-canonical hysteresis streak
        # (SF_VOTELAG_HEALTHY) is not restored (0, the fence-ward count). The slot's key in a FRESH save
        # proves a baseline existed, so a non-canonical slot restores as 0 and the no-answer gate stays armed.
        # v0.7 (Block 6.3 fix round 3, S2): a PRESENT non-canonical stall / silence / lag STAMP restores
        # as ANCIENT (1, the oldest mono stamp) — its backdate still applies only on H3's first-read
        # evidence that the condition is continuous (frozen / silent / lagging), so a healthy first read
        # drops it. EXPOSURE (fix round 4, H4-ANCIENT-BLIP): broader than a canonical-but-old stamp's — a
        # holder healthy at save arms nothing with canonical stamps, but with a corrupted one a single
        # first-read blip (one silent / non-canonical / lagging read; at STARTUP_GRACE=0 a 3-5 s pause)
        # fences at once: availability, a corrupted stamp needed — or, where /proc/uptime restarts
        # without a boot_id change (a container with lxcfs-style uptime), just a container restart (W4
        # below) — (de21927/f22d492 had the same for octal-valid stamps). Round 2 started such a timer
        # fresh: a holder still isolated after the restart fenced up to one window later than the pre-fix
        # tree (MEASURED at the shipped STARTUP_GRACE 30: silent 30 → 60 s, lagging 30 → 50–51 s).
        # With a non-canonical SLOT (restored as 0 — every live slot is past it) the first canonical answer
        # is only the REFERENCE and the stall backdate stays PENDING (pending 2, see
        # check_self_fence_isolation) until an answer shows the slot not past it with the reference at least
        # SELFFENCE_RESTORE_CONFIRM_SECS old (applied) or past it (dropped) — fix round 4, W2: round 3 decided
        # at the second answer and fenced a healthy holder whose slot paused one cycle. W2 also covers a
        # YOUNG stall stamp (< one window) over such a slot: the frozen clock is anchored at the restore
        # instant, never earlier, gated by the same floor (it restarted at the first answer: +30 s against
        # the canonical-slot holder at grace 30).
        # v0.7 (Block 6.3 fix round 4, W4 — H4-CORRUPT-NEVER): a same-boot stamp LATER than now cannot be a
        # mono stamp of this boot — ON A HOST WHERE /proc/uptime AND boot_id BELONG TO ONE KERNEL BOOT (the
        # shipped deployment: the monitor under systemd on the validator host) — so it is corrupted,
        # restored as ANCIENT like S2's (a future silence / lag clock read negative and never fenced); and
        # the vote-lag baseline latch restores SET for any PRESENT value but 0 (save_state writes only 0 or
        # 1 — anything else is corrupted; unset left N6 unarmed on a holder lagging across the restart). An
        # ABSENT latch key stays unset (N6's fresh-start rule). RESIDUAL (6.3 fix round 5 —
        # H5-W4-LXCFS-PREMISE; named, not changed): a container that virtualizes /proc/uptime but not
        # boot_id (lxcfs-style) restarts the uptime clock under the same boot_id, so after a container
        # restart the self-fence stall / silence / lag stamps are "future" → ANCIENT (a future lockout /
        # cooldown stamp restores verbatim and holds until the uptime passes it) → once the container's uptime
        # at that read is ≥ SELF_FENCE_ISOLATION_SECS, one first-read blip fences at once — e.g. a
        # validator still catching up, restarted with the container, at STARTUP_GRACE=0 (the final panel:
        # fenced at its first read, where 7ab7eca and the same restart on a normal host never fenced).
        # docs/DEPLOYMENT-MANUAL.md, Prerequisites.
        for _sg_k in SF_LAST_CONFIRMED_SLOT SF_ADVANCE_MONO SF_NOANSWER_MONO SF_VOTELAG_MONO SF_VOTELAG_BASELINE SF_VOTELAG_HEALTHY; do
            _state_get "$_sg_k" >/dev/null; [[ $? -eq 2 ]] && _sg_bad="${_sg_bad:+$_sg_bad }$_sg_k"
        done
        [[ -n "$_sg_bad" ]] && log_warn "State: self-fence baseline value(s) NON-CANONICAL in $STATE_FILE (${_sg_bad}) — never arithmetic on a raw persisted value: a stall/silence/lag stamp restores as ANCIENT (its backdate applies only if the first read after the restore still shows the condition), a slot restores as 0 (a baseline existed, its value is unknown — the stall backdate then waits for live evidence after the first answer), the vote-lag baseline latch restores SET, the hysteresis streak is not restored"
        ps=$(_state_get SF_LAST_CONFIRMED_SLOT); _sg_ps=$?; [[ $_sg_ps -eq 2 ]] && ps=0
        pa=$(_state_get SF_ADVANCE_MONO);  [[ $? -eq 2 ]] && pa=1   # S2: non-canonical → ANCIENT (behind the first-read evidence)
        pn=$(_state_get SF_NOANSWER_MONO); [[ $? -eq 2 ]] && pn=1
        pv=$(_state_get SF_VOTELAG_MONO);  [[ $? -eq 2 ]] && pv=1
        # Old-format fallback (no *_MONO twins): the legacy wall clocks cannot join mono arithmetic;
        # leave the pendings unarmed (timers restart fresh — can delay a demote, never invent one).
        [[ -z "$pa" ]] && pa=""
        [[ -z "$pn" ]] && pn=0
        [[ -z "$pv" ]] && pv=0
        if [[ $_same_boot -eq 1 ]]; then   # W4: a same-boot stamp from the future → ANCIENT (as S2)
            [[ -n "$pa" && $pa -gt $_mono_now ]] && { pa=1; _sg_fut="SF_ADVANCE_MONO"; }
            [[ $pn -gt $_mono_now ]] && { pn=1; _sg_fut="${_sg_fut:+$_sg_fut }SF_NOANSWER_MONO"; }
            [[ $pv -gt $_mono_now ]] && { pv=1; _sg_fut="${_sg_fut:+$_sg_fut }SF_VOTELAG_MONO"; }
            [[ -n "$_sg_fut" ]] && log_warn "State: self-fence stamp(s) LATER than this boot's monotonic clock (${_mono_now}) in $STATE_FILE (${_sg_fut}) — a same-boot mono stamp cannot be in the future where /proc/uptime and boot_id belong to one kernel boot: corrupted (or an uptime clock virtualized per container, e.g. lxcfs — not a supported deployment), restored as ANCIENT (its backdate applies only if the first read after the restore still shows the condition)"
        fi
        pb=$(_state_get SF_VOTELAG_BASELINE); _sg_pb=$?
        ph=$(_state_get SF_VOTELAG_HEALTHY)
        # v0.7 (Block 3): the persisted stall/silence/lag clocks are mono_now stamps — the backdate
        # pendings arm ONLY within the same boot ($_same_boot). Across a reboot the stamps are from a
        # dead clock: timers restart fresh (a fresh timer can only DELAY a demote, never invent one).
        if [[ -n "$ps" ]]; then
            _last_confirmed_slot="$ps"; _last_confirmed_advance_ts=$_mono_now   # slot verbatim, timer restarts
            if [[ $_same_boot -eq 1 && "$role" == "staked" && -n "$pa" ]]; then
                if [[ $(( _mono_now - pa )) -ge $SELF_FENCE_ISOLATION_SECS ]]; then
                    _selffence_restore_pending=1; _selffence_restored_advance_ts="$pa"
                    [[ $_sg_ps -eq 2 ]] && _selffence_restore_pending=2   # S2: the slot is unknown — the reference answer, then live evidence (W2), decide
                elif [[ $_sg_ps -eq 2 ]]; then
                    _selffence_restore_pending=2; _selffence_restored_advance_ts=$_mono_now   # W2: a YOUNG stall stamp over an unknown slot — the restore instant, never earlier, behind the same floor
                fi
            fi
        fi
        if [[ $_same_boot -eq 1 && "$role" == "staked" && -n "$pn" && $pn -gt 0 ]]; then
            _selffence_noanswer_restore_pending=1; _selffence_restored_noanswer_since="$pn"
        fi
        if [[ $_sg_pb -eq 2 ]] || { [[ $_sg_pb -eq 0 ]] && [[ "$pb" != "0" ]]; }; then _selffence_votelag_baseline=1; fi   # W4: any PRESENT value but 0 → SET
        [[ -n "$ph" ]] && _selffence_votelag_healthy=$((10#$ph))
        if [[ $_same_boot -eq 1 && "$role" == "staked" && -n "$pv" && $pv -gt 0 ]]; then
            _selffence_votelag_restore_pending=1; _selffence_restored_votelag_since="$pv"
        fi
        log_info "State restored (age ${age}s <= ${STATE_MAX_AGE_SECS}s): self-fence baseline slot=${ps:-none} role=${role:-unknown} noanswer_since=${pn:-0} votelag_since=${pv:-0} same_boot=${_same_boot}"
    fi
    return 0
}

save_state() {
    mkdir -p "$STATE_DIR" 2>/dev/null || { log_warn "Cannot create $STATE_DIR — state not persisted"; return 0; }
    # v0.6.9 (H3/H1.3): persist the self-fence baseline + the re-take lockout + the role at save + a
    # save timestamp alongside the v0.6.1 cooldown. Written on every state-relevant transition AND once
    # per main-loop cycle (plain overwrite — no fsync storm).
    local _role="unstaked"
    [[ -n "$STAKED_PUBKEY" && "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]] && _role="staked"
    local _SAVE_W _SAVE_M _state_new="${STATE_FILE}.tmp"
    _SAVE_W=$(date +%s); _SAVE_M=$(mono_now)
    # v0.7 (Block 7, B7.3): the whole save is written BESIDE the state file (same directory = same filesystem) and renamed over it, mode 0600 from the first
    # moment the name exists: a crash mid-write leaves the previous COMPLETE save in place. The old "> $STATE_FILE" truncated first - a crash lost the
    # re-take lockout and the cooldown, which the armed take leans on. No fsync: a power loss may still drop the LAST save, never tear one.
    {
        printf 'LAST_TAKEOVER_TIME=%s\n'            "$(_m2w "$LAST_TAKEOVER_TIME")"
        printf 'LAST_TAKEOVER_MONO=%s\n'            "${LAST_TAKEOVER_TIME:-0}"
        printf 'SELF_FENCE_DEMOTE_TIME=%s\n'        "$(_m2w "${SELF_FENCE_DEMOTE_TIME:-0}")"
        printf 'SELF_FENCE_DEMOTE_MONO=%s\n'        "${SELF_FENCE_DEMOTE_TIME:-0}"
        printf 'SF_LAST_CONFIRMED_SLOT=%s\n'        "${_last_confirmed_slot:-}"
        printf 'SF_LAST_CONFIRMED_ADVANCE_TS=%s\n'  "$(_m2w "${_last_confirmed_advance_ts:-0}")"
        printf 'SF_ADVANCE_MONO=%s\n'               "${_last_confirmed_advance_ts:-0}"
        printf 'SF_NOANSWER_SINCE=%s\n'             "$(_m2w "${_selffence_noanswer_since:-0}")"
        printf 'SF_NOANSWER_MONO=%s\n'              "${_selffence_noanswer_since:-0}"
        printf 'SF_VOTELAG_SINCE=%s\n'              "$(_m2w "${_selffence_votelag_since:-0}")"
        printf 'SF_VOTELAG_MONO=%s\n'               "${_selffence_votelag_since:-0}"
        printf 'SF_VOTELAG_BASELINE=%s\n'           "${_selffence_votelag_baseline:-0}"
        printf 'SF_VOTELAG_HEALTHY=%s\n'            "${_selffence_votelag_healthy:-0}"
        printf 'ALPENGLOW_GATE_STATE=%s\n'          "${_alpenglow_gate_state}"   # v0.7 (pre-Block-4, №9): a STRING, not a timer — no *_MONO twin needed (nothing does clock arithmetic on it)
        printf 'ROLE_AT_SAVE=%s\n'                  "$_role"
        printf 'BOOT_ID=%s\n'                       "$(boot_id)"   # v0.7 (Block 3): the persisted stamps above are mono_now values — only comparable within this boot (see load_state)
        printf 'SAVE_TS=%s\n'                       "$(date +%s)"
    } > "$_state_new" 2>/dev/null \
        || { log_warn "Cannot write $_state_new — state not persisted"; rm -f "$_state_new" 2>/dev/null; return 0; }
    chmod 600 "$_state_new" 2>/dev/null || true
    mv -f "$_state_new" "$STATE_FILE" 2>/dev/null \
        || { log_warn "Cannot replace $STATE_FILE — state not persisted"; rm -f "$_state_new" 2>/dev/null; return 0; }
    return 0
}

# ========================= THREE-TIER RPC SYSTEM ==============================

# --- Tier 1: LOCAL health check ---
# STANDBY uses Tier 1 to check its OWN health: can I take over?
# 100% LOCAL — no external RPC calls (saves CU, avoids rate limits)
# getHealth already checks slot distance (--health-check-slot-distance, default 128)
# Returns: 0 = healthy (ready), 1 = unhealthy (not ready)

tier1_check_local_health() {
    STAT_TIER1_HEALTH=$((STAT_TIER1_HEALTH + 1))

    # 1. getHealth — checks if validator is caught up (uses --health-check-slot-distance)
    local health_result _t1h_rc
    health_result=$(curl -s -m 5 "$LOCAL_RPC" -X POST \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getHealth"}' 2>/dev/null)
    _t1h_rc=$?
    _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above); fires on the unreachable early-return too — no-op outside the armed unit

    if [[ $_t1h_rc -ne 0 || -z "$health_result" ]]; then
        log_warn "[TIER1] Local RPC unreachable — Tier-1 not ready (no take decision is made while this holds)"
        return 1
    fi

    local health_status
    health_status=$(echo "$health_result" | jq -r '.result // empty' 2>/dev/null)

    if [[ "$health_status" == "ok" ]]; then
        # 2. Get local slot for logging (pure LOCAL, no external comparison)
        local our_slot
        our_slot=$(curl -s -m 3 "$LOCAL_RPC" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null \
            | jq -r '.result // empty' 2>/dev/null)
        # v0.7 (Block 6.3 fix round, M6 — INT-2/CC-6a): per-op pet after THIS read too. It is a
        # curl -m 3 (below the ≥ 5 s per-op threshold, so it went unpetted), but the cycle's next op
        # can be the watchdog-elapsed evaluation's sampler read (T2 curl -m 10): unpetted, the two
        # stacked into one 20 s inter-pet gap (MEASURED, house bound-counting: getHealth 5 + pet 7,
        # then getSlot 3 + T2 10 + pet 7). Petted, the gap between consecutive pets returns to one op
        # + one pet (MEASURED 17 s — test_elapsed_provider (12f)). No-op outside the armed unit.
        _watchdog_pet
        log_info "[TIER1] Health OK — slot ${our_slot:-unknown}"
        return 0
    fi

    # v0.7 (AG-1.5): Unknown (error -32005, numSlotsBehind null) is NOT READY like every other non-ok answer - said by its name
    # (Alpenglow: votor has seen no finalized slot yet, rpc_health.rs:94-103). The decision is the old one: return 1.
    if [[ "$(_health_class "$health_result")" == "unknown" ]]; then
        log_warn "[TIER1] getHealth answers UNKNOWN (Alpenglow: the node has seen no finalized slot yet) — Tier-1 not ready (no take decision is made while this holds)"
        return 1
    fi

    # getHealth returned error — validator behind or unhealthy
    local err_msg num_behind
    err_msg=$(echo "$health_result" | jq -r '.error.data.message // .error.message // "unknown"' 2>/dev/null)

    # Try structured field first (agave returns numSlotsBehind in data)
    num_behind=$(echo "$health_result" | jq -r '.error.data.numSlotsBehind // empty' 2>/dev/null)
    # Fallback: extract number from error message ("Node is behind by 150 slots")
    if [[ -z "$num_behind" || ! "$num_behind" =~ ^[0-9]+$ ]]; then
        num_behind=$(echo "$err_msg" | grep -oE '[0-9]+' | head -1) || true
    fi

    # v0.7 (Block 6.3.1 fix round 1, R7 — the panel's L3): EVERY "behind" report is NOT READY — enforced HERE as
    # well as at startup, so no path (a skipped startup, a test seam) can widen Tier-1: agave reports "behind by N"
    # only when N EXCEEDS the node's own distance, and nothing inside it, so the only ready answer is getHealth's
    # ok and LOCAL_HEALTH_MAX_BEHIND enters no decision (fix round 2, S5). The node's distance never has to be read for this — where it can be read the log names it
    # (_lhmb_node_distance, from the validator's command line at startup); where it cannot, the report itself
    # bounds it (agave said behind, so the distance is below N) — never an assumed 128, which would admit
    # "behind by N <= 128" from a node run at a smaller distance the command line does not show (6.3.1 as first
    # shipped: up to 128 slots behind; v0.7 before 6.3.1, the panel's L3 baseline: up to its default 100).
    if _canon_uint "$num_behind"; then   # M4: the ONE validator (a non-canonical count is "Unhealthy" below — not ready, never arithmetic)
        log_warn "[TIER1] ${num_behind} slots behind — agave reports 'behind' only beyond this node's own health-check distance (${_lhmb_node_distance:-not on the validator's command line: below ${num_behind} by agave's rule}), and Tier-1 is ready only on getHealth's ok (LOCAL_HEALTH_MAX_BEHIND=${LOCAL_HEALTH_MAX_BEHIND:-unset} enters no decision) — not ready"
    else
        log_warn "[TIER1] Unhealthy: $err_msg — not ready"
    fi

    return 1
}

# --- LOCAL: Delinquency check via LOCAL RPC (FREE, every cycle) ---
# Replaces constant TIER2 polling. Alchemy only called for confirmation.
# Returns: 0 = delinquent, 1 = not delinquent, 2 = unreachable

# v0.7 (Block 6.3.1 fix round 1, R2 — the panel's AV-2): a "not delinquent" answer (return 1) is not always
# EVIDENCE that the holder votes. _lcd_positive names the POSITIVE basis of a return 1, "" when there is none:
#   MAX_DELINQUENT_SLOTS = 0   the holder's vote account in agave's `current` list of this payload (a canonical
#                              lastVote) — agave's 128-slot rule IS the trigger's predicate here;
#   MAX_DELINQUENT_SLOTS > 0   the latency test RAN (a canonical reference AND a canonical lastVote) and the
#                              holder is within the threshold. A failed or non-canonical reference, or an
#                              unusable lastVote, SKIPS the test (return 1: fail toward NOT opening an episode,
#                              as on the 6.3 build) — and that is no evidence: at the wizard's threshold a dead
#                              holder sits in agave's `current` list for up to ~51 s after its last vote (128 slots at
#                              2.5 slots/s, the SLOWEST rate of the slot-params table - an upper bound; ~27 s at the Alpenglow
#                              rate, AG-1.6), so `current` alone is not "voting" there (MEASURED on the 6.3.1
#                              build: ONE failed reference at t40 was stamped as holder voting and moved a dead
#                              holder's take t80 → t100, silently).
# _lcd_noev names why a return 1 carries no evidence (for the main loop's log line). The window's behavior is
# unchanged (a return 1 still pushes 0 — the R2 rule of 6.3 fix round 2); only the D2 stamp reads these.
local_check_delinquency() {
    STAT_LOCAL_DELINQ=$((STAT_LOCAL_DELINQ + 1))
    _lcd_holder_lv=""   # v0.7 (Block 6.3.1, D2 iii): the holder's lastVote as THIS own-bank read showed it ("" = none) — the main loop folds it into the episode's own-bank maximum ([own-view] _own_bank_note)
    _lcd_positive=""; _lcd_noev=""   # fix round 1 (R2): the positive basis of a return 1, or why there is none (above)

    # v0.7 (Block 6.3 fix round 2, R2 — FX-1): the MAX_DELINQUENT_SLOTS reference is read FIRST, before
    # the getVoteAccounts payload (each op still followed by its own per-op pet). Latency = reference −
    # the holder's lastVote; read AFTER the payload (as before), everything between the two answers — the
    # payload's pet (7 s at the house bound-counting), the reference's own curl -m 3 — made a holder
    # voting every slot read "delinquent" (MEASURED: 'Latency 25 > 15' at MAX_DELINQUENT_SLOTS=15, a
    # 3 s reference + a 7 s pet; a live holder then taken on the armed timer path). Read BEFORE it, any
    # gap (a pet, a stall, a slow read) can only make the holder look MORE current: fail toward NOT
    # opening an episode. A lastVote past the reference (latency < 0) is simply current.
    local current_slot=""
    if [[ $MAX_DELINQUENT_SLOTS -gt 0 ]]; then
        current_slot=$(curl -s -m 3 "$LOCAL_RPC" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null \
            | jq -r '.result // empty' 2>/dev/null)
        _watchdog_pet   # v0.7 (Block 6.3 fix round, M6's class — N-is-all): this reference's own per-op pet. Read after the payload (before fix round 2) and unpetted, it stacked with the next op — a petted TIER2 read (attempt_takeover's prefetch sampler, curl -m 10) — into a MEASURED 20 s inter-pet gap; read FIRST now, it precedes the own-bank payload (curl -m 5), and without this pet the two stack to 15 s (MEASURED — test_elapsed_provider (12f)); no-op outside the armed unit
    fi

    local vote_result _lcd_rc
    vote_result=$(curl -s -m 5 "$LOCAL_RPC" -X POST \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getVoteAccounts","params":[{"commitment":"finalized"}]}' 2>/dev/null)
    _lcd_rc=$?
    _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above); fires on the unreachable early-return too — no-op outside the armed unit

    if [[ $_lcd_rc -ne 0 || -z "$vote_result" ]]; then
        return 2
    fi
    echo "$vote_result" | jq -e '.result' &>/dev/null || return 2
    # v0.7 (Block 6.3.1, D2 iii): the holder's lastVote in THIS own-bank payload, whatever the verdict below
    # (listed delinquent, current, or current-by-latency) — exposed for the episode's own-bank maximum. A read
    # only: no verdict below consults it.
    _lcd_holder_lv=$(echo "$vote_result" | jq -r --arg vote "$VOTE_PUBKEY" '(.result.current + .result.delinquent)[]? | select(.votePubkey == $vote) | .lastVote // empty' 2>/dev/null | head -1)

    # Check delinquent by votePubkey
    local is_delinquent
    is_delinquent=$(echo "$vote_result" | jq -r \
        --arg vote "$VOTE_PUBKEY" \
        '.result.delinquent[]? | select(.votePubkey == $vote) | .votePubkey // empty' 2>/dev/null)

    if [[ -n "$is_delinquent" ]]; then
        log_info "[LOCAL] Vote $VOTE_PUBKEY DELINQUENT"
        return 0
    fi

    # Check by nodePubkey
    is_delinquent=$(echo "$vote_result" | jq -r \
        --arg pubkey "$STAKED_PUBKEY" \
        '.result.delinquent[]? | select(.nodePubkey == $pubkey) | .nodePubkey // empty' 2>/dev/null)

    if [[ -n "$is_delinquent" ]]; then
        log_info "[LOCAL] Node $STAKED_PUBKEY DELINQUENT"
        return 0
    fi

    # Optional: fast detection via lastVote latency (the reference was read FIRST — see the top, R2)
    if [[ $MAX_DELINQUENT_SLOTS -gt 0 ]]; then
        local last_vote
        last_vote=$(echo "$vote_result" | jq -r \
            --arg vote "$VOTE_PUBKEY" \
            '(.result.current + .result.delinquent)[] | select(.votePubkey == $vote) | .lastVote // empty' 2>/dev/null)

        if _canon_uint "$current_slot" && _canon_uint "$last_vote"; then   # M4: the ONE validator — non-canonical skips the latency check (not delinquent: fails toward NOT taking), never arithmetic
            # both canonical (<= 2^63-1), so the difference cannot overflow; negative (the holder's lastVote
            # past the earlier reference) is current — the compare below reads it so
            local latency=$(( current_slot - last_vote ))
            if [[ $latency -gt $MAX_DELINQUENT_SLOTS ]]; then
                log_info "[LOCAL] Latency $latency > $MAX_DELINQUENT_SLOTS — treating as delinquent"
                return 0
            fi
            _lcd_positive="latency ${latency} <= MAX_DELINQUENT_SLOTS=${MAX_DELINQUENT_SLOTS} against a canonical reference"
        else
            _lcd_noev="the MAX_DELINQUENT_SLOTS latency test could not run (the finalized reference or the holder's lastVote was missing or non-canonical) — skipped, not passed"
        fi
    elif _canon_uint "$_lcd_holder_lv"; then
        _lcd_positive="in agave's current list (the 128-slot rule)"
    else
        _lcd_noev="the holder's vote account is not in the payload with a canonical lastVote"
    fi

    return 1
}

# --- Confirm delinquency via external RPCs (TIER2/TIER3) ---
# Called ONLY when window triggered.
# v0.6.1 (F2): three-valued contract (was 0/1 only):
#   0 = confirmed delinquent                         → proceed to fence
#   1 = externals responded NOT delinquent (valid)   → real false positive → window_reset
#   2 = could not confirm (any unreachable/invalid)  → HOLD: keep window, retry next cycle
confirm_delinquency_external() {
    log_info "─── EXTERNAL CONFIRMATION ───"

    # Try Tier 2 first
    if [[ -n "$TIER2_RPC" ]]; then
        tier2_check_delinquency
        local t2=$?

        if [[ $t2 -eq 0 ]]; then
            log_info "[CONFIRM] Tier 2 CONFIRMED delinquent"
            return 0
        elif [[ $t2 -eq 1 ]]; then
            log_warn "[CONFIRM] Tier 2 says NOT delinquent — local false positive"
            return 1
        else
            # T2 unreachable — alert + fall through to T3
            now_ts=$(date +%s)
            if [[ $(( now_ts - _last_t2_alert )) -ge $ALERT_THROTTLE ]]; then
                alert_warn "⚠️ TIER2 (Alchemy) unreachable during takeover confirmation! Falling back to TIER3."
                _last_t2_alert=$now_ts
            fi
            log_warn "[CONFIRM] Tier 2 unreachable — trying Tier 3"
            _own_head_sample   # v0.7 (Block 6.3.1 fix round 1, R3): an own-head sample between the TIER2 failure and the TIER3 read — see attempt_takeover's R3 note
        fi
    fi

    # Tier 3 fallback/confirmation
    tier3_confirm_delinquency
    local t3=$?

    if [[ $t3 -eq 0 ]]; then
        log_info "[CONFIRM] Tier 3 CONFIRMED delinquent"
        return 0
    elif [[ $t3 -eq 1 ]]; then
        log_warn "[CONFIRM] Tier 3 says NOT delinquent — local false positive"
        return 1
    fi

    # Both unreachable → ALWAYS "could not confirm" → return 2 (HOLD). v0.6.1 (F2): NOT 1 (false
    # positive) — the caller keeps the window/turbo and retries; a single both-RPC-down cycle must not
    # wipe an already-triggered window. v0.6.5 (F3): the old ALLOW_TAKEOVER_WHEN_EXTERNAL_RPC_DOWN
    # "emergency" return-0 path is removed. It was ineffective: even when it forced external-confirm
    # to succeed, the authoritative vote-liveness fence still needs T2/T3 to sample lastVote, so a
    # both-externals-down takeover blocked anyway. The one real emergency local-only takeover is
    # ALLOW_UNFENCED_TAKEOVER=true + VOTE_LIVENESS_VERIFY=false (disables the split-brain fence).
    log_warn "[CONFIRM] ⚠️ BOTH T2 and T3 unreachable — cannot confirm, holding (the retained path's emergency local-only takeover = ALLOW_UNFENCED_TAKEOVER=true + VOTE_LIVENESS_VERIFY=false; v0.7 withholds every take)"
    return 2
}

# v0.6.8 (Option A): POSITIVE "holder relinquished" signal for the fast-path. Returns 0 ONLY when the
# holder's node is observed advertising its KNOWN unstaked identity in gossip — a positive self-fence
# action, corroborated. Fail-closed at every step (off / unset / not-affirmed-manual / single-RPC /
# unconfirmed → return 1, the timer governs). NEVER keys on the staked entry vanishing or its wallclock
# going stale (a staked CRDS entry lingers ~48h); only on the UNSTAKED pubkey APPEARING, whose ~15s CRDS
# TTL makes a present entry provably recent. Guards: A2 (positive, pubkey-pinned, absent→present
# transition, N-consecutive), A4 (peers must be manual-recovery), A6 (>=2 independent RPC vantage points).
# v0.6.8 (F-A, Audit-2 r2): the matched unstaked pubkey must be advertised at the HOLDER's gossip endpoint
# — the ip:port of the staked identity's own (lingering ~48h) CRDS entry. agave set-identity KEEPS PORTS,
# so a self-fenced holder re-advertises its unstaked identity at exactly the endpoint its staked identity
# last used. A watched key present at a DIFFERENT endpoint is a NON-holder peer (multi-node topology) and
# is IGNORED — only the CURRENT holder's unstaked-at-the-staked-endpoint qualifies, so the multi-peer
# watch-list is safe. Staked absent from gossip ⇒ cannot anchor ⇒ no fast-take (the timer governs). Without
# this anchor a non-holder peer's unstaked flip could skip the timer on an irrelevant signal and take on
# the liveness gate alone, re-opening the transient-vote-pause double-sign the TAKEOVER_DELAY+N3 anchor closes.
# v0.6.8 (S1): compute + ENFORCE the inter-spare stagger floor so STANDBY and BACKUP can't both fast-take
# on the same relinquish. A spare must wait at least (its TAKEOVER_DELAY - the STANDBY's TAKEOVER_DELAY)
# past detection before fast-taking, so the v0.6.7 timer serialization survives the timer skip. The node
# COMPUTES this from STANDBY_TAKEOVER_DELAY (set the same on every spare = the STANDBY's delay) and ENFORCES
# max(FASTPATH_STAGGER_SECS, required) — an operator cannot under-set it. Bad/absent config ⇒ fail-closed
# (sets _fastpath_disabled; the gate + peer_has_relinquished then never fast-take). Returns 1 if disabled.
_fastpath_compute_stagger() {
    _fastpath_disabled=""; _fastpath_stagger_floor=$FASTPATH_STAGGER_SECS
    if [[ ! "$STANDBY_TAKEOVER_DELAY" =~ ^[0-9]+$ ]]; then
        _fastpath_disabled="STANDBY_TAKEOVER_DELAY not set/numeric ('${STANDBY_TAKEOVER_DELAY}')"; return 1
    fi
    local std=$((10#$STANDBY_TAKEOVER_DELAY))
    if [[ $std -gt $TAKEOVER_DELAY ]]; then
        _fastpath_disabled="STANDBY_TAKEOVER_DELAY ($std) > this node's TAKEOVER_DELAY ($TAKEOVER_DELAY)"; return 1
    fi
    local required=$(( TAKEOVER_DELAY - std )); [[ $required -lt 0 ]] && required=0
    [[ $required -gt $_fastpath_stagger_floor ]] && _fastpath_stagger_floor=$required
    # F-B: a ZERO topology-derived stagger (STANDBY_TAKEOVER_DELAY >= TAKEOVER_DELAY ⇒ required==0) lets this
    # node fast-take with no delay relative to the STANDBY — correct ONLY for the declared first spare. With
    # no runtime role field, require an EXPLICIT opt-in so a misconfigured BACKUP can't silently inherit floor 0
    # and race the STANDBY into a two-spare take. (FASTPATH_STAGGER_SECS may still raise the floor, but a
    # required==0 on a non-first-spare means STANDBY_TAKEOVER_DELAY was mis-set — fail closed regardless.)
    if [[ $required -le 0 && "$WITNESS_FASTPATH_FIRST_SPARE" != "true" ]]; then
        _fastpath_disabled="zero stagger (STANDBY_TAKEOVER_DELAY ${std} >= TAKEOVER_DELAY ${TAKEOVER_DELAY}) but WITNESS_FASTPATH_FIRST_SPARE!=true — only the STANDBY (first spare) may fast-take with no stagger; on a BACKUP set WITNESS_FASTPATH_FIRST_SPARE=false and STANDBY_TAKEOVER_DELAY to the STANDBY's smaller delay"; return 1
    fi
    return 0
}

peer_has_relinquished() {
    [[ "$WITNESS_FASTPATH" == "true" ]] || return 1
    [[ -z "$_fastpath_disabled" ]] || return 1   # v0.6.8 (S1): fail-closed when the stagger config is bad
    [[ -n "$PRIMARY_UNSTAKED_PUBKEY" ]] || return 1
    [[ "$FASTPATH_PEER_RECOVERY_MANUAL" == "true" ]] || return 1   # A4: only when peers cannot auto re-stake
    local rpc info staked_ep pk pk_ep responders=0 vantages=0 _phr_rc
    for rpc in "$TIER2_RPC" "$TIER3_RPC"; do
        [[ -z "$rpc" ]] && continue
        _own_head_sample   # v0.7 (Block 6.3.1 fix round 2, S2): before each external read — a cycle whose flip fires TAKES (attempt_takeover's S2 note)
        info=$(curl -s -m 5 "$rpc" -X POST -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null)
        _phr_rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above) — post-op placement covers EVERY exit (parse-continue, final loop exit); no-op outside the armed unit
        [[ $_phr_rc -eq 0 ]] || continue
        echo "$info" | jq -e '.result' &>/dev/null || continue
        responders=$(( responders + 1 ))
        # F-A: ANCHOR to the HOLDER. Read the staked identity's gossip endpoint (its lingering ~48h CRDS
        # entry); a watched unstaked pubkey only counts when advertised at that SAME ip:port (set-identity
        # keeps ports). Staked not in gossip on this vantage ⇒ cannot anchor ⇒ skip (not a confirmed flip).
        staked_ep=$(echo "$info" | jq -r --arg sp "$STAKED_PUBKEY" '.result[]? | select(.pubkey == $sp) | .gossip // empty' 2>/dev/null | head -1)
        [[ -n "$staked_ep" ]] || continue
        # match ANY configured unstaked pubkey (space-separated list supports multi-peer topologies), but
        # ONLY when it is advertised at the holder's (staked) endpoint — a different endpoint = a non-holder peer.
        # shellcheck disable=SC2086
        for pk in $PRIMARY_UNSTAKED_PUBKEY; do
            pk_ep=$(echo "$info" | jq -r --arg pk "$pk" '.result[]? | select(.pubkey == $pk) | .gossip // empty' 2>/dev/null | head -1)
            [[ -n "$pk_ep" && "$pk_ep" == "$staked_ep" ]] && { vantages=$(( vantages + 1 )); break; }
        done
    done
    # A6: require >= 2 independent vantage points to have ANSWERED (single-RPC / co-partitioned view → no
    # fast-path; the timer governs). Fewer responders is NOT a relinquish signal.
    if [[ $responders -lt 2 ]]; then _fastpath_confirm=0; return 1; fi
    # A2: record the ABSENT side of the transition — the unstaked key is not (yet) advertised anywhere.
    if [[ $vantages -eq 0 ]]; then _fastpath_absent_seen=1; _fastpath_confirm=0; return 1; fi
    # Corroborated flip: present on BOTH responders (A6) AND we saw it absent earlier this episode (A2 edge,
    # so a stale remnant present from before the incident cannot latch). Require N consecutive such cycles.
    if [[ $vantages -ge 2 && $_fastpath_absent_seen -eq 1 ]]; then
        _fastpath_confirm=$(( _fastpath_confirm + 1 ))
        if [[ $_fastpath_confirm -ge $FASTPATH_CONFIRM_SAMPLES ]]; then
            log_warn "[fast-path] holder UNSTAKED identity present at the staked endpoint (${staked_ep}) on ${vantages} vantage(s) for ${_fastpath_confirm} consecutive checks (after a prior absent) — POSITIVE relinquish"
            return 0
        fi
        return 1
    fi
    # present on only one vantage, or never observed absent this episode → not a corroborated transition
    _fastpath_confirm=0
    return 1
}

# ── v0.7 (Block 5.2, №8) — pre-warm lever (STANDBY-only; DEFAULT-OFF, live-test-gated) ─────────
# ONE bounded `authorized-voter add <staked>` per episode, issued inside the takeover delay
# window (the call site in attempt_takeover's delay branch). H4 idiom (timeout -k 5, rc 124/137
# = wedge). A failed/wedged add is logged and NOT retried this episode: the take path still
# performs its own authorized-voter add, so a pre-warm failure costs nothing (exact v0.6.7
# behavior) — while a per-cycle retry would hammer the same admin socket the take will need.
# DRY_RUN issues NOTHING (the §2.3 guarantee: zero admin-socket mutations) and logs the
# would-act once per episode. agave-only (no fdctl authorized-voter path in this tree).
_prewarm_voter_add() {
    # v0.7 (AG-1.2): FIRST - before the PREWARM_VOTER_ADD gate. This call sits in the delay window, ahead of take_staked_identity and its veto, so the
    # stop after the veto does not reach it (D0 F1): in AG mode FO never adds the staked voter. _prewarm_done stays 0, so _prewarm_reset is never armed.
    # B7.4: the stop asks a positive predicate (`if ! _ag_prewarm_allowed`) - an undefined predicate is "not allowed".
    if ! _ag_prewarm_allowed; then
        if [[ "${PREWARM_VOTER_ADD:-false}" == "true" && ${_ag_pv_logged:-0} -eq 0 ]]; then
            _ag_pv_logged=1
            log_warn "[prewarm] Alpenglow mode: PREWARM_VOTER_ADD=true is inert - FO never adds the staked voter (no authorized-voter call)"
        fi
        return 0
    fi
    [[ "${PREWARM_VOTER_ADD:-false}" == "true" ]] || return 0
    [[ ${_prewarm_done:-0} -eq 0 ]] || return 0
    _prewarm_done=1
    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[prewarm] [DRY RUN] would pre-warm authorized-voter add (staked) — no admin call in DRY_RUN"
        return 0
    fi
    if [[ "$VALIDATOR_TYPE" == "frankendancer" ]]; then
        log_warn "[prewarm] agave-only (no fdctl authorized-voter path) — skipping"
        return 0
    fi
    local out _rc
    out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" authorized-voter add "$STAKED_KEYPAIR" 2>&1); _rc=$?
    [[ -n "$out" ]] && log_info "[prewarm] add-voter: $out"
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    if [[ $_rc -eq 124 || $_rc -eq 137 ]]; then
        log_warn "[prewarm] authorized-voter add WEDGED (rc $_rc after ${SETIDENTITY_TIMEOUT}s) — not retried this episode; the take path performs its own add"
    elif [[ $_rc -ne 0 ]]; then
        log_warn "[prewarm] authorized-voter add failed (rc $_rc) — not retried this episode; the take path performs its own add"
    else
        log_info "[prewarm] authorized-voter add (staked) pre-warmed for this episode — hygiene: remove-all on episode reset"
    fi
    return 0
}

# №8 hygiene half: an UNSTAKED node must not keep the staked authorized voter registered past
# the episode (the exact limbo the lever exists to remove, inverted). Fires ONLY when this
# episode pre-warmed AND the episode ends WITHOUT this node holding staked: after a successful
# take the voter is LIVE (removing it would stop voting — give_back_identity's own remove-all
# owns that lifecycle), and DRY_RUN never issued the add so it never issues the remove. A
# failed remove says the manual command out loud — an idle spare with the staked voter still
# registered is a limbo the operator must see.
_prewarm_reset() {
    [[ ${_prewarm_done:-0} -eq 1 ]] || return 0
    _prewarm_done=0
    [[ "${PREWARM_VOTER_ADD:-false}" == "true" ]] || return 0
    [[ "$DRY_RUN" == "true" ]] && return 0
    [[ "$VALIDATOR_TYPE" == "frankendancer" ]] && return 0
    [[ -n "$STAKED_PUBKEY" && "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]] && return 0
    local out _rc
    out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" authorized-voter remove-all 2>&1); _rc=$?
    [[ -n "$out" ]] && log_info "[prewarm] remove-voter (episode-reset hygiene): $out"
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    [[ $_rc -ne 0 ]] && log_warn "[prewarm] episode-reset remove-all failed (rc $_rc) — the pre-warmed staked voter may still be registered on this UNSTAKED node; run 'agave-validator --ledger ${LEDGER_PATH} authorized-voter remove-all' manually"
    return 0
}
_prewarm_done=0   # №8: non-zero = this episode already pre-warmed (cleared by _prewarm_reset at episode end)

# ── v0.7 (Block 3, slice 4 / AUDIT-5 S-3) — blind-cycle stamp (BYTE-IDENTICAL in both daemons) ──
# A BLIND cycle = an ACTIVE-episode cycle in which an external observation of the holder was
# ATTEMPTED and NO provider yielded a usable one: (a) the liveness sampler returned nothing usable
# (both tiers failed/invalid), or (b) external confirm returned 2 (cannot confirm — both externals
# down/invalid). Callers stamp it through this seam (tests neuter it to simulate the pre-slice-4
# daemon). A cycle that attempts no observation (e.g. deep inside the countdown) is NOT blind — a
# pinned pair spanning such a stretch still proves silence, because lastVote is monotonic on-chain.
# INVARIANT(blindness-is-life): time we could not observe the holder counts as if the holder was
# voting; the countdown only counts OBSERVED silence. The takeover/recovery anchor takes
# max(..., _last_blind_end), so the FULL countdown re-elapses from the END of the last observed
# blind cycle. Blindness that began BEFORE the first sample was ever pinned is the same rule with
# zero prior observations: nothing to "restart" — the full countdown starts over from the end of
# blindness. A VOTING observation still re-anchors exactly as before — blindness never delays the
# LIVE verdict, only the take.
_note_blind_cycle() {
    _last_blind_end="$1"
    _liveness_obs_since=0   # blindness = no observation — the episode's observed span re-pins at the next successful sample
    _ep_blind_cycles=$((_ep_blind_cycles + 1))   # episode diagnostics (starvation page)
    log_info "[blindness-is-life] no usable external observation this cycle — countdown re-anchored to the end of blindness (mono ${1})"
}

# ── v0.7 (Block 3, slice-4 rework) — first-observation pin (BYTE-IDENTICAL in both daemons) ────
# Pins the EPISODE's first successful external observation (mono time; only if currently 0).
# Re-pinned after blindness (_note_blind_cycle resets it to 0, so the next successful sample
# re-pins); NEVER touched by the pair re-bases (tip-stall, backwards, provider flip) — those
# re-base the PAIR's comparability, not "how long we have been observing".
_note_observation() {
    [[ ${_liveness_obs_since:-0} -gt 0 ]] || _liveness_obs_since="$1"
}

# ── v0.7 (Block 3, slice 4) — OBSERVATION-SPAN FLOOR (RATIFIED by the reviewer, 2026-08-17;
# BYTE-IDENTICAL in both daemons; revert = delete this function, its two one-line call-site hunks,
# the VOTE_LIVENESS_MIN_SPAN knob and its validation/drift-table lines).
# SEMANTICS: a FROZEN-based take must rest on >= VOTE_LIVENESS_MIN_SPAN seconds of OBSERVED span
# since the EPISODE's first successful observation (or since the end of the last blind cycle):
# span = mono_now - _liveness_obs_since — NOT the re-basable pair pin. Returns 0 (SHORT) → the
# caller demotes the FROZEN verdict to "cannot determine yet" (never a verdict). Floor 0 disables
# (the config-drift table announces it).
# CORRECTNESS (the reviewer's argument, stated exactly): INVARIANT(baseline-rises-only-on-voting)
# means every non-VOTING re-base only LOWERS _liveness_first_vote; so on a FROZEN verdict the
# baseline <= the minimum lastVote observed since the last VOTING verdict (episode start if none),
# and lastVote is monotonic on-chain — FROZEN therefore proves the holder never exceeded that
# minimum over that whole stretch — up to the last sample's snapshot staleness (an external
# view that ADVANCES but LAGS compresses the observed tail; the tip-guard checks advance, not
# rate — a pre-existing exposure the floor narrows but does not close). obs_since re-pins at
# every VOTING verdict (the ADVANCED path and the fresh-proof re-check both stamp it — v0.7
# slice 5), so [obs_since, now] IS the proven stretch at ANY config (the snapshot-staleness
# qualifier above stays). The prior caveat — "across an in-episode VOTING verdict obs_since is
# OLDER than the proven stretch" — is HISTORY (measured: SPAN=100 with one observed vote took at
# t0+120 before the re-pin, t0+160 after; inert at the shipped defaults, DELAY 60 > floor 40).
# CONVERGENCE: inside an unblinded stretch obs_since stays PINNED while the SPAN grows
# monotonically, so the floor is always eventually met; residual flip cost returns to the accepted "+1 MIN_INTERVAL per flip".
# HISTORY: the first cut measured span from the re-basable pair pin and did NOT converge under
# provider-flip periods inside (MIN_INTERVAL, MIN_SPAN) — measured flip 20s/35s: NO take in 3600s
# (reviewer, 2026-08-17; never shipped).
# SIDE EFFECT: obs_since resets on blind cycles, so after ANY blindness the floor is a strict
# no-op (the re-anchored countdown 60s > floor 40s and obs_since re-pins ~one cycle after
# blindness ends) — the floor bites exactly where it was built for (the late-observed A9a
# episode) and nowhere else.
# A zero obs_since returns 1 (not short): a real FROZEN verdict structurally implies a successful
# sample THIS cycle, which pinned obs_since via _note_observation — that state only occurs in
# harnesses that mock the fence, never in the shipped daemons.
_liveness_span_short() {
    local floor="${VOTE_LIVENESS_MIN_SPAN:-40}" span
    [[ "$floor" =~ ^[0-9]+$ ]] || floor=40
    floor=$((10#$floor))
    [[ $floor -gt 0 ]] || return 1
    [[ ${_liveness_obs_since:-0} -gt 0 ]] || return 1
    span=$(( $(mono_now) - _liveness_obs_since ))
    if [[ $span -lt $floor ]]; then
        _ep_floor_holds=$((_ep_floor_holds + 1))   # episode diagnostics (starvation page)
        log_info "[liveness] FROZEN pair but only ${span}s observed this episode (< span floor ${floor}s) — cannot determine yet"
        return 0
    fi
    return 1
}

# ── v0.7 (Block 3, slice 5) — ACT-THEN-ALERT FRESH-PROOF RE-CHECK (BYTE-IDENTICAL in both
# daemons). The reviewer's pre-registered conditions (pre-registered at slice 3.5, binding):
#   (1) immediately before set-identity — a FRESH re-check = arithmetic on existing data PLUS one
#       short re-sample, NOT a full gate-cycle re-run;
#   (2) a re-check yielding VOTING or cannot-determine → ABORT, not proceed;
#   (3) between the re-check and set-identity: no network, no alerts; one bounded local veto read
#       allowed (the rule as it stands since Block 6.3.1 — the one read is [own-view]'s _own_view_veto,
#       LOCAL_RPC only, curl -m 2; slice 5 pre-registered zero network calls: no alert, no network log,
#       no gossip advisory).
# This extends the demote path's existing "safety action FIRST" rule (N2) to the take path: the
# gate verdict's proof was ~20s stale at the mutation (two curl -m 10 inside the sampler), and the
# pre-take 🔍 alert added more network latency AFTER the verdict, BEFORE the action.
# WHY ARITHMETIC-ON-PIN IS SOUND: the B2 invariant (the frozen path never re-bases —
# INVARIANT(baseline-rises-only-on-voting)) means _liveness_first_vote is the episode's min-rule
# baseline; one fresh cur against that pin is a valid verdict refresh REGARDLESS of the pin's age
# (a re-pinned pair can be as young as MIN_INTERVAL): lastVote is monotonic on-chain, so an
# advance past the min-rule baseline is always real, and a frozen read against it under-
# approximates the same-vantage delta — no MIN_INTERVAL wait is needed because the PAIR interval
# here is pin→now, not sample→sample. No confirm re-run, no gossip. Life signs are checked BEFORE
# the tip-freshness guard (deliberately inverted vs the fence's order): an advance cannot be
# invented even by a stale view, and both orders fail toward NOT taking on such a reading — this
# one re-anchors off a genuinely-observed on-chain value instead of discarding it.
# ABORT = VERDICT WITHDRAWN, NOT A FAILED TAKE: no cooldown is set, no episode state is dropped;
# the per-branch re-bases below leave exactly the state the corresponding
# staked_is_actively_voting paths would (including the flip diagnostics counter); pacing comes
# from the re-anchor (VOTING/blind) or the MIN_INTERVAL re-pin (flip/backwards/stale). On the
# PRIMARY the VOTING re-anchor variable is a dead store (that daemon's recovery anchor never
# reads it — same as its in-gate design): a VOTING abort there is paced by the observed-span
# floor + the recovery ladder (measured ~41s to a legitimate re-take); a BLIND abort re-anchors
# the FULL delay on both daemons. FAILURE DIRECTION: toward NOT taking.
# AFTER A RETURN-0 (condition 3): the caller places this immediately before the mutation, and between the
# "return 0" here and set-identity: no network, no alerts; one bounded local veto read allowed — the
# own-view veto's single LOCAL_RPC read ([own-view], Block 6.3.1) is the only thing that may run there.
# ABORT PAGES THROTTLE (storm guard): a vantage flipping at every re-check aborts every
# ~2×MIN_INTERVAL indefinitely (measured: 147 pages over 2000s unthrottled) — abort pages go
# through _recheck_abort_alert (first page immediate, repeats per ALERT_THROTTLE; the per-event
# log_warn lines are never throttled). The starvation page covers episode-level silence on its own.
# Branch ordering (a read-after-write bug in the spec's sketch, fixed here): decide → state writes
# (old values captured FIRST where the message needs them — the flip log must name OLD→NEW) →
# log_warn → alert_warn → return 1.
# NO 0-SENTINEL ARITHMETIC (the reviewer's Block-3 class note): now_r is only ever ASSIGNED into
# state here; no `now - 0`-style arithmetic on a 0-initialized mono timestamp is introduced.
# Returns 0 = proof refreshed → the mutation may proceed; 1 = ABORT.
# Storm guard for the abort pages (BYTE-IDENTICAL in both daemons): first page immediate — the
# throttle gates REPEATS only (the 0-sentinel/monotonic-clock lesson: a freshly booted host must
# never wait out the throttle for its FIRST page). Deliberately GLOBAL, not per-episode: it guards
# the operator channel, not episode state.
_recheck_abort_alert() {
    if [[ ${_recheck_abort_alert_ts:-0} -gt 0 ]]; then
        [[ $(( $(mono_now) - _recheck_abort_alert_ts )) -ge ${ALERT_THROTTLE:-600} ]] || return 0
    fi
    _recheck_abort_alert_ts=$(mono_now)
    alert_warn "$1"
}
# v0.7 (Block 6.3.1 fix round 3, U1 — the delta panels' DL-1, LB-1, LB-2): THE 6.3 BUILD'S RE-CHECK, RESTORED EXACTLY.
# The body below is byte-identical to the 6.3 build's (and the first 6.3.1 build's — test_act_then_alert (7) pins
# its cksum): ONE sampler call — TIER2, and TIER3 only when TIER2 yields nothing — and the decision on that ONE
# answer (VOTING, backwards, a provider flip or a stale reference abort; a frozen same-vantage answer proceeds).
# Fix round 1 asked the pinned vantage first (a recovered TIER2 showing the holder VOTING was never read: taken
# 21-34 s into its voting — DL-1) and fix round 2 read both tiers at once (the pinned answer was read at the
# re-check's START and carried a take that landed up to one tier timeout later, 10 s — 17 s at the house
# bound-counting — so a holder resuming in between was taken where this body reads TIER3 AFTER TIER2's timeout and
# sees the vote — LB-1; and a recovered TIER2 answering without an advance no longer aborted as a flip — taken
# 21-29 s into the voting — LB-2). Each regressed against this body; both are REMOVED. WHAT COMES BACK, named
# with the numbers in docs/SAFETY.md (the spare's own view, residuals 6 and 7): the MIRROR world — this body's own,
# the 6.3 build's too (the pair pinned on a TIER2 that splices or lags, an honest TIER3 showing the advance — TIER3
# is not read while TIER2 answers: taken) — and AV-6's STARVATION — the first 6.3.1 build's, an availability
# regression against the 6.3 build, which has no own-view veto and takes there: no own-head sample may sit inside
# this span (PROOF_MAX_AGE's), so the veto's youngest baseline is the pre-take sample, and its age at the veto is a
# SUM — that sample's own LOCAL read + TIER2's time to FAILURE (x: its 10 s timeout, or any unusable answer that
# arrives late — an error body, garbage, a refusal: the one sampler call falls to TIER3 on each) + TIER3's answer
# (y) + the veto's LOCAL read (+ glue); past OWN_HEAD_H (x + y + both LOCAL reads > 16 s) every veto is BLIND, a
# dead holder not taken over, the starvation page: after TIER2's timeout, TIER3 answering 7 s or later with prompt
# LOCAL reads, 5 s or later with every LOCAL read at 1 s; TIER2 failing at 8 s, TIER3 at 9 s (the stamps are
# whole seconds: on a real host one second less is BLIND at some phases). The span: R_worst 36 s, 49 s with the
# veto ([proof-gate]).
_fresh_proof_recheck() {
    # Fence off (explicit operator override at startup) → nothing to re-check against.
    [[ "$VOTE_LIVENESS_VERIFY" == "true" ]] || return 0
    # No pinned baseline: a real FROZEN verdict structurally implies the pin (same carve-out and
    # justification as _liveness_span_short) — only harnesses that mock the fence reach here bare.
    [[ -n "$_liveness_first_vote" ]] || return 0
    local s rest cur tip prov now_r delta old_prov
    s=$(get_staked_liveness_sample) || s=""
    now_r=$(mono_now)   # POST-read (the M2 discipline this helper already followed: every stamp below is taken after the answer)
    cur="${s%% *}"; rest="${s#* }"; tip="${rest%% *}"
    prov=""; [[ "$rest" == *" "* ]] && prov="${rest##* }"
    if [[ -z "$s" ]] || ! _canon_uint "$cur" || ! _canon_uint "$tip"; then   # M4: the ONE validator, re-asserted at the arithmetic site
        _note_blind_cycle "$now_r"
        log_warn "[act-then-alert] fresh re-check: no usable sample — cannot determine → ABORT (the blind stamp above re-anchors the countdown)"
        _recheck_abort_alert "⚠️ Take ABORTED at the final re-check: externals gave no usable sample (cannot determine). No action taken; the countdown re-anchored."
        return 1
    fi
    _note_observation "$now_r"
    delta=$(( cur - _liveness_first_vote ))
    if [[ $delta -gt ${VOTE_LIVENESS_EPSILON:-0} ]]; then
        LAST_LIVENESS_ACTIVE_TIME=$now_r   # STANDBY: N3 re-anchor input. PRIMARY: a DEAD STORE — its recovery anchor never reads this (kept for helper byte-identity; do NOT believe the primary re-anchors here — pacing there is the obs-floor + recovery ladder)
        _liveness_first_vote="$cur"; _liveness_first_tip="$tip"; _liveness_first_ts="$now_r"; _liveness_first_provider="$prov"
        _liveness_obs_since="$now_r"
        log_warn "[act-then-alert] fresh re-check: staked vote ADVANCED ${delta} slots since the pin — holder is VOTING → ABORT"
        _recheck_abort_alert "⚠️ Take ABORTED at the final re-check: the holder VOTED (+${delta} slots) between the verdict and the action. No action taken; the take must re-qualify from this observation (STANDBY: the full delay re-elapses; PRIMARY: the observed-span floor + recovery ladder)."
        return 1
    fi
    if [[ $delta -lt 0 ]]; then
        _liveness_first_vote="$cur"; _liveness_first_tip="$tip"; _liveness_first_ts="$now_r"; _liveness_first_provider="$prov"
        log_warn "[act-then-alert] fresh re-check: lastVote went backwards (Δ${delta}) — inconsistent view, cannot determine → ABORT"
        _recheck_abort_alert "⚠️ Take ABORTED at the final re-check: inconsistent external view (lastVote went backwards). No action taken."
        return 1
    fi
    if [[ "$prov" != "$_liveness_first_provider" ]]; then
        old_prov="$_liveness_first_provider"   # captured BEFORE the min-rule re-pin below overwrites it
        _ep_provider_flips=$((_ep_provider_flips + 1))   # episode diagnostics — same as the fence's flip path (starvation-page counter)
        [[ $cur -lt $_liveness_first_vote ]] && _liveness_first_vote="$cur"
        _liveness_first_tip="$tip"; _liveness_first_ts="$now_r"; _liveness_first_provider="$prov"
        log_warn "[act-then-alert] fresh re-check: provider flipped ${old_prov:-unknown}→${prov:-unknown} at the re-check — frozen reading not comparable → ABORT"
        _recheck_abort_alert "⚠️ Take ABORTED at the final re-check: the answering RPC vantage flipped (${old_prov:-unknown}→${prov:-unknown}); the frozen reading is not same-vantage comparable. No action taken."
        return 1
    fi
    if [[ $tip -le $_liveness_first_tip ]]; then
        [[ $cur -lt $_liveness_first_vote ]] && _liveness_first_vote="$cur"
        _liveness_first_tip="$tip"; _liveness_first_ts="$now_r"; _liveness_first_provider="$prov"
        log_warn "[act-then-alert] fresh re-check: cluster reference did not advance since the pin — view stale → ABORT"
        _recheck_abort_alert "⚠️ Take ABORTED at the final re-check: the external view is stale (cluster reference frozen since the pin). No action taken."
        return 1
    fi
    return 0
}

# ── [own-view] the spare's OWN view at the take — BYTE-IDENTICAL in both daemons (test_own_view) ──
# v0.7 (Block 6.3.1, reviewer 2026-09-27): TRIGGER on the slow reliable view (finalized), VETO on the
# fast one (confirmed). The detection reads (local_check_delinquency; the TIER2/TIER3 confirm) stay on
# `finalized`, now spelled out; this region adds the spare's OWN bank (LOCAL_RPC — the one stream no
# TIER2/TIER3 intermediary can splice) as a VETO at every take, in three pieces, all VETO-ONLY: nothing
# here can turn a hold into a take.
#   D2  per-episode own-bank state: the last own-bank "holder voting" observation (_own_bank_active_time —
#       a takeover/recovery-anchor input of its own that restarts watchdog-elapsed's silence) and the
#       highest holder lastVote the own bank showed this episode (_own_bank_max_vote). "Holder voting" is
#       POSITIVE evidence only (fix round 1, R1/R2): (i) a lastVote ABOVE the episode maximum already set —
#       stamped HERE, by _own_bank_note, for every caller (the one rule, N-is-all: the standby's main loop,
#       the primary's recovery path); (ii) the standby caller's not-delinquent cycle whose basis is positive —
#       the holder in agave's `current` list at MAX_DELINQUENT_SLOTS=0, or within the latency threshold of a
#       CANONICAL reference above 0 (a failed or skipped latency test is no evidence: local_check_delinquency's
#       _lcd_positive); (iii) a VOTING veto (below).
#   D4  own-head SAMPLES: one LOCAL getSlot{confirmed} per take-path cycle (the per-daemon caller decides
#       which cycles), one before EACH external read of the take path and between a TIER2 failure and TIER3
#       (fix round 1, R3 — the per-daemon callers below), and ONE at each take function's head, before the
#       re-check (the pre-take sample), each kept as "pre:post:slot" — the mono stamps taken immediately
#       BEFORE and AFTER its read — in a ring pruned to the last OWN_HEAD_H seconds. (b) at the take: the veto's own head
#       must EXCEED the oldest sample no older than OWN_HEAD_H — advancing NOW, not merely since the
#       episode opened (a spare cut off after the opening advanced from an opening baseline up to the cut
#       and would pass; getHealth cannot see a cut — agave compares against the spare's own blockstore).
#       (e) watchdog-elapsed reads the same samples for its rate layer ([elapsed-rate]).
#   D3  _own_view_veto: ONE bounded read of LOCAL_RPC, right after _fresh_proof_recheck returns 0 and
#       before the DRY_RUN branch on EVERY take path (the standby's take_staked_identity, the primary's
#       switch_to_staked — the N-is-all list is the set-identity-to-STAKED census in test_own_view).
# THE A8 RULE, AS IT STANDS SINCE 6.3.1 (the one text every site states): between the fresh re-check's
# return-0 and set-identity: no network, no alerts; one bounded local veto read allowed. The veto read is
# that one read — LOCAL_RPC only, one HTTP request, `curl -m 2` then its per-op pet; a veto's own alert
# fires only on the VETO path, i.e. after the take was already withdrawn (the alert never precedes a
# mutation).
# THE READ BOUND, derived: a loopback read of the spare's own node is MILLISECONDS (MEASURED 4-5 ms for a
# LOCAL getSlot — the ELAPSED_HEAD_GAP_MAX derivation) and the batch adds one FILTERED getVoteAccounts
# (one vote account, not the fleet), so 2 s is ~400x the healthy latency: a healthy node never trips it,
# and a node that cannot answer its own loopback within 2 s is unhealthy — the read fails, and a failed
# read is a veto (availability only). Every second of the bound lengthens the verdict→mutation span that
# PROOF_MAX_AGE's convergence arithmetic counts ([proof-gate]: the veto's worst = 2 s + a 7 s pet + ~1 s
# of parse glue = 10 s); 3 s would buy nothing and cost a second of that margin. The own-head samples use
# the same bound (the same read class).
# OWN_HEAD_H = 16 s, derived (short enough to catch a recent cut, long enough that a LIVE bank advances
# across it): a HEALTHY confirmed slot can hold (not advance) for up to 22 slots — 5 consecutive
# fully-skipped leader windows (4 slots each) + 2 slots of optimistic-confirmation jitter: 8.8 s at the
# ASSUMED 2.5 slots/s (the same assumed budget as SELFFENCE_RESTORE_CONFIRM_SECS; 5.9 s at the measured
# 3.7 — docs/SAFETY.md, Slot time). The age of a sample is measured veto-POST minus sample-PRE (so a
# baseline is never younger than it looks); the two answers' snapshots are at least age − 2 − 2 (each
# read's bound) − 1 (mono_now truncation) = age − 5 s apart, so an age >= 14 s guarantees > 8.8 s between
# the snapshots even with both LOCAL reads at their bound — a live bank has advanced (with PROMPT LOCAL
# reads, milliseconds, the snapshots are >= age − 1 s apart: an age >= 10 s already covers 8.8 s).
# The baseline is the OLDEST sample within OWN_HEAD_H, so its age is OWN_HEAD_H minus at most the largest
# gap between consecutive samples before the veto: 16 = 14 + 2 s of sample spacing ASSUMES samples no
# more than 2 s apart over the veto's last 16 s. WHERE THAT HOLDS (fix round 1, R3 — the panel's AV-3):
# the standby's take path with tiers answering within ~1 s (its cycles are TURBO_INTERVAL 1 s + the
# cycle's reads apart), and the primary's recovery take pass after its ladder sleep (sampled every 2 s
# through its last OWN_HEAD_H s) when the pass follows within ~14 s. WHERE IT DOES NOT: an external read
# is a gap with no sample inside it. Every external read of the take cycle before the fence's verdict is
# bracketed (fix rounds 1-2, R3 and S2 — N-is-all, attempt_takeover's S2 note: a sample before each read,
# between a TIER2 failure and TIER3, and between the confirm's own reads), so no gap holds more than ONE
# external read — but one read can be long: the gossip advisory's getClusterNodes and the external confirm's
# TIER3 read are bounded at 15 s (fix round 3 — the delta panel 2's CKB-2: this text said a tier read is 10 s),
# the liveness sampler's reads at 10 s, the gossip prefetch, the relinquish-flip reads and (in turbo, as the take
# cycle runs) the confirm's TIER2 reads at 5 s, and the re-check (inside the span: no sample may sit there) is ONE sampler
# call — TIER2's read, then TIER3's after a TIER2 failure. The baseline is the oldest sample that chain leaves
# within 16 s — MEASURED on the real loop (test_own_view (7c-age); fix round 3's 512-cell sweep: every age the
# same at MAX_DELINQUENT_SLOTS 0 / 15, CHECK_INTERVAL 5 / 3, 2.5 / 3.7 slots/s; GOSSIP_VERIFY as noted): TIER2
# answering in x s, TIER3 prompt → 16 s for x <= 5 (15 at x = 5 with GOSSIP_VERIFY on), 12 / 14 / 16 / 9 / 10 s
# at x = 6 / 7 / 8 / 9 / its bound; TIER2 down (timing out), TIER3 in y s → 10 / 12 / 14 / 16 / 14 / 15 / 16 s at
# y = 0..6, and from y = 7 NO sample in the window (from y = 5 with every LOCAL read at 1 s: the pre-take sample's
# age at the veto is its own LOCAL read + TIER2's time to failure (here its timeout; an unusable answer arriving
# late counts alike) + TIER3's answer + the veto's LOCAL read) — every veto
# blind, a dead holder never taken (docs/SAFETY.md residual 7, AV-6's starvation — the first 6.3.1 build's, back
# with the restored re-check); TIER3 answering in 10 s (its -m 15 reads answer), TIER2 in x s → 16 s for x <= 4
# (GOSSIP_VERIFY on: x <= 3, and 8 s at x = 4), 10 / 12 / 14 / 16 / 9 s at x = 5..9 — 8–16 s where a tier
# answers (a TIER3 whose reads all time out: residual 5 (a)'s class, 16 / 2 / 4 / 6 / 8 s with TIER2 at 0..4 s
# and GOSSIP_VERIFY on, and with TIER2 at 5 s or more the external confirm holds — its TIER2 read times out under
# turbo's -m 5 — no take, the 6.3 build alike); both tiers failing: no sample, no take (as ever). NAMED RESIDUALS
# (docs/SAFETY.md, residual 5): ONE long read followed by prompt fence and re-check reads leaves only the
# samples after it — the gossip advisory's (2 / 4 / 6 s with TIER2 at 1 / 2 / 3 s, GOSSIP_VERIFY on, the
# default), the confirm's TIER3 read (4–8 s at 12–14 s), the TIER2-unreachable page with both sends at their
# bounds — and a healthy confirmed-head hold of that length aligned with the veto (inside the 22-slot budget)
# vetoes BLIND: +60..+91 s. A baseline of A s withdraws a take (BLIND) only on a hold of A s: the matrix's
# 9–13 s cells cover the 22-slot budget at 2.5 slots/s with PROMPT LOCAL reads (>= 22.5 slots), NOT the
# derivation's LOCAL reads at their bound (that needs 14 s); its 8 s cell does not even with prompt reads (an
# aligned 8 s hold, 20 slots: BLIND, +90 s); 3.7 slots/s: the 5.9 s budget fits inside every matrix cell, not
# inside the long reads' 2 and 4 s (6.3.1 as first shipped: the pre-take sample alone — 5–10 s from TIER2 5 s
# on with GOSSIP_VERIFY on, 2–9 s with TIER3 at 10 s, and with TIER2 down no sample in the window from y = 7; fix
# round 1: 8 s at TIER2 down + TIER3 4 s, 6 / 8 s at TIER3 at 10 s + TIER2 3 / 4 s with GOSSIP_VERIFY on, and the
# unbracketed advisory pair (TIER2's read at its 15 s bound) left NO sample — every veto blind, never taken;
# fix round 2's concurrent re-check: the TIER3-at-10-s row 10–16 s, the TIER2-down row 10 s from y = 7 — removed,
# as are its regressions). And the EXPOSURE below OWN_HEAD_H is a
# NAMED RESIDUAL: a spare cut off (or frozen) within the baseline's age before the veto read (at most
# OWN_HEAD_H; measured 15 s, test_own_view (4b-residual)) advanced from the baseline up to the cut and
# passes (b) — docs/SAFETY.md ('The spare's own view').
# VETO iff ANY of (evaluated on the CONFIRMED view — the bank at the node's latest optimistic confirmation,
# agave rpc.rs bank(): optimistically_confirmed_bank):
#   [ov-read]    the read failed, timed out, or answered anything non-canonical: not a 2-member JSON-RPC
#                batch, a member not echoing the id this process just sent (matched by id, never by
#                position), a non-canonical slot or lastVote, the holder's vote account absent or twice
#                → BLIND (the fresh re-check's blind-abort semantics: _note_blind_cycle re-anchors)
#   [ov-head]    (D4 b) no own-head sample within OWN_HEAD_H, or the veto's confirmed head does not
#                exceed that baseline → BLIND (the own view cannot testify)
#   [ov-delinq]  the holder's vote account sits in agave's `current` list of the confirmed view → VOTING, it
#                voted within the last 128 slots (agave's own rule — rpc.rs get_vote_accounts partitions on
#                lastVote > bank slot − 128, AFTER the votePubkey filter) — WHATEVER MAX_DELINQUENT_SLOTS is
#                (fix round 1, R1 — the panel's L1: the latency threshold ACCELERATES the trigger; applied here
#                too, it read a holder voting 20 slots behind as "delinquent" and the take landed 13 s after the
#                holder's last vote). At the take a dead holder is past 128 slots on both presets: the earliest
#                take is >= 73 s after its last vote (docs/SAFETY.md, the cross-node invariant), and 128 slots +
#                the 2-slot confirmed lag are ~52 s at the assumed 2.5 slots/s, ~35 s at the measured 3.7.
#                Under the filter the answer holds the holder's own vote account only, so current-vs-delinquent
#                IS the verdict (a stray nodePubkey entry cannot appear; if one did, `current` still decides —
#                more vetoes, never fewer)
#   [ov-max]     (D2 iii) the holder's confirmed lastVote is ABOVE the highest the own bank showed this
#                episode → VOTING (it voted since); no own-bank value this episode → BLIND (no baseline)
# A VOTING veto stamps _own_bank_active_time (the D2 re-anchor: no take for a full TAKEOVER_DELAY, no
# watchdog-elapsed mint for a full floor, after it); a BLIND veto stamps the blind cycle. State writes
# precede the log line and the alert; the alert is throttled (first page immediate, repeats per
# ALERT_THROTTLE — the fresh re-check's storm-guard idiom); NO cooldown is set and no episode state is
# dropped — a withdrawn verdict, not a failed take. The batch puts getSlot FIRST: agave v4.2.1 evaluates a
# batch's members in array order (jsonrpc-core 18.0.0 src/io.rs:250-254 dispatches every call while
# collecting them, in order; both methods are synchronous — agave rpc/src/rpc.rs:2788/2813 — and
# jsonrpc-derive 18.0.0 src/to_delegate.rs:283 runs a synchronous body at dispatch), so the confirmed slot
# is never newer than the vote payload's bank: any skew between them can only make the holder look MORE
# current (the R2 read-order rule — fail toward the veto).
# The per-daemon callers (outside this region): the standby's main loop (the D2 stamp on a POSITIVE
# not-delinquent cycle in an open episode — local_check_delinquency's _lcd_positive — _own_bank_note on
# every own-bank read in it, one _own_head_sample per spare-posture cycle of an open episode),
# attempt_takeover (its anchor's D2 input; a sample before the confirm and the fence; its liveness probe
# split, a sample between a TIER2 failure and TIER3), the gossip prefetch, peer_has_relinquished and
# check_primary_dropped_identity (a sample before each getClusterNodes), tier2_check_delinquency (a sample
# between its payload, its MAX_DELINQUENT_SLOTS reference and its re-read), confirm_delinquency_external,
# staked_is_actively_voting and _elapsed_step (a sample between a TIER2 failure and TIER3),
# take_staked_identity (the pre-take sample, then the veto); the primary's attempt_safe_recovery (samples
# + notes on every recovery-eligible cycle, a sample before each external read of the pass, the delay's
# last OWN_HEAD_H s sampled per cycle, _recovery_ladder_sleep sampling every 2 s through its last OWN_HEAD_H
# s; its anchor reads _own_bank_active_time and a stamped lastVote advance stops the pass),
# _check_single_rpc (a sample before each external read) and switch_to_staked (the pre-take sample, then
# the veto). Every episode-close site calls _own_view_reset (N-is-all, listed in test_own_view).
_own_bank_active_time=0          # D2: mono stamp of the last own-bank "holder voting" observation this episode (0 = none)
_own_bank_max_vote=""            # D2 (iii): the highest holder lastVote the own bank showed this episode ("" = none yet)
_own_head_ring=""                # D4: own-head samples "pre:post:slot", oldest first, pruned to the last OWN_HEAD_H s
_own_rid=0                       # fresh JSON-RPC ids for the veto batch (mono-seeded at first use, +2 per read)
_own_veto_alert_ts=0             # the veto page's storm guard — GLOBAL, never reset with the episode
OWN_HEAD_H=16                    # max age (s, veto-post − sample-pre) of the own-head baseline — derived above; a constant, not a knob

_own_view_reset() {
    _own_bank_active_time=0; _own_bank_max_vote=""; _own_head_ring=""
    _ag_page_ts=0   # v0.7 (AG-1.2): the AG page's episode marker ends with the episode - every episode-close site calls this function (N-is-all)
    return 0
}

# _own_bank_note <lastVote> — fold a holder lastVote the OWN bank showed into the episode's maximum
# (canonical only: anything else is not a value the own bank showed, never arithmetic). Fix round 1 (R1 —
# the panel's L1): a lastVote ABOVE the maximum ALREADY SET this episode is the holder VOTING, whatever the
# caller's delinquency verdict says (at MAX_DELINQUENT_SLOTS > 0 a resumed holder whose votes land more than
# the threshold behind the reference, or whose not-delinquent window falls between two reads, reads
# "delinquent" while its lastVote climbs — folded in without a stamp, it disarmed [ov-max] for exactly that
# vote: the D0 race class was still taken, MEASURED 13 s after the last vote). So the stamp comes BEFORE the
# fold: _own_bank_active_time = now (the caller calls this right after its own-bank read returned — a
# post-read stamp), and _own_bank_advanced=1 tells a caller that must act on it this cycle (the primary's
# recovery pass). The FIRST value of an episode only sets the maximum — there is nothing to compare it with.
# VETO-ONLY: a stamp re-anchors the countdown (takeover or recovery) and restarts watchdog-elapsed's silence;
# it never enables anything. A dead holder's lastVote never rises: zero cost there.
_own_bank_advanced=0             # 1 = the last _own_bank_note call stamped an advance (read by the primary's recovery pass)
_own_bank_note() {
    _own_bank_advanced=0
    _canon_uint "${1:-}" || return 0
    if _canon_uint "${_own_bank_max_vote:-}" && [[ $1 -gt $_own_bank_max_vote ]]; then
        _own_bank_active_time=$(mono_now); _own_bank_advanced=1
        log_warn "[own-bank] the holder's lastVote ADVANCED in this node's own bank inside the open episode (${_own_bank_max_vote} → $1) — it voted: holder-voting evidence (D2); the countdown and watchdog-elapsed's silence restart from this read"
    fi
    if ! _canon_uint "${_own_bank_max_vote:-}" || [[ $1 -gt $_own_bank_max_vote ]]; then _own_bank_max_vote="$1"; fi
    return 0
}

# _own_head_sample — ONE LOCAL getSlot{confirmed} (the veto's commitment) + its per-op pet; a canonical
# answer joins the ring as "pre:post:slot"; the ring keeps only samples no older than OWN_HEAD_H.
_own_head_sample() {
    local _ohs_pre _ohs_post _ohs_b _ohs_rc _ohs_s _ohs_e _ohs_keep=""
    _ohs_pre=$(mono_now)
    _ohs_b=$(curl -s -m 2 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"confirmed"}]}' 2>/dev/null)
    _ohs_rc=$?
    _ohs_post=$(mono_now)
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above); no-op outside the armed unit
    _ohs_s=""
    [[ $_ohs_rc -eq 0 ]] && _ohs_s=$(printf '%s' "$_ohs_b" | jq -r '.result // empty' 2>/dev/null)
    _canon_uint "$_ohs_s" || return 0   # M4: an unusable head is no sample (the veto then finds no baseline — a veto)
    for _ohs_e in $_own_head_ring; do
        [[ $(( _ohs_post - ${_ohs_e%%:*} )) -le $OWN_HEAD_H ]] && _ohs_keep="${_ohs_keep:+$_ohs_keep }$_ohs_e"
    done
    _own_head_ring="${_ohs_keep:+$_ohs_keep }${_ohs_pre}:${_ohs_post}:${_ohs_s}"
    return 0
}

# the veto page's storm guard (first page immediate; repeats per ALERT_THROTTLE — the _recheck_abort_alert idiom)
_own_veto_alert() {
    if [[ ${_own_veto_alert_ts:-0} -gt 0 ]]; then
        [[ $(( $(mono_now) - _own_veto_alert_ts )) -ge ${ALERT_THROTTLE:-600} ]] || return 0
    fi
    _own_veto_alert_ts=$(mono_now)
    alert_warn "$1"
}

# _own_view_veto — the ONE bounded local veto read. Returns 0 = no veto (the take may proceed to its
# DRY_RUN branch / set-identity), 1 = VETO (the take is withdrawn; the caller returns 1).
_own_view_veto() {
    local _ovv_ida _ovv_idb _ovv_pre _ovv_post _ovv_b _ovv_rc _ovv_v="" _ovv_g _ovv_h _ovv_n _ovv_lv _ovv_ic _ovv_e _ovv_base="" _ovv_bs _ovv_age _ovv_kind="" _ovv_why=""
    [[ ${_own_rid:-0} -gt 0 ]] || _own_rid=$(( $(mono_now) * 1000 ))
    _own_rid=$(( _own_rid + 2 )); _ovv_ida=$_own_rid; _ovv_idb=$(( _own_rid + 1 ))
    _ovv_pre=$(mono_now)
    _ovv_b=$(curl -s -m 2 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d "[{\"jsonrpc\":\"2.0\",\"id\":${_ovv_ida},\"method\":\"getSlot\",\"params\":[{\"commitment\":\"confirmed\"}]},{\"jsonrpc\":\"2.0\",\"id\":${_ovv_idb},\"method\":\"getVoteAccounts\",\"params\":[{\"commitment\":\"confirmed\",\"votePubkey\":\"${VOTE_PUBKEY}\"}]}]" 2>/dev/null)
    _ovv_rc=$?
    _ovv_post=$(mono_now)
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above); no-op outside the armed unit
    # [ov-read] the shape, the ids, the canonical numbers — any failure is BLIND
    if [[ $_ovv_rc -ne 0 || -z "$_ovv_b" ]]; then
        _ovv_kind=blind; _ovv_why="the veto read of LOCAL_RPC failed (curl rc=${_ovv_rc}, bound 2 s)"
    elif ! printf '%s' "$_ovv_b" | jq -e 'type == "array" and length == 2' >/dev/null 2>&1; then
        _ovv_kind=blind; _ovv_why="the veto read did not answer the [getSlot,getVoteAccounts] batch with a 2-member array"
    else
        _ovv_v=$(printf '%s' "$_ovv_b" | jq -r --arg id "$_ovv_ida" '[.[] | select((.id|tostring) == $id)] | if length == 1 then (.[0].result // empty) else empty end' 2>/dev/null)
        _ovv_g=$(printf '%s' "$_ovv_b" | jq -r --arg id "$_ovv_idb" --arg v "$VOTE_PUBKEY" '[.[] | select((.id|tostring) == $id)] | if length == 1 then (.[0].result | if (type == "object" and (.current|type) == "array" and (.delinquent|type) == "array") then ([(.current + .delinquent)[] | select(.votePubkey == $v)] as $h | "\($h|length) \(if ($h|length) == 1 then ($h[0].lastVote|tostring) else "-" end) \([.current[] | select(.votePubkey == $v)] | length)") else "shape" end) else "id" end' 2>/dev/null)
        _ovv_h="${_ovv_g%% *}"; _ovv_lv="${_ovv_g#* }"; _ovv_ic="${_ovv_lv#* }"; _ovv_lv="${_ovv_lv%% *}"
        if ! _canon_uint "$_ovv_v"; then
            _ovv_kind=blind; _ovv_why="the veto batch carried no usable getSlot{confirmed} member echoing our id=${_ovv_ida} ('${_ovv_v}')"
        elif [[ "$_ovv_g" == "id" || "$_ovv_g" == "shape" || -z "$_ovv_g" ]]; then
            _ovv_kind=blind; _ovv_why="the veto batch carried no usable getVoteAccounts{confirmed} member echoing our id=${_ovv_idb} (${_ovv_g:-unparseable})"
        elif [[ "$_ovv_h" != "1" ]] || ! _canon_uint "$_ovv_lv" || ! _canon_uint "$_ovv_ic"; then
            _ovv_kind=blind; _ovv_why="the confirmed view does not show the holder's vote account ${VOTE_PUBKEY} exactly once with a canonical lastVote (entries=${_ovv_h:-?}, lastVote='${_ovv_lv}')"
        fi
    fi
    # [ov-head] (D4 b) advancing NOW: the veto's head must exceed the OLDEST sample no older than OWN_HEAD_H
    if [[ -z "$_ovv_kind" ]]; then
        for _ovv_e in $_own_head_ring; do
            if [[ $(( _ovv_post - ${_ovv_e%%:*} )) -le $OWN_HEAD_H ]]; then _ovv_base="$_ovv_e"; break; fi
        done
        if [[ -z "$_ovv_base" ]]; then
            _ovv_kind=blind; _ovv_why="no own-head sample within the last ${OWN_HEAD_H} s — this spare cannot show its own confirmed head advancing NOW"
        else
            _ovv_bs="${_ovv_base##*:}"; _ovv_age=$(( _ovv_post - ${_ovv_base%%:*} ))
            if [[ $_ovv_v -le $_ovv_bs ]]; then
                _ovv_kind=blind; _ovv_why="this spare's own confirmed head ${_ovv_v} has NOT advanced past ${_ovv_bs}, sampled ${_ovv_age} s ago (<= OWN_HEAD_H=${OWN_HEAD_H}) — a cut-off or frozen own view cannot testify"
            fi
        fi
    fi
    # [ov-delinq] the holder in agave's `current` list of the confirmed view (the 128-slot rule) — whatever MAX_DELINQUENT_SLOTS is
    if [[ -z "$_ovv_kind" ]]; then
        if [[ $_ovv_ic -ge 1 ]]; then
            _ovv_kind=voting; _ovv_why="the holder's vote account is in agave's current list of the confirmed view (lastVote ${_ovv_lv}, confirmed slot ${_ovv_v}: it voted within the last 128 slots)"
        fi
    fi
    # [ov-max] (D2 iii) it voted since the own bank last showed it
    if [[ -z "$_ovv_kind" ]]; then
        if ! _canon_uint "${_own_bank_max_vote:-}"; then
            _ovv_kind=blind; _ovv_why="the own bank showed no holder lastVote this episode — nothing to compare the confirmed lastVote ${_ovv_lv} against"
        elif [[ $_ovv_lv -gt $_own_bank_max_vote ]]; then
            _ovv_kind=voting; _ovv_why="the holder's confirmed lastVote ${_ovv_lv} is ABOVE the highest the own bank showed this episode (${_own_bank_max_vote}) — it voted"
        fi
    fi
    if [[ -z "$_ovv_kind" ]]; then
        log_info "[own-view] veto read clear: confirmed head ${_ovv_v} > baseline ${_ovv_bs} (${_ovv_age} s old), holder in agave's delinquent list of the confirmed view at lastVote ${_ovv_lv} <= own-bank max ${_own_bank_max_vote}"
        return 0
    fi
    # VETO — state writes FIRST, then the log line, then the (throttled) alert; no cooldown
    if [[ "$_ovv_kind" == "voting" ]]; then
        _own_bank_active_time=$_ovv_post
        log_warn "[own-view] VETO (holder voting): ${_ovv_why} — take withdrawn; the countdown and watchdog-elapsed's silence restart from this read (D2)"
        _own_veto_alert "⚠️ Take VETOED by this spare's own view: ${_ovv_why}. No action taken; the takeover countdown restarts."
    else
        _note_blind_cycle "$_ovv_post"
        log_warn "[own-view] VETO (blind): ${_ovv_why} — take withdrawn; the blind stamp above re-anchors the countdown"
        _own_veto_alert "⚠️ Take VETOED by this spare's own view (it could not testify): ${_ovv_why}. No action taken; the takeover countdown re-anchored."
    fi
    return 1
}
# ── [own-view] end shared block ──

# ── v0.7 (AG-1.1) — ALPENGLOW FEATURE-GATE TRIPWIRE (BOTH daemons, BYTE-IDENTICAL) ────────────
# REPORT ONLY. AG mode (the [ag] block below) does not read it: `_ag_mode` is unconditional in v0.7, because
# the gate read `active` on mainnet, testnet and devnet on 2026-11-01 (DESIGN-AG §1.2) and a predicate driven by
# this probe would only add failure classes (a stale id, a state file from an older version, the knob at 0).
# What the probe is for: it tells the operator when the RPC this node is configured with does NOT serve the
# cluster the node validates (the account reads pending or absent, or leaves `active`). Called once per cycle at
# the TOP of the main loop and NEVER inside a takeover/recovery/verdict path — the act-then-alert discipline
# (between the fresh re-check and set-identity: no network, no alerts; one bounded local veto read allowed) is
# untouched: this network read is nowhere near a mutation.
# The account (agave v4.4.0 and jito v4.4.0-jito, feature-set/src/lib.rs:1286 — a `facts` pin compares the id with
# both tags): owner Feature111111111111111111111111111111111111, 9 bytes, bincode Option<u64> —
#   tag 0 + eight zero bytes = pending (the activation transaction allocates 9 zero bytes: solana-feature-gate-interface
#   5.0.0 src/instruction.rs:11-19), tag 1 + the activation slot as u64 little-endian = active (runtime/src/bank.rs:6409).
# `jsonParsed` has no parser for the Feature program and answers base64 anyway, so the probe asks base64 and decodes the
# first nine bytes in jq with arithmetic only (no `base64 -d`: its flags differ between GNU and macOS; no `@base64d`: it
# is lossy for bytes >= 0x80, and the slot has them).
# COMPANION GATE deliberately NOT watched: alpenglow_fast_leader_handover (id FastLeaderHandover11111111111111111111111111,
# agave v4.4.0 feature-set/src/lib.rs:1523) is read at four sites — core/src/replay_stage.rs:1651,
# core/src/replay_stage/dead_slots.rs:157, core/src/replay_stage/update_parent.rs:152 and
# runtime/src/block_component_processor.rs:422 — all of them in block replay and block-marker processing (update-parent /
# leader handover). FO's behaviour depends on no gate (AG mode is unconditional), so there is nothing for a second probe to protect.
# (The 4.2.1 id FLHoAWBDjNh6zwmJ5i1NKK4KyD8otAiv7XxvmnFnVnKH this note used to cite no longer exists in 4.4.0.)
# _alpenglow_gate_fetch — the network seam (tests shadow THIS, or `curl` under it). One line on stdout + rc 0:
#   "<state> <slot> <tier>": absent 0 T2 (the account does not exist), pending 0 T2, active <slot> T2; T2/T3 = the vantage
#   that answered. Anything else — a wrong owner, short data, tag > 1, a JSON-RPC error, non-JSON, a transport failure —
#   tries the next tier; both tiers unusable → rc 1 (the caller treats that as "unknown").
_AGF_JQ='def sx: if . >= 65 and . <= 90 then . - 65 elif . >= 97 and . <= 122 then . - 71 elif . >= 48 and . <= 57 then . + 4 elif . == 43 then 62 elif . == 47 then 63 else -1 end;'
_AGF_JQ+=' if (.result | type) != "object" then "bad" elif .result.value == null then "absent 0" elif (.result.value | type) != "object" then "bad"'
_AGF_JQ+=' elif .result.value.owner != "Feature111111111111111111111111111111111111" then "bad" elif (.result.value.data | type) != "array" then "bad" elif (.result.value.data[1] != "base64") or ((.result.value.data[0] | type) != "string") then "bad"'
_AGF_JQ+=' else (.result.value.data[0] | .[0:12] | explode | map(sx)) as $v | if ($v | length) < 12 or ($v | any(. < 0)) then "bad" else'
_AGF_JQ+=' ([ range(0; 12; 4) as $g | ($v[$g]) as $a | ($v[$g + 1]) as $b | ($v[$g + 2]) as $c | ($v[$g + 3]) as $d | ($a * 4 + ($b / 16 | floor)), (($b % 16) * 16 + ($c / 4 | floor)), (($c % 4) * 64 + $d) ]) as $y'
_AGF_JQ+=' | if $y[0] == 0 then "pending 0" elif $y[0] == 1 then "active " + (reduce range(8; 0; -1) as $i (0; . * 256 + $y[$i]) | tostring) else "bad" end end end'
_alpenglow_gate_fetch() {
    local _agf_i rpc tier result _agf_rc _agf_v
    for _agf_i in 2 3; do
        if [[ $_agf_i -eq 2 ]]; then rpc="$TIER2_RPC"; tier="T2"; else rpc="$TIER3_RPC"; tier="T3"; fi
        [[ -z "$rpc" ]] && continue
        # the liveness sampler's curl idiom ("Cache-Control: no-cache" defeats HTTP/CDN caches)
        result=$(curl -s -m 10 "$rpc" -X POST \
            -H "Content-Type: application/json" -H "Cache-Control: no-cache" \
            -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getAccountInfo\",\"params\":[\"${ALPENGLOW_FEATURE_ID}\",{\"encoding\":\"base64\"}]}" 2>/dev/null)
        _agf_rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above) — post-op placement covers EVERY exit (success return, parse-continue, final loop exit); no-op outside the armed unit
        [[ $_agf_rc -eq 0 ]] || continue
        _agf_v=$(printf '%s' "$result" | jq -r "$_AGF_JQ" 2>/dev/null) || continue
        case "$_agf_v" in
            "absent 0"|"pending 0"|"active "[0-9]*) echo "${_agf_v} ${tier}"; return 0 ;;
        esac
    done
    return 1
}
# _alpenglow_gate_check — cadence + state machine around the seam. Self-gates on
# ALPENGLOW_GATE_CHECK_HOURS (0 = off); the FIRST check runs immediately regardless of host
# uptime (the 0-sentinel/monotonic lesson — the same first-immediate pattern as
# _recheck_abort_alert: the cadence gates REPEATS only). UNKNOWN (rc 1) never pages (but see the
# blind streak) and never overwrites the last KNOWN state.
# What it pages (ONE page per process run, `_alpenglow_paged`): a reading of pending or absent, or a change
# away from active — "the configured RPC may not serve the cluster this node validates; AG mode stays on".
# What it does not page: the first determination `active` (a log line and the heartbeat status line), nor a later
# change into active.
_alpenglow_gate_slot=""
_alpenglow_gate_tier=""
_alpenglow_paged=0
_alpenglow_gate_check() {
    [[ "${ALPENGLOW_GATE_CHECK_HOURS:-0}" =~ ^[0-9]+$ && $((10#$ALPENGLOW_GATE_CHECK_HOURS)) -gt 0 ]] || return 0
    local now out state rest slot tier prev _agc_wait
    now=$(mono_now)
    if [[ ${_last_alpenglow_check:-0} -gt 0 ]]; then
        # v0.7 (№9 fix B): the FULL cadence is earned only by a SUCCESSFUL probe; a failed one
        # retries on a 900 s floor (the _last_confirm_attempt form) — a transient failure must
        # not cost 6 h of gate blindness, and not stamping at all would re-create the slice-4
        # per-cycle probe-load problem.
        _agc_wait=$(( 10#$ALPENGLOW_GATE_CHECK_HOURS * 3600 ))
        [[ ${_alpenglow_fail_streak:-0} -gt 0 ]] && _agc_wait=900
        [[ $(( now - _last_alpenglow_check )) -lt $_agc_wait ]] && return 0
    fi
    _last_alpenglow_check=$now
    if ! out=$(_alpenglow_gate_fetch) || [[ -z "$out" ]]; then
        # v0.7 (№9 fix A) — the slice-4 lesson verbatim: a safety mechanism whose failure mode is
        # SILENCE is a dead gate that looks alive. Persistent fetch failure (provider dropped
        # getAccountInfo, the answer shape changed, both vantages rotated) must surface:
        # WARN-level on every failure (the operator's warn scan must see it), and a PAGE once the
        # streak says it is not a blip — 4 consecutive failures (~45–60 min at the 900 s retry
        # floor), repeating per ALERT_THROTTLE while the blindness persists; first page immediate
        # at the threshold (the 0-sentinel guard — the throttle gates repeats only).
        _alpenglow_fail_streak=$(( ${_alpenglow_fail_streak:-0} + 1 ))
        log_warn "[alpenglow] gate probe FAILED (streak ${_alpenglow_fail_streak}) — status UNKNOWN, keeping last known '${_alpenglow_gate_state:-none}'; retry in ~15m"
        if [[ ${_alpenglow_fail_streak} -ge 4 ]]; then
            if [[ ${_last_alpenglow_blind_alert:-0} -eq 0 || $(( now - _last_alpenglow_blind_alert )) -ge ${ALERT_THROTTLE:-600} ]]; then
                _last_alpenglow_blind_alert=$now
                alert_warn "⚠️ ALPENGLOW TRIPWIRE BLIND: ${_alpenglow_fail_streak} consecutive feature-gate probe failures — the gate could flip unseen. Check TIER2/TIER3 getAccountInfo availability (provider API change? both vantages rotated?)."
            fi
        fi
        return 0
    fi
    _alpenglow_fail_streak=0
    _last_alpenglow_blind_alert=0
    state="${out%% *}"; rest="${out#* }"; slot="${rest%% *}"; tier="${rest##* }"
    prev="$_alpenglow_gate_state"
    _alpenglow_gate_slot="$slot"; _alpenglow_gate_tier="$tier"
    if [[ "$state" != "active" ]]; then
        # pending, absent, or a change away from active: the RPC this node is configured with may not serve its cluster
        if [[ "$state" == "$prev" ]]; then
            log_warn "[alpenglow] feature gate: ${state} via ${tier} (unchanged) — AG mode stays on"
        else
            log_warn "[alpenglow] feature gate reads ${state} via ${tier} (was ${prev:-undetermined}) — AG mode stays on"
        fi
        if [[ ${_alpenglow_paged:-0} -eq 0 ]]; then
            _alpenglow_paged=1
            alert_warn "⚠️ ALPENGLOW TRIPWIRE reads ${state} via ${tier}; the configured RPC may not serve the cluster this node validates; AG mode stays on"
        fi
        if [[ "$state" != "$prev" ]]; then
            _alpenglow_gate_state="$state"
            save_state
        fi
        return 0
    fi
    if [[ "$state" == "$prev" ]]; then
        log_info "[alpenglow] feature gate: active since slot ${slot} via ${tier} (unchanged)"
        return 0
    fi
    log_info "[alpenglow] feature gate: ACTIVE since slot ${slot} via ${tier} (was ${prev:-undetermined}) — AG mode is on regardless of this reading; no page"
    _alpenglow_gate_state="active"
    save_state
    return 0
}
# _alpenglow_status_line — the standing status line, on the ♥ Heartbeat cadence (the _proof_status_line surface)
_alpenglow_status_line() {
    local _asl_s="${_alpenglow_gate_state:-undetermined}" _asl_do="this node never takes the staked identity automatically"
    [[ "$_asl_s" == "active" && -n "${_alpenglow_gate_slot:-}" ]] && _asl_s="active since slot ${_alpenglow_gate_slot}"
    # Only the spare has an armed take: on an armed one the line says what the node does.
    if _proof_role_is_spare && [[ "${AG_ARMED_TAKE:-}" == "true" ]]; then   # [status line: armed]
        _asl_do="this node is ARMED: it takes the staked identity by itself when every gate and the readiness margin allow it"
        [[ "${DRY_RUN:-}" == "true" ]] && _asl_do="this node is ARMED but DRY_RUN=true: it takes nothing, it only reports when it would"
    fi
    log_info "[alpenglow] tripwire: ${_asl_s}${_alpenglow_gate_tier:+ via ${_alpenglow_gate_tier}} | AG mode ON — ${_asl_do}"
}

# ── [ag] shared block — BYTE-IDENTICAL in both daemons (AG-1; pinned by tests/test_alpenglow_tripwire.sh) ──
# AG mode is the rule of v0.7 (DESIGN-AG §4, TASK-AG1 AG-1.1): FO never takes the staked identity automatically,
# on any role, on any cluster. `_ag_mode` returns 0 (AG mode) UNCONDITIONALLY. No env knob, no state file and no RPC
# answer can make it return non-zero in a shipped script; the tripwire above only reports. The take paths ask it
# (AG-1.2). The non-AG take path stays in the code as the retained path and is reachable only by tests, which shadow
# this function to return 1 (and the standby's _ag_take_allowed to return 0) after sourcing a daemon (the seam idiom: tests/lib/harness.sh `harness_ag_off`).
# AG-3: the ARMED cold take is decided by the standby's _ag_take_allowed (below the block, S only); this predicate still gates the primary's stop and the pre-warm.
_ag_mode() { return 0; }

# ── slot rates (AG-1.6; G11) ───────────────────────────────────────────────────────────────────────────────────────
# Every conversion between slots and seconds on an Alpenglow path uses an end of ONE table: the slot-params rows (one per reduce_slot_time_to_*ms gate:
# 400, 350, 300, 250, 200 ms; jito byte-identical to agave). 400 ms = 2.5 slots/s is the SLOWEST rate any row allows, 200 ms = 5 slots/s the FASTEST.
# Measured under Alpenglow: 4.667 slots/s median (4.567-4.817), mainnet 2026-11-01 (DESIGN-AG 1.2). The rule: a MINIMUM duration expressed in slots (the
# fewest seconds those slots can take) is converted at the FASTEST rate; an UPPER bound on elapsed time at the SLOWEST. The code needs the fast end only
# (the VAT schedule: the earliest the epoch can end); the slow end is named where a text states an upper bound ("up to ~51 s" = 128 slots at 2.5 slots/s).
# docs/SAFETY.md, "Slot time under Alpenglow", holds the table and the measurement; tests/test_ag_texts.sh pins both ends and every text that quotes them.
_AG_SLOTS_PER_S_FAST=5

# ── the vote-history file: CLASSIFIED and LOGGED, never touched (AG-1.3; G1 support, G6) ────────────────────────
# Alpenglow's set-identity needs <ledger>/vote_history-<node pubkey>.bin (D0.4: agave validator/src/commands/run/execute.rs:582-584,
# jito :590-592 — the file lives in the ledger directory whatever --tower says; no flag moves it). A WARM swap copies that file from the
# old holder to the new one (docs/SAFETY.md, Alpenglow); a cold take is an operator decision, never FO's. So FO only ever LOOKS at it:
# `stat` for the mtime and the size, one bounded read for the sha256. It never deletes, moves, copies, truncates or rewrites the file
# (and the tower deletion of the v0.6 primary demote is gone): tests/test_tower_handling.sh pins that by bash's own parse.
# _sha256_of <file> — the file's sha256 (hex) on stdout; rc 1 when no hashing tool exists or the bounded read failed.
# `timeout` bounds the read where it exists (every deploy host); a macOS test box without it still hashes.
_sha256_of() {
    local _h _tb=""
    command -v timeout >/dev/null 2>&1 && _tb="timeout -k 2 10"
    # shellcheck disable=SC2086
    if command -v sha256sum >/dev/null 2>&1; then _h=$($_tb sha256sum "$1" 2>/dev/null) || return 1
    elif command -v shasum >/dev/null 2>&1; then _h=$($_tb shasum -a 256 "$1" 2>/dev/null) || return 1
    else return 1; fi
    _h="${_h%% *}"
    [[ "$_h" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$_h"
}
# _vh_class [<episode-start, epoch seconds>] — the class of THIS node's vote-history file for the STAKED identity, one line, rc 0:
#   absent
#   present (mtime=<epoch s> size=<bytes> sha256=<hex>)
#   present-and-older-than-episode (…same fields…, episode-start=<epoch s>)  — its mtime is before the episode's first sample (wall time)
#   unavailable (<why>)                                                      — LEDGER_PATH empty, no staked pubkey, not a regular file
# A field that cannot be read inside `present` prints `unreadable` and the line still goes out; the caller pages or logs it as it is.
_vh_class() {
    local _vp _m _s _h _ep="${1:-}" _cls="present" _tail=""
    [[ -n "${LEDGER_PATH:-}" ]] || { printf 'unavailable (LEDGER_PATH empty)'; return 0; }
    [[ -n "${STAKED_PUBKEY:-}" ]] || { printf 'unavailable (staked pubkey unknown)'; return 0; }
    _vp="${LEDGER_PATH}/vote_history-${STAKED_PUBKEY}.bin"
    [[ -e "$_vp" ]] || { printf 'absent'; return 0; }
    [[ -f "$_vp" ]] || { printf 'unavailable (not a regular file)'; return 0; }
    _m=$(stat -c %Y "$_vp" 2>/dev/null); case "$_m" in ''|*[!0-9]*) _m=$(stat -f %m "$_vp" 2>/dev/null) ;; esac   # GNU/busybox stat, then BSD stat (macOS harness)
    case "$_m" in ''|*[!0-9]*) _m="unreadable" ;; esac
    _s=$(stat -c %s "$_vp" 2>/dev/null); case "$_s" in ''|*[!0-9]*) _s=$(stat -f %z "$_vp" 2>/dev/null) ;; esac
    case "$_s" in ''|*[!0-9]*) _s="unreadable" ;; esac
    _h=$(_sha256_of "$_vp") || _h="unreadable"
    _watchdog_pet   # §5 per-op pet: the bounded read completed — no-op outside the armed unit
    if [[ "$_ep" =~ ^[0-9]+$ && "$_m" =~ ^[0-9]+$ ]]; then
        _tail=" episode-start=$_ep"
        [[ $((10#$_m)) -lt $((10#$_ep)) ]] && _cls="present-and-older-than-episode"
    fi
    printf '%s (mtime=%s size=%s sha256=%s%s)' "$_cls" "$_m" "$_s" "$_h" "$_tail"
}
# _vh_log_after_demote <what> — after a CONFIRMED demote (the primary's switch_to_unstaked, the standby's give_back_identity):
# the class and sha256 of the file a warm swap would copy to the next holder. A log line only; nothing is read twice.
_vh_log_after_demote() {
    log_info "[vote-history] after ${1:-the demote}: ${LEDGER_PATH:-<LEDGER_PATH empty>}/vote_history-${STAKED_PUBKEY:-<staked pubkey unknown>}.bin is $(_vh_class) — the file a warm swap copies to the next holder; FO never deletes, moves or rewrites it"
}

# ── the validator's version against the minimum, and the class of a getHealth answer (AG-1.5; G8, G9) ───────────────
# MIN_VALIDATOR_VERSION (default 4.4.0): the AG page calls a spare below it NOT READY and one startup page says so. The running
# version is what the node ANSWERS: getVersion on LOCAL_RPC, field solana-core (D0.7, F6) - agave and jito both read "4.4.0", there is
# no client id in that answer; the executable's own --version is not used and its `src:` is never parsed. Pre-release orders BEFORE
# release (semver precedence), so 4.4.0-rc.1 < 4.4.0 and a release candidate reads NOT READY (the conservative side).
# _numcmp <digits> <digits> - -1, 0 or 1 by value, with no arithmetic (no overflow): leading zeros dropped, then the length, then the strings.
_numcmp() {
    local _a="$1" _b="$2"
    _a="${_a#"${_a%%[!0]*}"}"; _b="${_b#"${_b%%[!0]*}"}"
    if [[ ${#_a} -ne ${#_b} ]]; then [[ ${#_a} -lt ${#_b} ]] && echo -1 || echo 1; return 0; fi
    if [[ "$_a" == "$_b" ]]; then echo 0; elif [[ "$_a" < "$_b" ]]; then echo -1; else echo 1; fi
}
# _semver_parse <s> - rc 0 with _sv_maj / _sv_min / _sv_pat / _sv_pre set when <s> is MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD]
# (digits only in the first three, 1-9 each; dot-separated non-empty pre-release identifiers); rc 1 otherwise. Build metadata is dropped.
_semver_parse() {
    local _re='^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})(-([0-9A-Za-z.-]+))?(\+[0-9A-Za-z.-]+)?$'
    [[ "$1" =~ $_re ]] || return 1
    _sv_maj="${BASH_REMATCH[1]}"; _sv_min="${BASH_REMATCH[2]}"; _sv_pat="${BASH_REMATCH[3]}"; _sv_pre="${BASH_REMATCH[5]}"
    [[ "$_sv_pre" == *..* || "$_sv_pre" == .* || "$_sv_pre" == *. ]] && return 1
    return 0
}
# _semver_cmp <a> <b> - prints -1, 0 or 1 (semver 2.0.0 precedence, section 11); rc 1 and nothing printed when either is not a version.
_semver_cmp() {
    local _am _an _ap _ar _c _i _x _y _first
    local -a _pa _pb
    _semver_parse "$1" || return 1
    _am="$_sv_maj"; _an="$_sv_min"; _ap="$_sv_pat"; _ar="$_sv_pre"
    _semver_parse "$2" || return 1
    for _c in "$(_numcmp "$_am" "$_sv_maj")" "$(_numcmp "$_an" "$_sv_min")" "$(_numcmp "$_ap" "$_sv_pat")"; do
        [[ "$_c" != "0" ]] && { echo "$_c"; return 0; }
    done
    [[ -z "$_ar" && -z "$_sv_pre" ]] && { echo 0; return 0; }
    [[ -z "$_ar" ]] && { echo 1; return 0; }        # a release orders after its own pre-releases
    [[ -z "$_sv_pre" ]] && { echo -1; return 0; }
    IFS=. read -r -a _pa <<< "$_ar"
    IFS=. read -r -a _pb <<< "$_sv_pre"
    for ((_i = 0; ; _i++)); do
        [[ $_i -ge ${#_pa[@]} && $_i -ge ${#_pb[@]} ]] && { echo 0; return 0; }
        [[ $_i -ge ${#_pa[@]} ]] && { echo -1; return 0; }     # the shorter list of identifiers orders first
        [[ $_i -ge ${#_pb[@]} ]] && { echo 1; return 0; }
        _x="${_pa[$_i]}"; _y="${_pb[$_i]}"
        [[ "$_x" == "$_y" ]] && continue
        if [[ "$_x" =~ ^[0-9]+$ && "$_y" =~ ^[0-9]+$ ]]; then
            _c=$(_numcmp "$_x" "$_y"); [[ "$_c" == "0" ]] && continue
            echo "$_c"; return 0
        fi
        [[ "$_x" =~ ^[0-9]+$ ]] && { echo -1; return 0; }     # a numeric identifier orders before an alphanumeric one
        [[ "$_y" =~ ^[0-9]+$ ]] && { echo 1; return 0; }
        _first=$(printf '%s\n%s\n' "$_x" "$_y" | LC_ALL=C sort | head -n 1)   # ASCII order whatever the locale
        [[ "$_first" == "$_x" ]] && echo -1 || echo 1
        return 0
    done
}
# _validate_semver NAME - startup refusal for a minimum that is not a version (the _validate_numeric idiom).
_validate_semver() {
    local name="$1" val="${!1}"
    _semver_parse "$val" || { log_error "Bad ${name}: require a semantic version like 4.4.0 (got '${val}')"; exit 1; }
}
# _local_version - the LOCAL node's solana-core string on stdout; rc 1 and nothing printed when there is no usable answer.
_local_version() {
    local _b _rc _v
    _b=$(curl -s -m 3 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"getVersion"}' 2>/dev/null)
    _rc=$?
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above) - no-op outside the armed unit
    [[ $_rc -eq 0 && -n "$_b" ]] || return 1
    _v=$(printf '%s' "$_b" | jq -r 'if (.result | type) == "object" and (.result["solana-core"] | type) == "string" then .result["solana-core"] else empty end' 2>/dev/null) || return 1
    [[ -n "$_v" ]] || return 1
    printf '%s' "$_v"
}
# _version_eval - sets _ver_state (ok | below | unreadable | skip) and _ver_text (the words the AG page and the startup page carry).
# Frankendancer: not checked - a named LIMIT (D0.7: fdctl prints another version string, and nothing here reads it), no page.
_ver_state=""; _ver_text=""
_version_eval() {
    local _v _min="${MIN_VALIDATOR_VERSION:-4.4.0}" _c
    if [[ "${VALIDATOR_TYPE:-agave}" == "frankendancer" ]]; then _ver_state="skip"; _ver_text="not checked (frankendancer)"; return 0; fi
    _v=$(_local_version) || { _ver_state="unreadable"; _ver_text="not ready (the version is unreadable: LOCAL_RPC gave no usable getVersion answer)"; return 0; }
    if ! _semver_parse "$_v"; then _ver_state="unreadable"; _ver_text="not ready (the version is unreadable: '${_v:0:40}' is not a semantic version)"; return 0; fi
    _c=$(_semver_cmp "$_v" "$_min")
    case "$_c" in
        -1)  _ver_state="below"; _ver_text="not ready (version ${_v} is below the minimum ${_min})" ;;
        0|1) _ver_state="ok"; _ver_text="ok (version ${_v}, minimum ${_min})" ;;
        *)   _ver_state="unreadable"; _ver_text="not ready (the minimum '${_min}' is not a semantic version)" ;;
    esac
    return 0
}
# _version_class - the words of _version_eval, for a caller that wants a line.
_version_class() { _version_eval; printf '%s' "$_ver_text"; }
# _version_startup_check - ONE startup page per run, from the top of the main loop (never inside a take path): below the minimum pages at the
# first determination; an unreadable version pages once after 15 minutes of retries (LOCAL_RPC may still be starting); ok / frankendancer is a log line.
# Retries every 60 s until decided, then never reads again - the AG page reads the version fresh when it goes out.
_ver_done=0; _ver_first=0; _ver_last=0
_version_startup_check() {
    [[ ${_ver_done:-0} -eq 1 ]] && return 0
    local _now; _now=$(mono_now)
    [[ ${_ver_last:-0} -gt 0 && $(( _now - _ver_last )) -lt 60 ]] && return 0
    _ver_last=$_now; [[ ${_ver_first:-0} -eq 0 ]] && _ver_first=$_now
    _version_eval
    case "$_ver_state" in
        ok|skip) _ver_done=1; log_info "[version] ${_ver_text}" ;;
        below)   _ver_done=1; log_warn "[version] ${_ver_text}"
                 alert_warn "⚠️ VALIDATOR VERSION NOT READY: ${_ver_text}. Alpenglow readiness needs MIN_VALIDATOR_VERSION or newer (the warm swap, docs/SAFETY.md); upgrade this node. The AG page will say not ready." ;;
        *)       if [[ $(( _now - _ver_first )) -ge 900 ]]; then
                     _ver_done=1; log_warn "[version] ${_ver_text} (unreadable for $(( _now - _ver_first ))s)"
                     alert_warn "⚠️ VALIDATOR VERSION NOT READY: ${_ver_text} for $(( _now - _ver_first ))s. Check that LOCAL_RPC serves getVersion; the AG page will say not ready until it does."
                 else
                     log_info "[version] ${_ver_text} — retrying (LOCAL_RPC may still be starting)"
                 fi ;;
    esac
    return 0
}
# _health_class <getHealth JSON body> - names a LOCAL getHealth answer, one of (rc 0, stdout):
#   ok            result == "ok"
#   behind <N>    error.code == -32005 and error.data.numSlotsBehind a canonical unsigned integer
#   unknown       error.code == -32005 and error.data.numSlotsBehind null: agave answers Unknown while votor has seen no finalized slot
#                 (rpc/src/rpc_health.rs:94-103; rpc-client-api/src/custom_error.rs:16, :158-167; D0.6)
#   unreadable    anything else: no body, not JSON, another error, a garbage count
# It names an answer and decides nothing: Tier-1 and the two self-fence sites keep their own decisions (AG-1 changes none of them).
_health_class_seen=""
_health_class() {
    local _r _n _p
    [[ -n "${1:-}" ]] || { printf 'unreadable'; return 0; }
    _p='if type != "object" then "bad" elif .result == "ok" then "ok"'
    _p+=' elif (.error | type) == "object" and .error.code == -32005 and (.error.data | type) == "object" and (.error.data | has("numSlotsBehind")) then'
    _p+=' (.error.data.numSlotsBehind | if . == null then "unknown" elif type == "number" then "behind " + tostring else "bad" end) else "bad" end'
    _r=$(printf '%s' "$1" | jq -r "$_p" 2>/dev/null) || { printf 'unreadable'; return 0; }
    case "$_r" in
        ok|unknown) printf '%s' "$_r" ;;
        "behind "*) _n="${_r#behind }"; if _canon_uint "$_n"; then printf 'behind %s' "$_n"; else printf 'unreadable'; fi ;;
        *)          printf 'unreadable' ;;
    esac
}

# ── VAT admission (AG-1.4; G7) ─────────────────────────────────────────────────────────────────────────────────────
# Under Alpenglow a vote account counts only if it is in the epoch's VAT-filtered stake set (A11): getVoteAccounts' epochVoteAccount is
# membership in the CURRENT epoch's epoch stakes. A staked account that was not admitted reads activatedStake > 0 and epochVoteAccount
# false: its votes are not counted, it looks like a dead holder, and a demote or a take would change nothing (G7). Admission for an epoch is
# fixed one epoch earlier (DESIGN-AG 1.3), so the flag is read with the epoch it came from.
# _vat_read - ONE bounded LOCAL batch [getEpochInfo, getVoteAccounts{votePubkey, keepUnstakedDelinquents:true}, getEpochInfo] at commitment
# finalized (rpc/src/rpc.rs:1161-1252: without keepUnstakedDelinquents a delinquent account with zero stake is DROPPED from the answer).
# Two different epochs = boundary: the flag speaks for the epoch of the bank the request read, so it stays unknown this time. Sets:
#   _vat_state  admitted | notadmitted (flag false, activatedStake > 0) | unstaked (flag false, activatedStake 0) | unknown | boundary
#   _vat_stake  activatedStake (lamports), "" when not read     _vat_epoch  the epoch of the read, "" when not read
#   _vat_left   slots left in that epoch at the read, ""        _vat_why    why unknown (no pubkey, no answer, no entry, ...)
# An ABSENT entry (or more than one, or no flag) is unknown - NEVER "not admitted" or "unstaked": a filtered answer can be empty for an
# account that exists.
_vat_state=""; _vat_stake=""; _vat_epoch=""; _vat_left=""; _vat_why=""; _vat_read_ts=0; _vat_next_ts=0; _vat_page_ts=0
_VAT_JQ='def by($i): (map(select(type == "object" and .id == $i)) | .[0]); if type != "array" then "unknown no-batch-answer"'
_VAT_JQ+=' else (by(1).result) as $a | (by(3).result) as $c | (by(2).result) as $v'
_VAT_JQ+=' | if ($a | type) != "object" or ($c | type) != "object" or ($a.epoch | type) != "number" or ($c.epoch | type) != "number" then "unknown no-epoch-info" elif $a.epoch != $c.epoch then "boundary \($a.epoch) \($c.epoch)" elif ($v | type) != "object" then "unknown no-vote-accounts" else'
_VAT_JQ+=' ([($v.current // []), ($v.delinquent // [])] | map(select(type == "array")) | add // [] | map(select(type == "object" and .votePubkey == $pk))) as $m | (if ($a.slotsInEpoch | type) == "number" and ($a.slotIndex | type) == "number" then ($a.slotsInEpoch - $a.slotIndex) else "-" end) as $left'
_VAT_JQ+=' | if ($m | length) != 1 then "unknown entries=\($m | length) \($a.epoch) \($left)" else ($m[0]) as $x | if ($x.epochVoteAccount | type) != "boolean" then "unknown no-flag \($a.epoch) \($left)"'
_VAT_JQ+=' elif $x.epochVoteAccount then "admitted \($x.activatedStake // "-") \($a.epoch) \($left)" elif ($x.activatedStake | type) != "number" then "unknown no-stake \($a.epoch) \($left)" elif $x.activatedStake == 0 then "unstaked 0 \($a.epoch) \($left)" else "notadmitted \($x.activatedStake) \($a.epoch) \($left)" end'
_VAT_JQ+=' end end end'
_vat_read() {
    local _b _rc _r _s _x1 _x2 _x3
    _vat_state="unknown"; _vat_stake=""; _vat_epoch=""; _vat_left=""; _vat_why=""
    if [[ -z "${VOTE_PUBKEY:-}" ]]; then _vat_why="no VOTE_PUBKEY"
    else
        # the body is one literal (the shipped census of RPC bodies, test_own_view (1a), reads each curl's -d as written)
        _b=$(curl -s -m 3 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getEpochInfo\",\"params\":[{\"commitment\":\"finalized\"}]},{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"getVoteAccounts\",\"params\":[{\"votePubkey\":\"${VOTE_PUBKEY}\",\"commitment\":\"finalized\",\"keepUnstakedDelinquents\":true}]},{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"getEpochInfo\",\"params\":[{\"commitment\":\"finalized\"}]}]" 2>/dev/null)
        _rc=$?
        _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above) - no-op outside the armed unit
        if [[ $_rc -ne 0 || -z "$_b" ]]; then _vat_why="no answer from LOCAL_RPC"
        elif ! _r=$(printf '%s' "$_b" | jq -r --arg pk "$VOTE_PUBKEY" "$_VAT_JQ" 2>/dev/null) || [[ -z "$_r" ]]; then _vat_why="the answer is not a batch of JSON-RPC results"
        else
            read -r _s _x1 _x2 _x3 <<< "$_r"
            case "$_s" in
                admitted|notadmitted|unstaked)
                    _vat_state="$_s"
                    _canon_uint "$_x1" && _vat_stake="$_x1"
                    _canon_uint "$_x2" && _vat_epoch="$_x2"
                    _canon_uint "$_x3" && _vat_left="$_x3" ;;
                boundary) _vat_state="boundary"; _vat_why="the epoch changed during the read (${_x1} -> ${_x2})" ;;
                *)        _vat_why="${_x1:-unreadable answer}"
                          _canon_uint "$_x2" && _vat_epoch="$_x2"
                          _canon_uint "$_x3" && _vat_left="$_x3" ;;
            esac
        fi
    fi
    _vat_read_ts=$(mono_now)
    # the next scheduled read: admitted - at the EARLIEST the epoch can end (_AG_SLOTS_PER_S_FAST, the fastest rate, AG-1.6), never sooner than 30 s;
    # anything else - at most every 600 s (or at the boundary, if sooner)
    local _w=600
    if [[ "$_vat_state" == "admitted" ]]; then
        _w=3600; [[ -n "$_vat_left" ]] && _w=$(( _vat_left / _AG_SLOTS_PER_S_FAST ))
    elif [[ -n "$_vat_left" && $(( _vat_left / _AG_SLOTS_PER_S_FAST )) -lt 600 ]]; then
        _w=$(( _vat_left / _AG_SLOTS_PER_S_FAST ))
    fi
    [[ $_w -lt 30 ]] && _w=30
    _vat_next_ts=$(( _vat_read_ts + _w ))
    return 0
}
# _vat_cycle - from the top of the main loop, on the schedule above (NOT every cycle): the first call reads; the first cycle after an epoch change
# reads (the schedule wakes at the earliest possible boundary); while not admitted / unknown / boundary it re-reads at most every 10 minutes.
# Logs a change of state; pages nothing by itself (the demote guard and the AG page carry the page).
_vat_cycle() {
    [[ -n "${VOTE_PUBKEY:-}" ]] || return 0
    local _now _prev; _now=$(mono_now)
    [[ $_now -ge ${_vat_next_ts:-0} ]] || return 0
    _prev="${_vat_state:-}"
    _vat_read
    if [[ "$_vat_state" != "$_prev" ]]; then
        case "$_vat_state" in
            admitted)           log_info "[vat] vote account ${VOTE_PUBKEY} is IN the epoch ${_vat_epoch:-?} vote set (activated stake ${_vat_stake:-?} lamports)" ;;
            notadmitted|unstaked) log_warn "[vat] vote account ${VOTE_PUBKEY} is NOT IN the epoch ${_vat_epoch:-?} vote set (${_vat_state}; activated stake ${_vat_stake:-?} lamports) - its votes are not counted; a demote or a take would not help" ;;
            *)                  log_info "[vat] vote-set admission of ${VOTE_PUBKEY} reads ${_vat_state}${_vat_why:+ (${_vat_why})}" ;;
        esac
    fi
    return 0
}
# _vat_reason - the reason class for a page: ONE bounded LOCAL getAccountInfo{jsonParsed} of the vote account. A V4 vote account at 4.4.0 exposes
# blsPubkeyCompressed (null when absent) and pendingDelegatorRewards (account-decoder/src/parse_vote.rs, D0.5); a field the answer does not carry
# prints as a LIMIT, never as a value (an older node's jsonParsed has neither).
_vat_reason() {
    local _b _rc _r _p
    _b=$(curl -s -m 3 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getAccountInfo\",\"params\":[\"${VOTE_PUBKEY}\",{\"encoding\":\"jsonParsed\",\"commitment\":\"finalized\"}]}" 2>/dev/null)
    _rc=$?
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above) - no-op outside the armed unit
    if [[ $_rc -ne 0 || -z "$_b" ]]; then printf 'unavailable (no answer from LOCAL_RPC getAccountInfo)'; return 0; fi
    _p='(.result.value // null) as $v | if ($v | type) != "object" then "unavailable (no account in the answer)"'
    _p+=' else ($v.data.parsed.info // null) as $i'
    _p+=' | "vote account balance " + (if ($v.lamports | type) == "number" then ($v.lamports | tostring) + " lamports" else "unavailable" end)'
    _p+=' + "; BLS key " + (if ($i | type) != "object" then "unavailable (not a parsed vote account in the answer - LIMIT)"'
    _p+=' elif ($i | has("blsPubkeyCompressed")) then (if $i.blsPubkeyCompressed == null then "ABSENT (no BLS key: the filter drops the account)" else "present" end)'
    _p+=' else "unavailable (this node jsonParsed has no blsPubkeyCompressed field - LIMIT)" end)'
    _p+=' + "; pending delegator rewards " + (if ($i | type) == "object" and ($i | has("pendingDelegatorRewards")) then ($i.pendingDelegatorRewards | tostring) + " lamports" else "unavailable (field absent - LIMIT)" end) end'
    _r=$(printf '%s' "$_b" | jq -r "$_p" 2>/dev/null) || _r=""
    [[ -n "$_r" ]] && printf '%s' "$_r" || printf 'unavailable (the answer could not be read)'
}
# _vat_summary [cached] - ONE line for a page: the admission state (read fresh now unless `cached`), and for a state that explains a silent vote the
# reason class and the named limits (the top-2000 cut is not checked; balance against rent(V4) + one epoch's VAT is stated, the row in force is not read).
_vat_summary() {
    local _t
    [[ "${1:-}" == "cached" ]] || _vat_read
    case "$_vat_state" in
        admitted)    _t="admitted (epoch ${_vat_epoch:-?}, activated stake ${_vat_stake:-?} lamports)" ;;
        notadmitted) _t="NOT ADMITTED (epoch ${_vat_epoch:-?}: activated stake ${_vat_stake:-?} lamports but epochVoteAccount false - votes are not counted)" ;;
        unstaked)    _t="NOT ADMITTED (epoch ${_vat_epoch:-?}: activated stake 0 - no stake to count)" ;;
        boundary)    _t="unknown (epoch boundary: ${_vat_why:-the epoch changed during the read})" ;;
        *)           _t="unknown (${_vat_why:-not read})" ;;
    esac
    case "$_vat_state" in
        notadmitted|unstaked)
            _t="${_t}; reason: $(_vat_reason); the filter keeps an account only with a BLS key, stake at the epoch snapshot, balance >= rent(V4) + one epoch's VAT (0.8 SOL per epoch on mainnet's 200 ms row, DESIGN-AG A11 - the row in force is not read here) and inside the top 2000 by stake (the cut is not checked - LIMIT)" ;;
    esac
    printf '%s' "$_t"
}
# _vat_hold <what fires> - called right before a VOTE-BASED demote (own-vote lag, vote latency, delinquency): rc 0 = WITHHOLD it, because this
# node's vote account is positively NOT in the epoch's vote set (not admitted, or no stake) - one page, throttled by ALERT_THROTTLE; rc 1 = proceed
# as ever (admitted, unknown, boundary, no VOTE_PUBKEY - the demote needs no VAT permission). A verdict of the withhold class read in the last
# 120 s stands (the lag fires again every cycle: no read per cycle); anything else is read FRESH now - a lapse that starts at a boundary must be seen
# before the lag trigger's ~27 s pass. The partition triggers (frozen slot, silent LOCAL RPC, getHealth behind, lost internet) never ask.
_vat_hold() {
    local _now; _now=$(mono_now)
    if ! { [[ "$_vat_state" == "notadmitted" || "$_vat_state" == "unstaked" ]] && [[ ${_vat_read_ts:-0} -gt 0 && $(( _now - _vat_read_ts )) -lt 120 ]]; }; then
        _vat_read
    fi
    case "$_vat_state" in
        notadmitted|unstaked)
            log_warn "[vat] ${1} withheld: the vote account ${VOTE_PUBKEY} is not in the epoch's vote set (${_vat_state}) - a demote would not help"
            if [[ ${_vat_page_ts:-0} -eq 0 || $(( _now - _vat_page_ts )) -ge ${ALERT_THROTTLE:-600} ]]; then
                _vat_page_ts=$_now
                alert "${1} would have demoted this node, but its vote account ${VOTE_PUBKEY} is NOT IN THE EPOCH'S VOTE SET: its votes are not counted (Alpenglow VAT admission), so a demote would not help. $(_vat_summary cached)" "$STAKED_PUBKEY" "NOT IN THE EPOCH'S VOTE SET 🚨"
            fi
            return 0 ;;
    esac
    return 1
}
# ── AG mode on the take paths (AG-1.2; G1, G2, G10) ────────────────────────────────────────────────────────────────
# In AG mode FO never takes the staked identity: the standby's take_staked_identity and the primary's switch_to_staked return 1 right after the
# own-view veto - before the keypair check, the DRY_RUN branch and every admin-socket call - and the standby's pre-warm function returns before its gate (it
# runs in the delay window, ahead of the take path and its veto). What is left is ONE page per episode: every gate FO has said "take now", the operator
# decides. The episode's marker is _ag_page_ts (the mono stamp of its last page, 0 = none yet): _own_view_reset clears it at EVERY episode-close
# site (N-is-all, listed in test_own_view), a restart forgets it. The same episode pages again after ALERT_THROTTLE, never sooner. The take paths
# stamp their cooldown (the failed take's N9 idiom) so the decision points are spaced - the episode state is NOT reset, and nothing here calls
# window_reset: the DRY_RUN branch's window_reset + cooldown re-pages every cooldown (G2's defect).
_ag_page_ts=0
_ag_pv_logged=0
# _ag_slot_final - this node's finalized slot on stdout, or "unavailable (<why>)": ONE bounded LOCAL getSlot (curl -m 3, petted).
_ag_slot_final() {
    local _b _rc _s
    _b=$(curl -s -m 3 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null)
    _rc=$?
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above) - no-op outside the armed unit
    if [[ $_rc -ne 0 || -z "$_b" ]]; then printf 'unavailable (no answer from LOCAL_RPC)'; return 0; fi
    _s=$(printf '%s' "$_b" | jq -r '.result // empty' 2>/dev/null)
    if _canon_uint "$_s"; then printf '%s' "$_s"; else printf 'unavailable (no slot in the answer)'; fi
}
# _ag_health_text - this node's getHealth, classified by AG-1.5's _health_class, in the words of the page: ONE bounded LOCAL call (curl -m 3, petted).
_ag_health_text() {
    local _b _rc _c
    _b=$(curl -s -m 3 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"getHealth"}' 2>/dev/null)
    _rc=$?
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above) - no-op outside the armed unit
    if [[ $_rc -ne 0 || -z "$_b" ]]; then printf 'unreadable (no answer from LOCAL_RPC)'; return 0; fi
    _c=$(_health_class "$_b")
    case "$_c" in
        ok)         printf 'ok' ;;
        "behind "*) printf 'behind by %s slots' "${_c#behind }" ;;
        unknown)    printf 'UNKNOWN (agave answers Unknown while votor has seen no finalized slot - error -32005 with numSlotsBehind null)' ;;
        *)          printf 'unreadable (not a getHealth answer FO knows)' ;;
    esac
}
# _ag_take_withheld <standby|primary> <the take path's own reason string> - the decision point of an AG-mode take. Returns 0 always; the caller returns 1.
# A repeat inside the episode (ALERT_THROTTLE) is a log line. A page reads every field it carries here, bounded and LOCAL (curl -m 3 each): a read that
# fails prints "unavailable (<why>)" and the page still goes out.
_ag_take_withheld() {
    local _role="$1" _why="${2:-}" _now _fts _since _ep="" _slot _health _ver _vat _vh _t
    _now=$(mono_now)
    if [[ ${_ag_page_ts:-0} -gt 0 && $(( _now - _ag_page_ts )) -lt ${ALERT_THROTTLE:-600} ]]; then
        log_info "[ag] ${_role}: take withheld in Alpenglow mode (${_why}) - this episode was paged $(( _now - _ag_page_ts ))s ago"
        return 0
    fi
    _ag_page_ts=$_now
    log_warn "[ag] ${_role}: take WITHHELD in Alpenglow mode - every gate says take now (${_why}); nothing was done"
    _fts="${_liveness_first_ts:-0}"
    if _canon_uint "$_fts" && [[ $_fts -gt 0 && $_now -ge $_fts ]]; then
        _since="$(( _now - _fts ))s since the episode's first liveness sample (lastVote ${_liveness_first_vote:-unknown}, cluster tip ${_liveness_first_tip:-unknown} at that read, provider ${_liveness_first_provider:-unknown})"
        _ep=$(( $(date +%s) - (_now - _fts) ))   # wall time of that sample: _vh_class compares the file's mtime (wall time) with it - a display value, no timer reads it
    else
        _since="unavailable (no liveness sample in this episode)"
    fi
    _slot=$(_ag_slot_final)
    _health=$(_ag_health_text)
    _ver=$(_version_class)
    _vat_read
    _vat=$(_vat_summary cached)
    case "$_vat_state" in
        notadmitted|unstaked) _vat="${_vat} - the holder's silence is likely a VAT lapse, not a death" ;;
    esac
    _vh=$(_vh_class "$_ep")
    _t="${_why} - every gate FO has said the take would happen now, and ${_ag_lead:-the primary never re-takes the staked identity automatically: nothing was done.}"
    _t="${_t} Holder silent ${_since}."
    _t="${_t} This node: finalized slot ${_slot}; getHealth ${_health}; validator ${_ver}."
    _t="${_t} VAT admission: ${_vat}."
    _t="${_t} Vote history ${LEDGER_PATH:-<LEDGER_PATH empty>}/vote_history-${STAKED_PUBKEY:-<staked pubkey unknown>}.bin: ${_vh}."
    _t="${_t} Operator path: warm swap - demote the old holder first, then move the vote history (docs/SAFETY.md, Alpenglow). ${_ag_opnote:-A cold take is an operator decision; FO never makes it.}"
    if [[ "$_role" == "primary" ]]; then
        alert "$_t" "$STAKED_PUBKEY" "RECOVERY WITHHELD — Alpenglow mode 🚨"
    else
        alert "$_t" "$STAKED_PUBKEY" "TAKEOVER WITHHELD — Alpenglow mode 🚨"
    fi
    return 0
}
# ── [ag] end shared block ──

# ── v0.7 (B7.4): the standby's pre-warm stop - S only, outside the [ag] block ────────────────────────────────────────────────────────────────
# _ag_prewarm_allowed - rc 0 only if FO may add the staked voter ahead of the take (PREWARM_VOTER_ADD). In rc1 NEVER: the armed cold take adds the voter itself, inside the take, after every gate. A POSITIVE
# predicate, used as `if ! _ag_prewarm_allowed; then <inert>; return 0; fi` as the FIRST statement of _prewarm_voter_add: an UNDEFINED predicate (rc 127) is "not allowed" (AG-1's `if _ag_mode` let it fall through).
_ag_prewarm_allowed() { return 1; }

# ── v0.7 (AG-3): the ARMED cold take - S only (the primary never takes: G10; P's switch_to_staked stays withheld) ──────────────────────────────────────────
# Outside the [ag] shared block on purpose: the block is byte-identical in both daemons and the primary has no armed take. The standby's take site asks _ag_take_allowed.
_AG_COLD_FLAG="--do-not-require-vote-history"   # agave-validator 4.4.0 `set-identity --help`: "Do not require saved vote history state for identity change" - named ONCE in this script (facts pins it)
_ag_lead=""; _ag_opnote=""                       # the page's two sentences: set by _ag_take_allowed, read by the shared _ag_take_withheld (empty = the AG-1 wording)
_ag_rdy_own=""; _ag_rdy_holder=""; _ag_rdy_margin=""; _ag_rdy_why=""
# PROOF_MAX_AGE (the figure of the [proof-gate] block) RE-DERIVED at AG-3.2 for the armed cold take (the figure is NOT changed; this paragraph lives HERE, outside the byte-identical [proof-gate] twin block, because only this daemon has the armed take): on an ARMED spare the span holds a third bounded local request after the recheck and the veto - the readiness
# margin (_ag_take_ready: ONE LOCAL getSlot{finalized}, curl -m 3, then its per-op pet 7 s, plus ~1 s of parse glue = 11 s). The worst REACHABLE span is therefore acceptance slack 3 +
# the recheck's 36 + the veto's 10 + the margin's 11 = 60 s > 50: it does NOT converge (by 10 s). The figure is left as it was and the non-convergence is named, not hidden: the edge
# check (require_relinquish_proof) is wired into no take path in this release (6.4 wires it), and the armed take's own gate is _ag_take_allowed. The 6.4 gate must either move
# PROOF_MAX_AGE to >= 61 (60 s + the 1 s margin idiom of 6.3.1) or take the readiness request BEFORE the recheck (outside the span). Past the margin the armed path runs `authorized-voter add`
# BEFORE `set-identity` (AG-3.3): a local admin call bounded by SETIDENTITY_TIMEOUT (15 s + 5 s kill grace); healthy it is milliseconds, a slow SUCCESS lengthens the span to the mutation by
# up to 15 s, a failure or a timeout ends the take before any set-identity.
# _ag_take_ready - DESIGN-AG 2.3 (ii) as ONE arithmetic gate on two numbers FO already reads: the spare's own finalized slot and the holder's last observed lastVote.
#   own    = _ag_slot_final: ONE LOCAL getSlot{finalized}, curl -m 3, petted. Under Alpenglow `finalized` IS the root (votor advances confirmed = finalized at each new root; DESIGN-AG 6, holder-slice
#            input (1)), so `own` is the floor an EMPTY vote history starts from: a node taken with set-identity votes no lower than its own root.
#   holder = _liveness_first_vote: the frozen lastVote the vote-liveness gate accepted. That baseline RISES only on a VOTING verdict and every other re-base only LOWERS it, so a FROZEN verdict means the
#            holder's latest observed lastVote is within VOTE_LIVENESS_EPSILON of it (0 by default: the accepted sample IS the baseline); a decision that arrived without a liveness sample (the witness fast
#            path) uses the latest sample the episode holds, and none -> hold.
#   Returns 0 iff both are canonical uints and own - holder >= AG_TAKE_MARGIN_SLOTS. Anything else returns 1 and says why in _ag_rdy_why: `finalized unavailable (...)`, `holder lastVote unavailable`,
#   `margin <N> < <K>`. FAIL-CLOSED: a failed read, an answer that is not a canonical integer, a missing baseline, an unusable knob - all hold. It pages nothing (the caller pages via _ag_take_withheld).
_ag_take_ready() {
    local _own _holder
    _ag_rdy_own=""; _ag_rdy_holder=""; _ag_rdy_margin=""; _ag_rdy_why=""
    _canon_uint "${AG_TAKE_MARGIN_SLOTS:-}" || { _ag_rdy_why="AG_TAKE_MARGIN_SLOTS unusable (${AG_TAKE_MARGIN_SLOTS:-unset})"; return 1; }
    _own=$(_ag_slot_final)
    _canon_uint "$_own" || { _ag_rdy_why="finalized ${_own}"; return 1; }
    _ag_rdy_own="$_own"
    _holder="${_liveness_first_vote:-}"
    _canon_uint "$_holder" || { _ag_rdy_why="holder lastVote unavailable"; return 1; }
    _ag_rdy_holder="$_holder"
    _ag_rdy_margin=$(( _own - _holder ))
    [[ $_ag_rdy_margin -ge $AG_TAKE_MARGIN_SLOTS ]] || { _ag_rdy_why="margin ${_ag_rdy_margin} < ${AG_TAKE_MARGIN_SLOTS}"; return 1; }
    return 0
}
# _ag_take_allowed - the predicate the take site asks (AG-3.1). rc 0 = the take may proceed: AG_ARMED_TAKE is the literal `true` AND _ag_take_ready returned 0 IN THIS CALL. rc 1 = withheld. No state is kept
# between calls and nothing is paged here (the site pages through _ag_take_withheld); one log line per call. It sets the page's two sentences (_ag_lead, _ag_opnote; empty after an allow).
# POLARITY: the site is `if ! _ag_take_allowed; then <withhold>; return 1; fi` - an UNDEFINED predicate (rc 127) is "not allowed", so a missing definition stops the take (the AG-1 stop, `if _ag_mode`, failed OPEN).
_ag_take_allowed() {
    _ag_lead=""; _ag_opnote=""
    if [[ "${AG_ARMED_TAKE:-}" != "true" ]]; then
        _ag_lead="this spare is NOT ARMED (AG_ARMED_TAKE=false): nothing was done."
        log_info "[ag] armed take: held (not armed: AG_ARMED_TAKE=${AG_ARMED_TAKE:-unset})"
        return 1
    fi
    if _ag_take_ready; then
        log_info "[ag] armed take: allowed (own finalized ${_ag_rdy_own}, holder lastVote ${_ag_rdy_holder}, margin ${_ag_rdy_margin} >= ${AG_TAKE_MARGIN_SLOTS})"
        return 0
    fi
    if [[ -n "$_ag_rdy_own" && -n "$_ag_rdy_holder" ]]; then
        _ag_lead="this spare is ARMED, but the readiness margin held the take: own finalized ${_ag_rdy_own}, holder lastVote ${_ag_rdy_holder}, margin ${_ag_rdy_margin} < AG_TAKE_MARGIN_SLOTS=${AG_TAKE_MARGIN_SLOTS}: nothing was done."
    else
        _ag_lead="this spare is ARMED, but the readiness margin held the take: ${_ag_rdy_why} (AG_TAKE_MARGIN_SLOTS=${AG_TAKE_MARGIN_SLOTS:-unset}): nothing was done."
    fi
    _ag_opnote="This spare is armed: it takes by itself once the readiness margin clears (docs/SAFETY.md, Armed cold take)."
    log_info "[ag] armed take: held (${_ag_rdy_why})"
    return 1
}
# _ag_cold_take_fields <vote-history class before the take> - the fields the TOOK / DRY-RUN pages carry for a cold take (the values _ag_take_allowed's last call measured).
_ag_cold_take_fields() {
    printf 'cold take: empty history, floor = own root %s; holder lastVote %s; margin %s slots; vote history before the take: %s' "${_ag_rdy_own:-?}" "${_ag_rdy_holder:-?}" "${_ag_rdy_margin:-?}" "${1:-unknown}"
}
# _vh_log_around_take <before|after> <class> - the twin of _vh_log_after_demote for the cold take: a log line, nothing is read twice, nothing is acted on.
_vh_log_around_take() {
    log_info "[vote-history] ${1} the cold take: ${LEDGER_PATH:-<LEDGER_PATH empty>}/vote_history-${STAKED_PUBKEY:-<staked pubkey unknown>}.bin is ${2:-unknown} - FO reports the class and never acts on it (a present file of any age gives the same floor as none; docs/SAFETY.md, Armed cold take)"
}


# ── v0.7 (Block 3, slice-4 rework) — TAKEOVER STARVATION PAGE (STANDBY ONLY; page-only) ────────
# A starving episode is SILENT: every hold path that moves the anchor (blindness re-anchor,
# provider flip, span-floor hold) keeps elapsed < TAKEOVER_DELAY, and the delay-branch early
# return in attempt_takeover fires BEFORE the single alert_warn in the fence_reason block —
# measured (reviewer, 2026-08-17): dead holder + both externals blinking one cycle every <=55s =
# NO take in an hour and ZERO pages. Called as the FIRST statement of attempt_takeover (before
# the H1.3 lockout), so it is reachable from EVERY hold path — the delay-branch early return
# included (that is where the measured silence lives).
# THE ANCHOR TRAP: held-time is measured from FIRST_DELINQUENT_TIME, NEVER from takeover_anchor —
# the anchor is exactly what starvation moves; an alarm anchored to it starves with the takeover.
# NOT gated by _takeover_alert_sent (that latch covers the one-shot fence alert; starvation must
# keep paging, throttled by ALERT_THROTTLE). Page-only: changes no verdict, triggers no action.
# Deliberately NOT on the primary's recovery path: post-failover the old primary sits unstaked
# indefinitely while the standby legitimately votes staked (manual switch-back is the documented
# path) — a symmetric recovery-starvation page would page forever in that healthy steady state.
_maybe_starvation_page() {
    local thr="${TAKEOVER_STARVATION_ALERT_SECS:-300}" now_s held
    [[ "$thr" =~ ^[0-9]+$ ]] || thr=300
    thr=$((10#$thr))
    [[ $thr -gt 0 ]] || return 0
    [[ ${FIRST_DELINQUENT_TIME:-0} -gt 0 ]] || return 0
    now_s=$(mono_now)
    held=$(( now_s - FIRST_DELINQUENT_TIME ))
    [[ $held -ge $thr ]] || return 0
    # The throttle gates REPEATS only. mono_now is boot-relative: on a freshly booted host
    # (uptime < ALERT_THROTTLE) an unguarded "now - 0" would silently delay the FIRST page
    # (measured: episode at uptime 50s → first page at held=550s instead of 300s).
    if [[ ${_last_starvation_alert:-0} -gt 0 ]]; then
        [[ $(( now_s - _last_starvation_alert )) -ge ${ALERT_THROTTLE:-600} ]] || return 0
    fi
    _last_starvation_alert=$now_s
    _starvation_paged=1
    alert_warn "⚠️ TAKEOVER STARVATION: holder delinquent ${held}s and the takeover is still held. This episode: blind cycles=${_ep_blind_cycles:-0}, provider flips=${_ep_provider_flips:-0}, span-floor holds=${_ep_floor_holds:-0}. Blindness re-anchors the countdown (blindness-is-life) — check TIER2/TIER3 RPC health and rate limits, and the holder itself; a post-self-fence re-take lockout also holds here (and is right to). Page-only: no action was taken."
}

# ── v0.7 (Block 3, slice-4 rework) — starvation resolution notice (STANDBY ONLY) ───────────────
# Called at every episode close — FIRST statement of window_reset (before FIRST_DELINQUENT_TIME is
# zeroed) and in the main-loop delinquency-cleared branch (which does not call window_reset): if
# this episode paged starvation, say it is over and how it ended; always drop the paging state.
_starvation_note_close() {
    if [[ -n "$_starvation_paged" && ${FIRST_DELINQUENT_TIME:-0} -gt 0 ]]; then
        alert_info "✅ Takeover starvation over — episode closed (${1}) after $(( $(mono_now) - FIRST_DELINQUENT_TIME ))s (blind=${_ep_blind_cycles:-0} flips=${_ep_provider_flips:-0} floor-holds=${_ep_floor_holds:-0})"
    fi
    _starvation_paged=""
    _last_starvation_alert=0
}

# --- Full takeover attempt (gates: window → delay → external confirm → gossip → take) ---
attempt_takeover() {
    local _gate_msg   # v0.7 (B7.5): the text of the lockout / cooldown line - logged at WARN once per 60 s per site, at INFO in between
    now=$(mono_now)   # v0.7 (Block 3): SAFETY clock — feeds the H1.3 lockout, the N3 anchor, the cooldown and the confirm throttle
    _maybe_starvation_page   # v0.7 (B3 s4 rework): FIRST — before the H1.3 lockout, reachable from EVERY hold path (the delay-branch early return included: that is where the measured silence lives)
    # v0.6.9 (H1.3): post-self-fence RE-TAKE LOCKOUT — checked before everything else. After a
    # self-fence demote the staked vote account WILL look delinquent+frozen (WE were the voter and we
    # stopped): external-confirm and vote-liveness would both pass and this node would take back the
    # identity it fenced away, re-creating the isolated-holder state. Refuse until the cooldown
    # elapses; the episode state was reset at the demote, so every gate then re-evaluates FRESH.
    # FAILURE DIRECTION: toward NOT taking (availability loss, never a double-sign).
    if [[ ${SELF_FENCE_DEMOTE_TIME:-0} -gt 0 && $(( now - SELF_FENCE_DEMOTE_TIME )) -lt ${SELF_FENCE_RETAKE_COOLDOWN:-600} ]]; then
        _gate_msg="Re-take locked out after self-fence: $(( SELF_FENCE_RETAKE_COOLDOWN - (now - SELF_FENCE_DEMOTE_TIME) ))s remaining — we fenced OURSELVES; the delinquency we see is (likely) our own demote, not a dead holder"
        # v0.7 (B7.5): WARN at most once per 60 s, the first call at once (a stamp of 0 is "never logged", not "a minute ago"); every other cycle the same text at INFO - the information stays, the WARN stream does not
        if [[ ${_last_lockout_log:-0} -eq 0 || $(( now - _last_lockout_log )) -ge 60 ]]; then
            log_warn "$_gate_msg"
            _last_lockout_log=$now
        else
            log_info "$_gate_msg"
        fi
        return 1
    fi
    # v0.7 (Block 3, slice 4 / AUDIT-5 A9a): capture the vote-liveness FIRST sample on EVERY
    # take-path cycle where it is missing — not only inside the delay branch below (where it lived
    # through slice 3). A late-triggering episode (elapsed already >= TAKEOVER_DELAY on the very
    # first call — a flaky LOCAL RPC delaying the window fill reaches this with stock config) must
    # still build a real observation span; pinned only by the fence's own first-sample path, the
    # verdict pair ended up just VOTE_LIVENESS_MIN_INTERVAL apart (measured: take at t0+10s).
    # A cycle whose sampler yields nothing usable is a BLIND cycle (AUDIT-5 S-3) — stamped BEFORE
    # the anchor below is computed, so this very cycle's blindness already re-anchors. Once ANY
    # blind cycle was observed this episode (_last_blind_end > 0), keep probing even after the pin
    # (success leaves the pinned pair untouched — only the blind stamps stop), so the observed end
    # of blindness tracks the real one at take-path-cycle granularity.
    if [[ "$VOTE_LIVENESS_VERIFY" == "true" && ( -z "$_liveness_first_vote" || ${_last_blind_end:-0} -gt 0 ) ]]; then
        # Known cost (verifier, slice 4): once any blind cycle is seen this probe runs EVERY
        # take-path cycle — in turbo ~1 getVoteAccounts/s against Tier-2, and a rate-limited tier's
        # 429s parse as blind (mild self-reinforcement, mitigated by the T3 fallback). Safety does
        # not need per-cycle granularity (the pinned pair's monotonicity covers unprobed stretches);
        # a probe throttle here is sanctioned future work — reduce load, never weaken the stamps.
        local s0 s0rest s0now
        # v0.7 (Block 6.3.1 fix round 2, S2 — N-is-all over the take cycle's external reads): with two DISTINCT
        # tiers this probe reads them one at a time, an own-head sample between a TIER2 failure and TIER3 — the
        # fence's split (staked_is_actively_voting), the same reads, order and labels as one two-tier call — and
        # a sample BEFORE it: armed, the watchdog-elapsed evaluation's external reads precede this probe in the
        # cycle with no sample after them (test_own_view (7g), the census).
        _own_head_sample   # v0.7 (Block 6.3.1 fix round 2, S2): before the probe's first read (attempt_takeover's S2 note)
        if [[ -n "$TIER2_RPC" && -n "$TIER3_RPC" && "$TIER2_RPC" != "$TIER3_RPC" ]]; then
            s0=$(TIER3_RPC="" get_staked_liveness_sample) || { _own_head_sample; s0=$(TIER2_RPC="" get_staked_liveness_sample) || s0=""; }
        else
            s0=$(get_staked_liveness_sample) || s0=""
        fi
        # v0.7 (Block 6.3 fix round, M2 — F2): every stamp below is POST-read — the blind stamp, the
        # observed-span start AND the pair pin's _liveness_first_ts. `now` (the function top) precedes
        # this read by the starvation page, the lockout and the read itself, so it would date the
        # observation EARLY and over-count every span measured from it (the silence clock; the pair's
        # interval — see staked_is_actively_voting's M2 note). Post-read can only move them LATER.
        s0now=$(mono_now)
        s0rest="${s0#* }"
        if [[ -z "$s0" ]] || ! _canon_uint "${s0%% *}" || ! _canon_uint "${s0rest%% *}"; then   # M4: the ONE validator at the pin
            _note_blind_cycle "$s0now"   # v0.7 (B3 s4 / S-3): no provider yielded a sample — blind cycle
        else
            _note_observation "$s0now"   # v0.7 (B3 s4 rework): a successful sample with the pair already pinned must still note the observation (the episodic span floor measures from it)
            if [[ -z "$_liveness_first_vote" ]]; then
                # v0.7 (Block 3, slice 2 / AUDIT-5 A2): the sample is "<lastVote> <ref> <tier>"; $()
                # ran the sampler in a subshell, so re-derive _liveness_sample_provider from the
                # third (last) field and PIN the pair to that vantage alongside the vote/tip capture (a
                # two-field sample — old mocks/consumers — yields an empty label).
                _liveness_first_vote="${s0%% *}"; _liveness_first_tip="${s0rest%% *}"; _liveness_first_ts="$s0now"
                _liveness_sample_provider=""; [[ "$s0rest" == *" "* ]] && _liveness_sample_provider="${s0rest##* }"
                _liveness_first_provider="$_liveness_sample_provider"
                log_info "[liveness prefetch] first sample lastVote=${_liveness_first_vote} tip=${_liveness_first_tip} provider=${_liveness_first_provider:-unknown}"
            fi
        fi
    fi
    # v0.6.7 (N3): anchor the takeover delay to the LATER of first-delinquent and last-seen-voting.
    # While a holder is delinquent BUT still voting, the liveness fence below records
    # LAST_LIVENESS_ACTIVE_TIME; measuring elapsed from max(FIRST_DELINQUENT_TIME, that) makes the
    # FULL delay re-elapse from the holder's last observed vote, so PRIMARY always gets its complete
    # self-fence window from the moment it actually goes silent (no cross-node double-stake overlap).
    # bash has no ternary → compute the max with an if. (Normal failover is unchanged: when the holder
    # is already silent before STANDBY checks, liveness never returns active, LAST_LIVENESS_ACTIVE_TIME
    # stays 0, and this falls back to FIRST_DELINQUENT_TIME exactly as v0.6.6.)
    takeover_anchor=$FIRST_DELINQUENT_TIME
    if [[ $LAST_LIVENESS_ACTIVE_TIME -gt $takeover_anchor ]]; then
        takeover_anchor=$LAST_LIVENESS_ACTIVE_TIME
    fi
    # v0.7 (Block 3, slice 4 / AUDIT-5 S-3): third anchor input — the END of the last observed
    # BLIND cycle. INVARIANT(blindness-is-life): time we could not observe the holder counts as if
    # the holder was voting; the countdown only counts OBSERVED silence. Both externals down across
    # the delay used to leave this anchor untouched: on recovery the pair rendered FROZEN just one
    # VOTE_LIVENESS_MIN_INTERVAL after the first post-recovery sample and the take fired ~15s after
    # the holder's last (unobservable) vote — the 60s liveness window collapsed to ~15s (measured).
    # This restarts the N3 ANCHOR, not merely the sample pair; blindness that began BEFORE the
    # first sample is the same rule with zero prior observations — the FULL countdown starts over
    # from the end of blindness. Never touched by a mere delay cycle (no observation attempted —
    # see _note_blind_cycle), so a blindness-free episode is byte-identical to the parent.
    if [[ ${_last_blind_end:-0} -gt $takeover_anchor ]]; then
        takeover_anchor=$_last_blind_end
    fi
    # v0.7 (Block 6.3.1, D2): fourth anchor input — the last OWN-BANK "holder voting" observation of this
    # episode ([own-view] _own_bank_active_time: a LOCAL not-delinquent cycle inside the open episode, or a
    # VOTING veto). The own bank is the one stream no TIER2/TIER3 intermediary can splice, so what it shows
    # restarts the countdown on its own — kept apart from LAST_LIVENESS_ACTIVE_TIME (the TIER2/TIER3 fence's
    # re-anchor) so logs and tests can attribute which stream re-anchored. 0 (none this episode) never moves
    # the anchor: an episode whose own bank never showed the holder current is exactly the pre-6.3.1 path.
    if [[ ${_own_bank_active_time:-0} -gt $takeover_anchor ]]; then
        takeover_anchor=$_own_bank_active_time
    fi
    elapsed_since_first=$(( now - takeover_anchor ))
    w_count=$(window_count)

    # v0.6.0: cooldown gate — after any takeover attempt (especially a FAILED one) don't retry or
    # re-alert every cycle. Without this a failed takeover loops every 1s in turbo → alert storm.
    if [[ $LAST_TAKEOVER_TIME -gt 0 && $(( now - LAST_TAKEOVER_TIME )) -lt $TAKEOVER_COOLDOWN ]]; then
        _gate_msg="Takeover cooldown: $(( TAKEOVER_COOLDOWN - (now - LAST_TAKEOVER_TIME) ))s remaining since last attempt"
        # v0.7 (B7.5): the lockout line's rule, with its own stamp - this line was a WARN on EVERY cycle (1 s in turbo) for the whole cooldown
        if [[ ${_last_cooldown_log:-0} -eq 0 || $(( now - _last_cooldown_log )) -ge 60 ]]; then
            log_warn "$_gate_msg"
            _last_cooldown_log=$now
        else
            log_info "$_gate_msg"
        fi
        return 1
    fi

    # Gate 1: already checked by caller (window_triggered)

    # Pre-fetch the fence inputs during the delay (gossip hint + vote-liveness first sample)
    if [[ $elapsed_since_first -lt $TAKEOVER_DELAY ]]; then
        remaining=$(( TAKEOVER_DELAY - elapsed_since_first ))
        log_info "Takeover delay: ${remaining}s remaining (pre-fetching fence inputs...)"
        if [[ "$_gossip_prefetched" != "true" && "$GOSSIP_VERIFY" == "true" ]]; then
            _gossip_result=""
            for rpc in "$TIER2_RPC" "$TIER3_RPC"; do
                [[ -z "$rpc" ]] && continue
                _own_head_sample   # v0.7 (Block 6.3.1 fix round 2, S2): before each external read (a fast-path cycle takes)
                cluster_info=$(curl -s -m 5 "$rpc" -X POST \
                    -H "Content-Type: application/json" \
                    -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null)
                _gpf_rc=$?
                _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above) — post-op placement covers EVERY exit (hit break-out, final loop exit); no-op outside the armed unit
                [[ $_gpf_rc -eq 0 ]] || continue
                staked_ep=$(echo "$cluster_info" | jq -r \
                    --arg pubkey "$STAKED_PUBKEY" \
                    '.result[]? | select(.pubkey == $pubkey) | .gossip // empty' 2>/dev/null | head -1)
                if [[ -n "$staked_ep" ]]; then
                    _gossip_result="$staked_ep"
                    break
                fi
            done
            _gossip_prefetched=true
            [[ -z "$_gossip_result" ]] && log_info "[gossip prefetch] Staked NOT in gossip" \
                || log_info "[gossip prefetch] Staked on $_gossip_result"
        fi
        _prewarm_voter_add   # v0.7 (Block 5.2, №8): default-off pre-warm — ONE bounded attempt per episode, inside the delay window only
        # v0.6.2 (C1/C2) → v0.7 (Block 3, slice 4 / AUDIT-5 A9a): the vote-liveness FIRST-sample
        # capture that lived here moved ABOVE the anchor computation, so it runs on EVERY take-path
        # cycle (a late-triggering episode skips this delay branch entirely and still must pin).
        # v0.6.8 (Option A): fast-path early-exit. If we POSITIVELY observe the holder relinquished (its
        # KNOWN unstaked identity freshly advertised on >=2 vantage points — peer_has_relinquished, A2/A4/A6)
        # AND we are past THIS node's stagger floor (A3), SKIP the remaining timer and fall through to the
        # authoritative gates below. The flip skips ONLY the timer — Gate 2 (external-confirm delinquent) and
        # Gate 3 (vote-liveness==frozen) STILL run, so A1 (take iff liveness frozen) and A5 (fresh live
        # re-sample) are enforced by construction. No flip (or off) ⇒ the exact v0.6.7 wait (pure OR fallback).
        # v0.7 (Block 6.3.1 fix round 1 — the panel's L4): the flip skips FIRST_DELINQUENT's timer (and the other
        # external anchor inputs', which the gates below re-read), NEVER D2's: while the own bank's last
        # "holder voting" observation (_own_bank_active_time) is younger than TAKEOVER_DELAY, no skip. The own
        # bank is the one stream no TIER2/TIER3 intermediary can splice, and a corroborated flip is forgeable on
        # shared vantages (MEASURED by the panel: a forged flip took 7 s after the last own-bank voting cycle;
        # now t119 = that cycle + TAKEOVER_DELAY, the D2 guarantee). VETO-ONLY; zero cost on the fast path's
        # own scenario — a holder the own bank never saw voting this episode leaves the stamp at 0.
        local _fp_d2_left=0
        [[ ${_own_bank_active_time:-0} -gt 0 ]] && _fp_d2_left=$(( TAKEOVER_DELAY - (now - _own_bank_active_time) ))
        if [[ "$WITNESS_FASTPATH" == "true" && -z "$_fastpath_disabled" ]] && [[ $_fp_d2_left -le 0 ]] && [[ $elapsed_since_first -ge $_fastpath_stagger_floor ]] && peer_has_relinquished; then
            log_warn "[fast-path] holder relinquished (positive unstaked-identity flip, corroborated) — past the ${_fastpath_stagger_floor}s stagger floor; skipping ${remaining}s remaining delay; proceeding to authoritative external-confirm + liveness gates"
        else
            [[ "$WITNESS_FASTPATH" == "true" && $_fp_d2_left -gt 0 ]] && log_info "[fast-path] not skipping: this node's own bank showed the holder voting $(( now - _own_bank_active_time ))s ago (< TAKEOVER_DELAY ${TAKEOVER_DELAY}s — D2: a flip never skips that timer)"
            return 1  # delay not passed yet (no corroborated flip) → keep waiting (v0.6.7 behavior)
        fi
    fi

    # Gate 2: Delay passed → confirm via external RPCs.
    # v0.6.1 (F2): throttle re-confirm so a both-RPC-down "hold" state does not curl
    # T2+T3 every 1s in turbo. The throttle is armed ONLY by a could-not-confirm (r==2)
    # result below — a confirmed-but-waiting-on-gossip state (r==0) is NOT throttled, so it
    # keeps re-checking gossip every cycle (don't lag PRIMARY dropping from gossip).
    if [[ $_last_confirm_attempt -gt 0 && $(( now - _last_confirm_attempt )) -lt $EXTERNAL_CONFIRM_THROTTLE ]]; then
        log_info "External confirm throttled ($(( EXTERNAL_CONFIRM_THROTTLE - (now - _last_confirm_attempt) ))s) — holding window (${w_count}/${DELINQUENCY_WINDOW_SIZE})"
        return 1
    fi

    # v0.7 (Block 6.3.1 fix round 1, R3 — the panel's AV-3): an own-head sample BEFORE each slow external
    # read of the take cycle. The [own-view] veto takes the OLDEST sample within OWN_HEAD_H as its baseline,
    # so the samples must not be further apart than the baseline is meant to be old: one per cycle left a
    # slow-tier take cycle (TIER2 answering in >= 5 s) with only the pre-take sample in the window, 5-10 s
    # old, and a healthy confirmed-head hold that long vetoed a dead holder's take (+85..+93 s, MEASURED by
    # the panel); with TIER2 down and TIER3 >= 7 s late (>= 5 s with every LOCAL read at 1 s) no sample was in
    # the window at all — every veto blind, the take never landed.
    # S2 NOTE — v0.7 (Block 6.3.1 fix round 2, S2 — the delta panel's DAV-1/CK-2/DAV-2): round 1 left the
    # gossip advisory's two getClusterNodes reads (curl -m 15 each) unbracketed — one sample before the pair —
    # so with TIER2's advisory read at its bound every earlier sample left the window and every veto was
    # BLIND: a dead holder never taken (MEASURED: page t374; the wizard preset t330). N-is-all over EVERY
    # external read between a take cycle's own sample and the veto — each is preceded by a sample, and a
    # two-tier read is split with a sample between the tiers (in cycle order; test_own_view (7g) is the census):
    #   the main loop: the cycle's own sample, then — armed — the watchdog-elapsed evaluation (_elapsed_step:
    #     split, a sample between the tiers);
    #   here: the liveness probe (while the pair is unpinned or after a blind cycle: a sample before it, and
    #     split); the delay's prefetch (a fast-path cycle takes): the gossip prefetch's getClusterNodes (a
    #     sample before each), peer_has_relinquished's getClusterNodes (a sample before each);
    #   Gate 2: the sample below, then confirm_delinquency_external — TIER2's payload, its MAX_DELINQUENT_SLOTS
    #     reference and its latency re-read (tier2_check_delinquency: a sample between each), a sample between
    #     a TIER2 failure and TIER3;
    #   the gossip advisory: check_primary_dropped_identity (a sample before EACH tier's read);
    #   the fence: a sample before it, staked_is_actively_voting split (a sample between a TIER2 failure and
    #     TIER3);
    #   take_staked_identity: the pre-take sample, then the fresh re-check (INSIDE the span: the one sequential
    #     sampler call — TIER2, TIER3 only on its failure; no sample in it, fix round 3), then the veto.
    # Every sample precedes the fence's verdict or is the pre-take sample, so none joins the acceptance →
    # mutation span PROOF_MAX_AGE counts ([proof-gate]). Each is one LOCAL getSlot{confirmed} (curl -m 2) +
    # its pet. VETO-ONLY: a sample can only give the veto a baseline, never a take. What samples cannot do:
    # split ONE long read — an advisory read of ~15 s followed by prompt fence and re-check reads still
    # leaves a 2–6 s baseline, and so does the confirm's TIER3 read, bounded at 15 s too (4–8 s at 12–14 s —
    # fix round 3, the delta panel 2's CKB-2), and the TIER2-unreachable page when both its sends run to their
    # -m 10 bounds (the NAMED residuals — the [own-view] derivation above has the measured ages; the reviewer's
    # options: bound the advisory like the prefetch (-m 5; it gates nothing — its verdict only picks a log
    # line), skip it on a slow cycle, or move it out of the take cycle; the confirm's TIER3 read at 10 s like
    # the liveness sampler's) — nor sit inside the re-check (the span): TIER2's time to failure (its timeout, or an
    # unusable answer that arrives late) then TIER3 past 16 s with both LOCAL reads (after the timeout TIER3 at
    # 7 s or later; 5 s with every LOCAL read at 1 s — the pre-take sample's and the veto's LOCAL reads are inside
    # the baseline's age too) starves every take, and on a real host one second less is vetoed BLIND at some
    # phases (the stamps are whole seconds; docs/SAFETY.md residual 7).
    _own_head_sample
    confirm_delinquency_external
    local confirm_result=$?

    # v0.6.1 (F2): three-valued result.
    #   1 = externals say NOT delinquent → real false positive → reset the window
    #   2 = could not confirm            → HOLD: keep window/turbo, arm throttle, retry
    #   0 = confirmed                    → fall through to the gossip gate (NOT throttled)
    if [[ $confirm_result -eq 1 ]]; then
        log_warn "External RPC says NOT delinquent — false positive, resetting window"
        window_reset
        return 1
    elif [[ $confirm_result -eq 2 ]]; then
        _last_confirm_attempt=$now   # arm throttle only for the both-RPC-down HOLD
        _note_blind_cycle "$(mono_now)"   # v0.7 (B3 s4 / S-3): cannot confirm = no usable observation — blind cycle, the countdown re-anchors (INVARIANT(blindness-is-life)); M2: stamped when the failed confirm RETURNED (the end of this blindness), not at the function top
        log_info "External RPC could not confirm — holding window (${w_count}/${DELINQUENCY_WINDOW_SIZE}), will retry"
        return 1
    fi

    # Gate 3: split-brain fence.
    # v0.6.3 (Block 1): vote-liveness is the SINGLE AUTHORITATIVE gate. A STAKED pubkey's gossip
    # ContactInfo persists in CRDS for ~48h (epoch-length timeout), so a stale "dropped-but-present"
    # entry is indistinguishable from a live holder via getClusterNodes — gossip therefore MUST NOT
    # block a takeover that liveness has already cleared (it could otherwise stall a legitimate
    # takeover for hours). Takeover proceeds iff external-confirm==delinquent AND vote-liveness==
    # frozen(1). "voting"(0) and "cannot determine"(2) both BLOCK (invariant 3, fail closed).
    # v0.5.9: the prefetch is a HINT only — liveness re-samples live here before taking.
    local fence_reason=""

    # (a) Gossip is ADVISORY only — it logs where the staked pubkey is seen / a self-match, and may
    #     corroborate, but its verdict NO LONGER gates takeover (a ~48h-stale entry must not block).
    if [[ "$GOSSIP_VERIFY" == "true" ]]; then
        _gossip_prefetched=false   # consume the prefetch hint; re-check live for the log line
        if check_primary_dropped_identity; then
            log_info "[fence] gossip advisory: no non-self staked holder seen (corroborates liveness)"
        else
            log_info "[fence] gossip advisory: staked still present in gossip (possibly a ~48h-stale CRDS entry) — NOT blocking; vote-liveness is authoritative"
        fi
    fi

    # (b) Vote-liveness — the authoritative, REQUIRED fence (all roles).
    if [[ "$VOTE_LIVENESS_VERIFY" == "true" ]]; then
        _own_head_sample   # v0.7 (Block 6.3.1 fix round 1, R3): before the fence's external read (see the R3 note above the confirm)
        staked_is_actively_voting; local liveness=$?
        # ── v0.7 (Block 3, slice 4) hunk (RATIFIED, 2026-08-17) — observation-span floor: a
        # FROZEN verdict resting on < VOTE_LIVENESS_MIN_SPAN seconds of the EPISODE's observed
        # span is demoted to "cannot determine yet" (see _liveness_span_short). Strict no-op on
        # the normal live-tested path (span ≈ 51s at the take) and after any blindness; only
        # late-observation episodes wait. Revert = delete this hunk (one line + comment).
        if [[ $liveness -eq 1 ]] && _liveness_span_short; then liveness=2; fi
        # ── end slice-4 floor hunk ──
        if [[ $liveness -eq 0 ]]; then
            fence_reason="staked identity is actively voting"
            # v0.6.7 (N3): holder is STILL voting → re-anchor the takeover delay to now, so the full
            # delay must re-elapse from this observation before STANDBY may take (see attempt_takeover
            # head). Only set on an "active" verdict — "frozen"/"cannot determine" must NOT push the
            # anchor, or the takeover could never fire.
            LAST_LIVENESS_ACTIVE_TIME=$(mono_now)
        elif [[ $liveness -eq 2 ]]; then
            fence_reason="cannot determine vote-liveness yet"
        fi
    elif [[ "${ALLOW_UNFENCED_TAKEOVER:-false}" == "true" ]]; then
        # Dangerous, explicit operator override (startup also warns). No authoritative fence at all.
        log_warn "[fence] ⚠️ vote-liveness DISABLED and ALLOW_UNFENCED_TAKEOVER=true — UNFENCED takeover (operator override; retained path: v0.7 withholds every take)"
    else
        # Required but disabled and no override → cannot determine → BLOCK (invariant 3). The daemon
        # normally refuses to start in this state (startup_checks); this is the belt-and-suspenders.
        fence_reason="vote-liveness required but VOTE_LIVENESS_VERIFY!=true (set ALLOW_UNFENCED_TAKEOVER=true to override)"
    fi

    if [[ -n "$fence_reason" ]]; then
        if [[ -z "$_takeover_alert_sent" ]]; then
            alert_warn "⚠️ Delinquent but fence not clear: ${fence_reason}. Waiting..."
            _takeover_alert_sent=1
        fi
        log_info "Fence not clear (${fence_reason}) — waiting"
        return 1
    fi

    # ALL GATES PASSED → TAKE OVER!
    tier_summary="T1:health✅ LOCAL:delinq✅(${w_count}/${DELINQUENCY_WINDOW_SIZE}) EXTERN:confirm✅"
    [[ "$GOSSIP_VERIFY" == "true" ]] && tier_summary+=" gossip:advisory"
    if [[ "$VOTE_LIVENESS_VERIFY" == "true" ]]; then tier_summary+=" liveness:frozen✅"; else tier_summary+=" liveness:OFF⚠️"; fi
    [[ "$_turbo_mode" == "true" ]] && tier_summary+=" ⚡turbo"

    # v0.7 (Block 3, slice 5 / A8): the pre-take `alert_info "🔍 Takeover: $tier_summary"` that
    # stood here is DELETED — a network call between the verdict and the mutation was exactly the
    # act-then-alert half the reviewer pre-registered against. The tier summary is NOT lost: it
    # travels verbatim inside `reason` ("Delinquent ${elapsed_since_first}s ($tier_summary)") into
    # the TOOK STAKED ✅ / WOULD TAKE / TAKEOVER FAILED alert.
    # ACCEPTED TRADEOFF (reviewer, 2026-08-18), a tradeoff and not a free win: the FIRST page about
    # a take now follows the mutation — a process death in the fraction of a second between them
    # leaves the take recorded only in the local log, unsent. Accepted because the alternative held
    # ~10s of blocking network BEFORE a safety-critical mutation on a proof already ~20s stale, and
    # a dead monitor is covered by the dead-man's switch.
    take_staked_identity "Delinquent ${elapsed_since_first}s ($tier_summary)" || true
    return 0
}

# --- Tier 2: ALCHEMY delinquency detection ---
# Returns: 0 = delinquent, 1 = not delinquent, 2 = unreachable

tier2_check_delinquency() {
    STAT_TIER2_CHECKS=$((STAT_TIER2_CHECKS + 1))

    # Adaptive timeout: 5s in turbo mode (network already confirmed), 15s normal
    local curl_timeout=15
    [[ "$_turbo_mode" == "true" ]] && curl_timeout=5

    local vote_result _t2_rc
    vote_result=$(curl -s -m "$curl_timeout" "$TIER2_RPC" -X POST \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getVoteAccounts","params":[{"commitment":"finalized"}]}' 2>/dev/null)
    _t2_rc=$?
    _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B2): bounded op completed (rc captured above — the pet must not clobber $?); fires on the UNREACHABLE path too — a completed 15 s curl timeout is a completed op — no-op outside the armed unit

    if [[ $_t2_rc -ne 0 || -z "$vote_result" ]]; then
        log_warn "[TIER2] Alchemy unreachable"
        return 2
    fi
    echo "$vote_result" | jq -e '.result' &>/dev/null || { log_warn "[TIER2] Invalid response"; return 2; }

    # Check delinquent by votePubkey
    local is_delinquent
    is_delinquent=$(echo "$vote_result" | jq -r \
        --arg vote "$VOTE_PUBKEY" \
        '.result.delinquent[]? | select(.votePubkey == $vote) | .votePubkey // empty' 2>/dev/null)

    if [[ -n "$is_delinquent" ]]; then
        log_info "[TIER2] Vote account $VOTE_PUBKEY DELINQUENT"
        return 0
    fi

    # Check by nodePubkey as fallback
    is_delinquent=$(echo "$vote_result" | jq -r \
        --arg pubkey "$STAKED_PUBKEY" \
        '.result.delinquent[]? | select(.nodePubkey == $pubkey) | .nodePubkey // empty' 2>/dev/null)

    if [[ -n "$is_delinquent" ]]; then
        log_info "[TIER2] Node $STAKED_PUBKEY DELINQUENT"
        return 0
    fi

    # Optional: custom latency threshold
    if [[ $MAX_DELINQUENT_SLOTS -gt 0 ]]; then
        local current_slot last_vote
        _own_head_sample   # v0.7 (Block 6.3.1 fix round 2, S2): between the payload and the reference — two external reads (attempt_takeover's S2 note)
        current_slot=$(curl -s -m "$curl_timeout" "$TIER2_RPC" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null \
            | jq -r '.result // empty' 2>/dev/null)
        _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit

        last_vote=$(echo "$vote_result" | jq -r \
            --arg vote "$VOTE_PUBKEY" \
            '(.result.current + .result.delinquent)[] | select(.votePubkey == $vote) | .lastVote // empty' 2>/dev/null)

        if _canon_uint "$current_slot" && _canon_uint "$last_vote"; then   # M4: the ONE validator — a hostile TIER2 string ("0009999") skips the latency check instead of aborting the main loop
            local latency=$(( current_slot - last_vote ))
            if [[ $latency -gt $MAX_DELINQUENT_SLOTS ]]; then
                # v0.7 (Block 6.3 fix round 2, R2 census — FX-1's pattern on the spare's take path): the
                # reference above was read AFTER the payload, so the payload's pet and the reference's own
                # read sat between the two answers and pushed a current holder toward "delinquent" — here
                # the external CONFIRMATION of a take (MEASURED: '[TIER2] Latency 25 > 15' for a holder
                # voting every slot, a 3 s reference + a 7 s pet). So a delinquent-by-latency verdict is
                # RE-READ: the holder's lastVote is read again AFTER the reference (its own op, its own
                # pet) and only that re-read can confirm — any gap now makes the holder look MORE current
                # (fail toward NOT taking). Every other path (unreachable, invalid, listed, current) keeps
                # its op sequence exactly: moving the reference AHEAD of the payload here (local_check_
                # delinquency's shape) put a second curl timeout on the TIER2-down path and re-phased the
                # confirm cadence into a SOONER take (MEASURED, 6.3 fix round 2: MAX_DELINQUENT_SLOTS=15,
                # TIER2 down, a take at t202 where the pre-fix tree took at t213). A re-read that fails,
                # or does not name the vote account canonically, skips the latency check (NOT delinquent
                # — M4's rule for an unusable reference: fail toward NOT taking). Negative = current.
                local _t2_again _t2_rc2 last_vote2=""
                _own_head_sample   # v0.7 (Block 6.3.1 fix round 2, S2): between the reference and the re-read (a later re-read only makes the holder look MORE current)
                _t2_again=$(curl -s -m "$curl_timeout" "$TIER2_RPC" -X POST \
                    -H "Content-Type: application/json" \
                    -d '{"jsonrpc":"2.0","id":1,"method":"getVoteAccounts","params":[{"commitment":"finalized"}]}' 2>/dev/null)
                _t2_rc2=$?
                _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above) — no-op outside the armed unit
                if [[ $_t2_rc2 -eq 0 && -n "$_t2_again" ]]; then
                    last_vote2=$(echo "$_t2_again" | jq -r \
                        --arg vote "$VOTE_PUBKEY" \
                        '(.result.current + .result.delinquent)[] | select(.votePubkey == $vote) | .lastVote // empty' 2>/dev/null)
                fi
                if _canon_uint "$last_vote2"; then
                    latency=$(( current_slot - last_vote2 ))   # both canonical: no overflow
                    if [[ $latency -gt $MAX_DELINQUENT_SLOTS ]]; then
                        log_info "[TIER2] Latency $latency > $MAX_DELINQUENT_SLOTS — treating as delinquent (lastVote re-read after the reference)"
                        return 0
                    fi
                else
                    log_warn "[TIER2] Latency $latency > $MAX_DELINQUENT_SLOTS against a reference read after the payload, and the re-read that must confirm it is unusable — latency check skipped"
                fi
            fi
        fi
    fi

    log_info "[TIER2] NOT delinquent"
    return 1
}

# --- Tier 3: PUBLIC RPC confirmation + gossip verify ---
# Returns: 0 = confirmed delinquent, 1 = not delinquent, 2 = unreachable

tier3_confirm_delinquency() {
    STAT_TIER3_CHECKS=$((STAT_TIER3_CHECKS + 1))

    local vote_result _t3_rc
    vote_result=$(curl -s -m 15 "$TIER3_RPC" -X POST \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getVoteAccounts","params":[{"commitment":"finalized"}]}' 2>/dev/null)
    _t3_rc=$?
    _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B2): bounded op completed (rc captured above — the pet must not clobber $?); fires on the UNREACHABLE path too — a completed 15 s curl timeout is a completed op — no-op outside the armed unit

    if [[ $_t3_rc -ne 0 || -z "$vote_result" ]]; then
        log_warn "[TIER3] Public RPC unreachable"
        return 2
    fi
    # v0.6.1 (F1): validate .result like Tier 2 / LOCAL do. An HTTP-200 error body
    # (public-RPC 429, HTML, Cloudflare 1020) has no .result; without this guard it
    # was read as "NOT delinquent" (return 1) instead of "unreachable/ambiguous" (2).
    echo "$vote_result" | jq -e '.result' &>/dev/null || { log_warn "[TIER3] invalid response"; return 2; }

    local is_delinquent
    is_delinquent=$(echo "$vote_result" | jq -r \
        --arg vote "$VOTE_PUBKEY" \
        '.result.delinquent[]? | select(.votePubkey == $vote) | .votePubkey // empty' 2>/dev/null)

    if [[ -z "$is_delinquent" ]]; then
        # Also check by nodePubkey
        is_delinquent=$(echo "$vote_result" | jq -r \
            --arg pubkey "$STAKED_PUBKEY" \
            '.result.delinquent[]? | select(.nodePubkey == $pubkey) | .nodePubkey // empty' 2>/dev/null)
    fi

    if [[ -n "$is_delinquent" ]]; then
        log_info "[TIER3] Confirmed DELINQUENT"
        return 0
    fi

    log_info "[TIER3] NOT delinquent"
    return 1
}

# --- Gossip verification (uses Tier 2 or 3) ---
# v0.5.9: SEMANTICS FIXED (was inverted, could cause split-brain)
# v0.6.2 (C3/F3): compare the FULL ip:port endpoint, and only a GENUINE self match
# (the staked identity advertised on our OWN unstaked endpoint, i.e. a stale entry from
# when we held it) is treated as "us/safe". A staked endpoint on any OTHER endpoint —
# including a different node that happens to share our public IP on a different port —
# is a present holder → BLOCK. This is STANDBY defense-in-depth; the authoritative
# split-brain fence is now the vote-liveness check (staked_is_actively_voting).
# Returns: 0 = gossip clear (no non-self holder)   1 = a holder is present / cannot verify
#
# Note: with GOSSIP_VERIFY=false (e.g. BACKUP) this returns 0 (gossip skipped); the caller
# still gates on external confirmation, TAKEOVER_DELAY, and vote-liveness.

check_primary_dropped_identity() {
    [[ "$GOSSIP_VERIFY" != "true" ]] && { log_info "Gossip verify disabled — treating as safe"; return 0; }

    local any_rpc_responded=false

    for rpc in "$TIER2_RPC" "$TIER3_RPC"; do
        [[ -z "$rpc" ]] && continue
        local cluster_info _cpd_rc
        _own_head_sample   # v0.7 (Block 6.3.1 fix round 2, S2 — the delta panel's DAV-1/CK-2): before EACH advisory read, TIER3's too (attempt_takeover's S2 note)
        cluster_info=$(curl -s -m 15 "$rpc" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null)
        _cpd_rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above) — post-op placement covers EVERY exit (holder-present return, parse-continue, final loop exit); no-op outside the armed unit
        [[ $_cpd_rc -eq 0 ]] || continue
        echo "$cluster_info" | jq -e '.result' &>/dev/null || continue
        any_rpc_responded=true

        # Full ip:port endpoint (v0.6.2 C3: no cut -d: -f1 — port matters).
        local staked_gossip_ep
        staked_gossip_ep=$(echo "$cluster_info" | jq -r \
            --arg pubkey "$STAKED_PUBKEY" \
            '.result[]? | select(.pubkey == $pubkey) | .gossip // empty' 2>/dev/null | head -1)

        if [[ -z "$staked_gossip_ep" ]]; then
            log_info "[gossip via $rpc] Staked identity NOT in gossip — holder dropped it"
            continue
        fi

        # Staked IS in gossip — is it on OUR OWN endpoint (a stale entry from when WE held it)?
        local our_gossip_ep
        our_gossip_ep=$(echo "$cluster_info" | jq -r \
            --arg pubkey "$UNSTAKED_PUBKEY" \
            '.result[]? | select(.pubkey == $pubkey) | .gossip // empty' 2>/dev/null | head -1)

        if [[ -n "$our_gossip_ep" && "$staked_gossip_ep" == "$our_gossip_ep" ]]; then
            log_info "[gossip via $rpc] Staked endpoint = our own ($staked_gossip_ep) — stale self entry"
            continue
        fi

        # Non-self endpoint → a holder advertises the staked identity → BLOCK.
        log_warn "[gossip via $rpc] Staked on non-self endpoint $staked_gossip_ep — holder present, DON'T take"
        return 1
    done

    if [[ "$any_rpc_responded" != "true" ]]; then
        # All RPCs unreachable — cannot verify, fail-safe to BLOCK
        log_warn "[gossip] All external RPCs unreachable — cannot verify, BLOCKING takeover"
        return 1
    fi

    log_info "[gossip] No RPC showed a non-self staked holder — gossip clear"
    return 0
}

# --- Vote-liveness fence (v0.6.2 C1/N4) ---
# The topology-independent anti-double-sign signal: is the staked vote account producing
# votes right now? It does not care which IP/port holds the identity or how many servers
# exist — only whether SOMEONE is voting it. This is what actually prevents double-sign.

# Echo "<lastVote> <ref> <tier>" for the staked vote account AND a cluster-wide freshness reference,
# BOTH read from the SAME getVoteAccounts payload, via external RPC (Tier2 → Tier3), plus the tier
# label ("T2"/"T3") of the provider that answered (v0.7 Block 3 slice 2 — see below). Empty output
# + nonzero return when no external RPC can answer. Fields 1–2 are unchanged from v0.6.3, so
# two-field consumers keep working.
#
# v0.6.3 (Block 1):
#   - Sample at commitment=processed (research Q6/e): fresher and less bursty than the default
#     finalized commitment, which lags ~32+ slots and advances in bursts.
#   - The freshness reference is the cluster-wide MAX lastVote computed from the SAME payload (one
#     atomic bank snapshot), NOT a separate getSlot. This ties "is this RPC's view fresh?" to the
#     exact snapshot the staked lastVote came from: a stale/cached/lagging payload has a
#     non-advancing cluster-max, and (crucially) it cannot show a fresh cluster-max while the staked
#     lastVote is stale, because both come from one snapshot. A decoupled getSlot could be cached or
#     served by a different RPC than the vote read (cross-RPC fallthrough / asymmetric cache) and
#     mis-clear the fence (false-ALLOW). staked_is_actively_voting treats a non-advancing reference
#     across the interval as "RPC stalled/lagging → cannot determine → BLOCK".
# v0.7 (Block 6.3 fix round): both numbers pass the ONE canonical-integer validator (M4): a
# non-canonical lastVote/ref ("0009999", 2^64+N) makes that tier's answer unusable (the next tier is
# tried; none left → no sample, the blind path) — never arithmetic input downstream. (Fix round 2,
# R1: the fix round's fourth field — the answering read's own pre-read stamp — is gone again. It fed
# only M3's observed_at, which widened watchdog-elapsed's acceptance window by up to the T2 timeout,
# and it cost a stamp read per tier attempt on every host. The line is three fields, as in v0.7
# Block 3.)
get_staked_liveness_sample() {
    local rpc vote_result lv ref tier _gls_rc
    # v0.7 (Block 3, slice 2 / AUDIT-5 A2): label WHICH tier answered. A liveness pair is only
    # comparable same-vantage (a lagging fallback provider can collapse a live holder's advance to
    # ≤ EPSILON → false FROZEN), so the verdict logic must know when a pair mixed providers. The
    # label travels two ways: the global _liveness_sample_provider (set on every successful return)
    # and a THIRD (last) stdout field after "<lastVote> <ref>" — $() callers run this function in a
    # subshell, so they re-derive the global from that field.
    _liveness_sample_provider=""
    for rpc in "$TIER2_RPC" "$TIER3_RPC"; do
        [[ -z "$rpc" ]] && continue
        tier="T3"; [[ "$rpc" == "$TIER2_RPC" ]] && tier="T2"
        # v0.6.2 (C1): "Cache-Control: no-cache" defeats an HTTP/CDN cache in front of the RPC.
        vote_result=$(curl -s -m 10 "$rpc" -X POST \
            -H "Content-Type: application/json" -H "Cache-Control: no-cache" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getVoteAccounts","params":[{"commitment":"processed"}]}' 2>/dev/null)
        _gls_rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above) — post-op placement covers EVERY exit (success return, parse-continue, final loop exit); no-op outside the armed unit
        [[ $_gls_rc -eq 0 ]] || continue
        echo "$vote_result" | jq -e '.result' &>/dev/null || continue
        lv=$(echo "$vote_result" | jq -r \
            --arg vote "$VOTE_PUBKEY" \
            '(.result.current + .result.delinquent)[]? | select(.votePubkey == $vote) | .lastVote // empty' 2>/dev/null | head -1)
        _canon_uint "$lv" || continue   # M4: canonical or unusable — never octal/overflow arithmetic downstream
        # Cluster-wide freshness reference = MAX lastVote in the SAME payload (advances every slot).
        ref=$(echo "$vote_result" | jq -r \
            '[(.result.current + .result.delinquent)[]? | .lastVote] | map(numbers) | max // empty' 2>/dev/null)
        _canon_uint "$ref" || continue   # M4
        _liveness_sample_provider="$tier"
        printf '%s %s %s\n' "$lv" "$ref" "$tier"
        return 0
    done
    return 1
}

# Compare two lastVote samples separated by real time (>= VOTE_LIVENESS_MIN_INTERVAL).
# Returns: 0 = actively voting (advanced > epsilon)        → BLOCK takeover
#          1 = not voting (frozen across the interval)      → fence clear
#          2 = cannot determine (externals down / too soon / backwards / RPC tip stalled /
#              provider flip across the pair — re-pins, see below) → BLOCK
# The first sample is normally captured during the takeover delay (see attempt_takeover).
# Self-correcting: when advancement is seen the first sample is re-based to "now", so a holder
# that voted earlier and then died is detected as frozen after one MIN_INTERVAL rather than
# blocking forever.
staked_is_actively_voting() {
    local now2 now_a sample rest cur tip prov elapsed delta tip_delta
    now2=$(mono_now)   # v0.7 (Block 3): SAFETY clock — the authoritative fence's sample interval must not be steppable
    # v0.7 (Block 6.3.1 fix round 1, R3): with two DISTINCT tiers the sampler runs one tier at a time — TIER2,
    # and only if it yields nothing, an own-head sample ([own-view] _own_head_sample) and then TIER3: the same
    # reads in the same order with the same labels as one two-tier call, plus a LOCAL sample between them, so
    # a TIER2 timeout here is never a >10 s gap in the own-view veto's samples (the take path's R3 note in
    # attempt_takeover; the primary's recovery pass reaches this too).
    if [[ -n "$TIER2_RPC" && -n "$TIER3_RPC" && "$TIER2_RPC" != "$TIER3_RPC" ]]; then
        sample=$(TIER3_RPC="" get_staked_liveness_sample) || { _own_head_sample; sample=$(TIER2_RPC="" get_staked_liveness_sample) || sample=""; }
    else
        sample=$(get_staked_liveness_sample) || sample=""
    fi
    # v0.7 (Block 6.3 fix round, M2 — F2): the POST-read stamp. A clock that measures silence FROM an
    # observation must start no earlier than the instant that observation was ESTABLISHED: the server's
    # snapshot lies somewhere between the pre-read stamp and the answer's arrival, so a pre-read stamp
    # dates it up to the read's latency δ EARLY (one T2 curl -m 10 timeout + a 7 s pet + a slow T3
    # answer ≈ 27 s; a both-tiers-down cycle ≈ 34 s) and every span measured from it over-counts by δ —
    # the non-conservative direction (F2: watchdog-elapsed minted with true silence 86 s < W+B 90 s).
    # So every stamp that STARTS a span uses now_a: the observed-span start (_note_observation), the
    # VOTING re-pin, the blind stamp (the END of blindness is when the failed read returned) and the
    # pair's FIRST end (_liveness_first_ts at every capture/re-base — the same defect: the pair's
    # interval over-counted the true interval between the two snapshots by the first read's latency,
    # up to ~27 s against a VOTE_LIVENESS_MIN_INTERVAL of 10). now2 stays ONLY as the pair's SECOND end
    # (elapsed = now2 - _liveness_first_ts): that snapshot lies at or AFTER now2, so the pre-read stamp
    # is the conservative end there. Both changes can only move a verdict or a start LATER.
    now_a=$(mono_now)
    cur="${sample%% *}"; rest="${sample#* }"; tip="${rest%% *}"   # tip = cluster-wide max lastVote (freshness reference)
    # v0.7 (Block 3, slice 2 / AUDIT-5 A2): third field = the answering tier ("T2"/"T3"). $() ran
    # the sampler in a subshell, so re-derive _liveness_sample_provider here; a two-field sample
    # (old mocks/consumers) yields an empty label and every pin comparison below degrades to
    # always-equal (pre-pinning behavior).
    prov=""; [[ "$rest" == *" "* ]] && prov="${rest##* }"
    _liveness_sample_provider="$prov"
    if [[ -z "$sample" ]] || ! _canon_uint "$cur" || ! _canon_uint "$tip"; then   # M4: the ONE validator (the sampler already applies it; re-asserted at the arithmetic site)
        log_warn "[liveness] staked lastVote/reference unavailable (externals down) — cannot determine"
        _note_blind_cycle "$now_a"   # v0.7 (B3 s4 / S-3): blind cycle — INVARIANT(blindness-is-life) re-anchors the countdown; M2: stamped when the failed read RETURNED (the end of this blindness), not before it
        return 2
    fi
    _note_observation "$now_a"   # v0.7 (B3 s4 rework): successful observation — pin the episode's observed-span start (no-op once pinned; re-pins after blindness); M2: post-read stamp

    # First sample not captured yet → record lastVote + reference tip and wait for a real interval.
    if [[ -z "$_liveness_first_vote" ]]; then
        _liveness_first_vote="$cur"; _liveness_first_tip="$tip"; _liveness_first_ts="$now_a"
        _liveness_first_provider="$prov"   # v0.7 (Block 3, slice 2): pin the pair to this vantage
        log_info "[liveness] first sample lastVote=$cur tip=$tip provider=${prov:-unknown} — need a second sample (~${VOTE_LIVENESS_MIN_INTERVAL}s)"
        return 2
    fi

    elapsed=$(( now2 - _liveness_first_ts ))
    if [[ $elapsed -lt $VOTE_LIVENESS_MIN_INTERVAL ]]; then
        log_info "[liveness] only ${elapsed}s since first sample (<${VOTE_LIVENESS_MIN_INTERVAL}s) — waiting"
        return 2
    fi

    # v0.6.3 (Block 1): RPC-freshness guard. The cluster-wide reference (max lastVote from the SAME
    # payload as cur) MUST advance between the two samples; if it did not, the RPC's view is
    # stalled/cached/lagging and a "frozen" staked lastVote is meaningless (it could be a live holder
    # whose votes this stale view isn't reporting). Because cur and the reference come from one atomic
    # snapshot, a stale view cannot show a fresh reference with a stale cur. Fail closed: cannot
    # determine → BLOCK (never a false-frozen ALLOW). Re-base so the next interval is fresh.
    tip_delta=$(( tip - _liveness_first_tip ))
    if [[ $tip_delta -le 0 ]]; then
        log_warn "[liveness] cluster reference (max lastVote) did NOT advance (Δref=${tip_delta} in ${elapsed}s) — RPC view stale/lagging, cannot determine → BLOCK"
        # v0.7 (Block 3, slice 2 / AUDIT-5 A2): the re-base here is LOWER-ONLY for the vote baseline.
        # A provider flip can land on this path (a second vantage lagging ≥ the cluster's advance
        # reads ITS tip ≤ the pinned tip) while cur already carries a burst the old baseline
        # predates; adopting the higher cur would forget that burst — the same reopened-B2 hole the
        # provider re-pin's min rule closes below. Tip/clock/pin still re-base → next interval fresh.
        [[ $cur -lt $_liveness_first_vote ]] && _liveness_first_vote="$cur"
        _liveness_first_tip="$tip"; _liveness_first_ts="$now_a"; _liveness_first_provider="$prov"
        return 2
    fi

    delta=$(( cur - _liveness_first_vote ))
    if [[ $delta -gt $VOTE_LIVENESS_EPSILON ]]; then
        log_warn "[liveness] staked vote ADVANCED ${delta} slots in ${elapsed}s (tip +${tip_delta}) — holder is VOTING → BLOCK"
        _liveness_first_vote="$cur"; _liveness_first_tip="$tip"; _liveness_first_ts="$now_a"; _liveness_first_provider="$prov"   # re-base for the next interval (pin follows)
        _liveness_obs_since="$now_a"   # observed LIFE restarts the observed-silence span — the floor's claim becomes self-contained at ANY config (inert at defaults: the N3 re-anchor's DELAY 60 > floor 40); M2: the instant the answer CARRYING that life arrived, never before it
        return 0
    fi
    if [[ $delta -lt 0 ]]; then
        log_warn "[liveness] lastVote went backwards (Δ${delta}) — inconsistent RPC view, cannot determine"
        _liveness_first_vote="$cur"; _liveness_first_tip="$tip"; _liveness_first_ts="$now_a"; _liveness_first_provider="$prov"
        return 2
    fi

    # v0.7 (Block 3, slice 2 / AUDIT-5 A2): PROVIDER PIN — a FROZEN verdict is valid only when both
    # samples of the pair came from the SAME vantage. A lagging fallback provider can UNDERCOUNT the
    # holder's votes (fresh-T2 first sample, T3 second sample ~29 slots behind → a live holder's
    # advance collapses to ≤ EPSILON) but can never INVENT them — so ONLY the frozen path needs this
    # check; the ADVANCED verdict above stands on any provider mix (life signs are evaluated BEFORE
    # this comparison). On a mismatch: re-pin the pair to the CURRENT vantage — LOWER-ONLY vote
    # baseline (min(old, cur): a burst observed before the flip must stay remembered), tip baseline
    # := the current tip (provider-coherent freshness guard going forward), interval clock restarted
    # — and return "cannot determine". NOT a permanent block: the next same-provider pair renders a
    # verdict; worst case one extra VOTE_LIVENESS_MIN_INTERVAL per provider flip.
    if [[ "$prov" != "$_liveness_first_provider" ]]; then
        log_warn "[liveness] provider flipped ${_liveness_first_provider:-unknown}→${prov:-unknown} across the pair — frozen reading not comparable, cannot determine → BLOCK; re-pinning to ${prov:-unknown}"
        _ep_provider_flips=$((_ep_provider_flips + 1))   # v0.7 (B3 s4 rework): episode diagnostics (starvation page); the re-pin does NOT touch _liveness_obs_since
        [[ $cur -lt $_liveness_first_vote ]] && _liveness_first_vote="$cur"
        _liveness_first_tip="$tip"; _liveness_first_ts="$now_a"; _liveness_first_provider="$prov"
        return 2
    fi

    # v0.6.8 (B2): DOUBLE-SIGN-SAFETY INVARIANT — the FROZEN path deliberately does NOT re-base
    # _liveness_first_vote (only the ADVANCED/return-0 and backwards/return-2 paths above do). The first
    # sample stays PINNED for the whole episode, so `delta` is measured against the episode start
    # over an ever-growing window: ANY vote burst that lifts the holder's lastVote > EPSILON above that pin
    # — at any point in the delay — trips return 0 (VOTING → BLOCK) and re-anchors the countdown. This is
    # exactly what protects against the intermittent/flapping "wedged-but-alive" holder (Audit-1 B7): only a
    # holder that lands ZERO qualifying votes for the ENTIRE delay reads frozen. DO NOT refactor this to
    # re-base on the frozen path — a sliding per-interval window would re-open that double-sign hole.
    # INVARIANT(baseline-rises-only-on-voting): the episode vote baseline may RISE only on a
    # VOTING verdict. Every other re-base — tip-guard, backwards, provider re-pin — may only LOWER
    # it (the min rule). That is the whole rule; "why min here" reads from this line, not from
    # commit history.
    # Why it is sound, structurally (a property, not a case list — it survives refactoring):
    #   1. A lower baseline can only INFLATE delta = cur - baseline, pushing every reading toward
    #      VOTING (block) and never toward FROZEN (allow).
    #   2. A min-rule baseline UNDER-approximates the same-vantage baseline, so measured delta >=
    #      true same-vantage delta — a FROZEN reading (delta <= EPSILON) therefore implies the
    #      holder is frozen on the pinned vantage a fortiori.
    #   3. A mixed-provider pair structurally cannot reach this FROZEN return at all: every earlier
    #      exit (tip-guard, VOTING, backwards, provider mismatch) precedes it.
    # Violating this — e.g. a re-pin that ADOPTS the current (higher) lastVote, or a high-water-mark
    # pin — forgets a pre-flip vote burst and re-opens the double-sign hole this block guards
    # (measured: take ~25s after the last observed vote).
    log_info "[liveness] staked vote frozen (Δ${delta} slots, tip +${tip_delta}, in ${elapsed}s) — holder not voting → clear"
    return 1
}

# ========================= IDENTITY SWITCHING =================================

take_staked_identity() {
    # v0.7 (Block 3, slice 5 / A8): FRESH-PROOF RE-CHECK — the FIRST statement, before even the
    # DRY_RUN branch, so DRY_RUN mirrors the live decision (a DRY_RUN "WOULD TAKE" that a live
    # daemon would have aborted is a false report). After a return-0 here, the existing sequence
    # below — the own-view veto / DRY_RUN branch / keypair `-s` test / `log_warn ">>> TAKING…"` /
    # set-identity — holds the A8 rule as it stands since Block 6.3.1: no network, no alerts; one
    # bounded local veto read allowed (_own_view_veto's single LOCAL_RPC read, curl -m 2) — condition
    # (3) of the pre-registered act-then-alert rule, by construction. AG-3.2: on the ARMED path ONE more
    # bounded LOCAL read follows the veto - the readiness margin (_ag_take_ready: getSlot finalized, curl -m 3
    # + its pet): the window holds two bounded local reads, the veto, then the margin; the voter add (AG-3.3)
    # is an admin call, not a read.
    # v0.7 (Block 6.3.1, D4 b): a PRE-TAKE own-head sample, BEFORE the re-check (outside the A8 window, which
    # opens at the re-check's return-0). The veto's "advancing NOW" check needs an own-head sample no older
    # than OWN_HEAD_H at the veto read; the main loop samples once per cycle, and a take-path cycle whose tier
    # reads are slow (TIER2 timing out: ~35 s between the cycle's sample and the veto) left no cycle sample
    # that young — every veto blind, and a dead holder behind one dead tier never taken over (MEASURED:
    # test_own_view (4b)). This sample's age at the veto is its own LOCAL read + the re-check (its one
    # sequential sampler call: TIER2's read, then TIER3's after a TIER2 failure — up to 10 + 10 s of curl -m) +
    # the veto's LOCAL read; past OWN_HEAD_H every veto is BLIND — the named AV-6 starvation (docs/SAFETY.md
    # residual 7: TIER2 failing late — its timeout, or an unusable answer after x s — and TIER3 slow, x + y + both
    # LOCAL reads > 16 s: after the timeout TIER3 7 s or later, 5 s with every LOCAL read at 1 s; on a real host
    # one second less at some phases, the stamps being whole seconds); the samples attempt_takeover takes
    # before each external read of the cycle (fix rounds 1-2) are the older baselines. 6.4: its gate goes
    # AFTER this line (between it and the re-check) — placed before it, this read's worst (curl -m 2 + a 7 s
    # pet) joins the verdict→mutation span PROOF_MAX_AGE covers ([proof-gate] states both spans).
    _own_head_sample
    _fresh_proof_recheck || return 1
    # v0.7 (Block 6.3.1, D3): the ONE bounded local veto read ([own-view]) — right after the re-check's
    # return-0 and BEFORE the DRY_RUN branch (DRY_RUN mirrors the live decision, as the re-check does).
    # The A8 rule from here to set-identity: no network, no alerts; one bounded local veto read allowed —
    # this is that read. VETO-ONLY: it can turn this take into a hold, never the reverse.
    _own_view_veto || return 1
    local reason="$1"
    # v0.7 (AG-1.2 / AG-3.1): ALPENGLOW MODE - the default is that FO never takes the staked identity automatically. Every gate above has said "take now" (the episode, the delay, the
    # external confirm, the fence, the fresh re-check, the own-view veto); this is where the take would begin. It begins only if _ag_take_allowed says so: AG_ARMED_TAKE is the literal
    # `true` AND the readiness margin holds (_ag_take_ready, AG-3.2: ONE more bounded LOCAL read, curl -m 3 + its pet - the A8 window now holds TWO bounded local reads, the veto, then the margin).
    # Otherwise: no keypair check, no DRY_RUN report, no admin-socket call of any kind - one page per episode (_ag_take_withheld). The cooldown stamp is the failed take's (N9) and only
    # spaces the decision points; the episode state is NOT reset (the page's marker, _ag_page_ts, ends in _own_view_reset).
    # POLARITY by construction: `if ! _ag_take_allowed` - an undefined predicate (rc 127) is "not allowed" and withholds (the AG-1 form, `if _ag_mode`, let a missing definition fall through to the take).
    if ! _ag_take_allowed; then
        LAST_TAKEOVER_TIME=$(mono_now); save_state
        _ag_take_withheld "standby" "$reason"
        return 1
    fi
    # AG-3.3: the class of the vote-history file BEFORE the take (a local hash; reported, never acted on).
    local _ag_vh_before=""
    _ag_mode && _ag_vh_before=$(_vh_class)

    if [[ "$DRY_RUN" == "true" ]]; then
        if _ag_mode; then
            # AG-3.1.6: armed and ready - the margin was evaluated above, so a DRY_RUN mirrors the live decision (a margin hold pages the HOLD, not a dry take).
            log_warn "[DRY RUN] Would TAKE staked (Alpenglow cold take) — $reason"
            alert "${reason} - $(_ag_cold_take_fields "$_ag_vh_before")" "$STAKED_PUBKEY" "[DRY RUN] WOULD TAKE STAKED (Alpenglow cold take)"
        else
            log_warn "[DRY RUN] Would TAKE staked — $reason"
            alert "$reason" "$STAKED_PUBKEY" "[DRY RUN] WOULD TAKE STAKED"
        fi
        # v0.5.9: reset window + set cooldown to prevent alert spam every cycle
        LAST_TAKEOVER_TIME=$(mono_now); save_state   # v0.6.1 (F7)
        window_reset
        return 0
    fi

    [[ ! -s "$STAKED_KEYPAIR" ]] && {
        log_error "Staked keypair missing/empty"; alert "$reason" "N/A" "TAKEOVER BLOCKED"; return 1
    }

    log_warn ">>> TAKING STAKED IDENTITY — $reason"

    # v0.6.9 (H4, B1 parity): every admin-socket call is bounded (the SAME socket get_local_identity
    # wraps in `timeout 8` — a wedged socket at the takeover instant froze the loop mid-take, possibly
    # AFTER the identity applied and BEFORE the TOOK STAKED page). On a timeout the re-read below
    # decides what actually applied. FAILURE DIRECTION on the spare's TAKE path: availability loss —
    # a not-applied take reads as TAKEOVER FAILED (episode state kept armed, N9), NEVER a kill.
    local _rc take_wedged="" add_wedged=""
    if [[ "$VALIDATOR_TYPE" == "frankendancer" ]]; then
        timeout -k 5 "$SETIDENTITY_TIMEOUT" fdctl set-identity --config "$CONFIG_TOML" "$STAKED_KEYPAIR" --force 2>&1 | while IFS= read -r l; do log_info "fdctl: $l"; done
        _rc=${PIPESTATUS[0]}
        [[ $_rc -eq 124 || $_rc -eq 137 ]] && { take_wedged=1; log_warn "[take] fdctl set-identity timed out (${SETIDENTITY_TIMEOUT}s) — admin socket wedged; the re-read below decides what applied (fail toward NOT taking)"; }
        _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    else
        local out add_detail
        if _ag_mode; then
            # v0.7 (AG-3.3): the COLD take, VOTER FIRST. `authorized-voter add` first (closes G4: identity-before-voter opens a HotSpare/NonVoting window - A8, measured 10-06 and on the pair 11-02), then
            # `set-identity` with the cold flag. The flag is unconditional on this path: a `present` vote-history file of any age is accepted silently by agave and gives the same floor as none
            # (DESIGN-AG 2.1), so the flag only makes the cold take explicit; the class is reported, never acted on. rc 0 -> continue; rc != 0 with `already present` (agave's wording when the voter is
            # loaded; accepted live on the pair 11-02) -> log and continue; ANY other failure, and any timeout (rc 124/137) -> NO set-identity: a wedged or refusing socket must not be followed by an identity change.
            out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" authorized-voter add "$STAKED_KEYPAIR" 2>&1); _rc=$?
            [[ -n "$out" ]] && log_info "add-voter: $out"
            _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
            # A timeout (124/137), or a failure whose output does not say `already present`, ends the take HERE - a return-branch (no else/elif: the A8 census, tests/test_own_view.sh (3c-seg), reads it as one).
            if [[ $_rc -eq 124 || $_rc -eq 137 || ( $_rc -ne 0 && "$out" != *"already present"* ) ]]; then
                add_detail="timed out (${SETIDENTITY_TIMEOUT}s)"; [[ $_rc -ne 124 && $_rc -ne 137 ]] && add_detail="${out:-rc ${_rc}}"
                log_error "[take] the voter add failed (${add_detail}) — set-identity NOT attempted (voter first: a wedged or refusing socket must not be followed by an identity change)"
                LAST_TAKEOVER_TIME=$(mono_now); save_state
                alert "the voter add failed (${add_detail}) - the identity change was NOT attempted: ${reason}" "${CURRENT_IDENTITY:-unknown}" "TAKEOVER BLOCKED — authorized-voter add failed"
                return 1
            fi
            [[ $_rc -ne 0 ]] && log_info "[take] the voter add found the voter already loaded - continuing to set-identity"
            _vh_log_around_take before "$_ag_vh_before"
            out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" set-identity "$_AG_COLD_FLAG" "$STAKED_KEYPAIR" 2>&1); _rc=$?
            [[ -n "$out" ]] && log_info "set-identity: $out"
            [[ $_rc -eq 124 || $_rc -eq 137 ]] && { take_wedged=1; log_warn "[take] set-identity timed out (${SETIDENTITY_TIMEOUT}s) — admin socket wedged; the re-read below decides what applied (fail toward NOT taking)"; }
            _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
        else
        # v0.6.0: NO --require-tower on a set-identity (a TowerBFT flag; Alpenglow has no tower). This is the retained take path, withheld in AG mode (AG-1.2).
        # A staked identity moves by the WARM SWAP (docs/SAFETY.md, Alpenglow): the old holder demoted first, the vote-history file's sha256 equal on two
        # reads, a copy with a sha check, then on the new holder `authorized-voter add` and `set-identity`. A vote-history file is never deleted.
        # agave rebuilds the vote floor from the cluster; split-brain is gated by gossip above.
        out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" set-identity "$STAKED_KEYPAIR" 2>&1); _rc=$?
        [[ -n "$out" ]] && log_info "set-identity: $out"
        [[ $_rc -eq 124 || $_rc -eq 137 ]] && { take_wedged=1; log_warn "[take] set-identity timed out (${SETIDENTITY_TIMEOUT}s) — admin socket wedged; the re-read below decides what applied (fail toward NOT taking)"; }
        _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
        # v0.6.9 (H4): the voter add is attempted even after a wedged set-identity — if the take DID
        # apply, voting needs the voter registered. Its own timeout is ⚠️-only; identity state stands.
        out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" authorized-voter add "$STAKED_KEYPAIR" 2>&1); _rc=$?
        [[ -n "$out" ]] && log_info "add-voter: $out"
        [[ $_rc -eq 124 || $_rc -eq 137 ]] && { add_wedged=1; log_warn "[take] authorized-voter add timed out (${SETIDENTITY_TIMEOUT}s) — voting may not start"; }
        _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
        fi
    fi

    sleep 1    # v0.5.9: reduced from 2s (agave-validator updates instantly)
    CURRENT_IDENTITY=$(get_local_identity) || true
    if [[ "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]]; then
        LAST_TAKEOVER_TIME=$(mono_now); STAT_TAKEOVERS=$((STAT_TAKEOVERS + 1)); save_state   # v0.6.1 (F7)
        window_reset
        _selffence_reset   # v0.6.9 (B1): a FRESH staked tenure must start the self-fence trackers from
                           # scratch, mirroring the primary's switch_to_staked. Otherwise stale H3
                           # restore-pending flags (armed by load_state from a PRIOR staked tenure and
                           # never consumed while we were unstaked) survive into this take, and the
                           # freshly-promoted validator's normal catch-up lag can trip a backdated
                           # self-fence + 600s re-take lockout. (_selffence_reset also clears the
                           # collision-detector strike streak — fresh flap debounce for this tenure.)
                           # Fails toward: no spurious self-demote of a legitimate takeover.
        if _ag_mode; then
            _vh_log_around_take after "$(_vh_class)"
            alert "${reason} - $(_ag_cold_take_fields "$_ag_vh_before")" "$STAKED_PUBKEY" "TOOK STAKED ✅"   # AG-3.3: the cold take's fields (the floor = own root, the holder's lastVote, the margin, the history class before)
        else
            alert "$reason" "$STAKED_PUBKEY" "TOOK STAKED ✅"   # v0.6.4: role-agnostic (NODE_NAME prefix already identifies the node, incl. BACKUP)
        fi
        # v0.6.9 (H4): the take APPLIED but the admin socket wedged mid-take → success WITH a warning.
        [[ -n "$take_wedged" ]] && alert_warn "⚠️ Take applied but the admin socket wedged (timeout rc 124/137) during set-identity — verify node health."
        [[ -n "$add_wedged" ]] && alert_warn "⚠️ authorized-voter add timed out after the take — voting may not start; run 'agave-validator --ledger ${LEDGER_PATH} authorized-voter add <staked keypair>' manually."
        return 0
    else
        # v0.6.9 (H4): identity != staked or unreadable (incl. the wedged case) → TAKEOVER FAILED.
        # N9 discipline: the cooldown is set (anti alert-storm) but the takeover EPISODE state (window /
        # N3 anchors / liveness samples) is deliberately NOT reset, so the retry discipline still
        # applies. NEVER a hard-stop here — the spare's take path fails toward availability loss.
        LAST_TAKEOVER_TIME=$(mono_now); save_state   # v0.6.0: cooldown even on failure; v0.6.1 (F7): persist
        alert "$reason" "${CURRENT_IDENTITY:-unknown}" "TAKEOVER FAILED ❌"; return 1
    fi
}

# v0.6.9 (H4): a give-back (HOLDER demote) admin-socket call wedged (rc 124/137). Re-read the identity
# (bounded — get_local_identity carries its own timeout) to learn what actually applied:
#   - already unstaked → the demote landed before the wedge; proceed as success + ⚠️ verify-health page;
#   - still staked / unreadable → the holder may STILL BE VOTING → 🚨 page + escalate to the hard stop
#     (H1/B1 discipline, gated by SELF_FENCE_HARD_STOP — the H2 re-verify port; no mask since v0.7 rc1 F18).
# FAILURE DIRECTION: a holder demote fails toward STOPPING the validator (a stopped validator cannot
# double-sign) — never toward silently staying staked.
_giveback_wedged_escalate() {
    local why="$1" reason="$2"
    CURRENT_IDENTITY=$(get_local_identity) || true
    _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1): the bounded identity re-read (timeout 8, same wedged socket) completed — without this pet the wedge stack (remove-all 20 + re-read 8 + stop 20) ran 48 s pet-free (the panel's measured C trace); no-op outside the armed unit
    if [[ -n "$UNSTAKED_PUBKEY" && "$CURRENT_IDENTITY" == "$UNSTAKED_PUBKEY" ]]; then
        log_warn "[give-back] $why — but the identity DID flip to unstaked; treating as success (verify node health)"
        window_reset
        alert "$reason (wedged-but-applied: $why)" "$UNSTAKED_PUBKEY" "GAVE BACK — unstaked ✅"
        alert_warn "⚠️ Give-back applied but the admin socket wedged ($why) — verify node health."
        return 0
    fi
    log_error "[give-back] $why — identity still '${CURRENT_IDENTITY:-unreadable}'; the staked holder may STILL BE VOTING"
    alert "Give-back wedged ($why) and the identity did not flip to unstaked — this node may still be voting the staked identity. Escalating per SELF_FENCE_HARD_STOP." "$STAKED_PUBKEY" "GIVE BACK WEDGED — HOLDER MAY STILL BE VOTING 🚨"
    _selffence_hard_stop "$why"
    return $?
}

give_back_identity() {
    local reason="$1"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY RUN] Would give back — $reason"
        alert "$reason" "$UNSTAKED_PUBKEY" "[DRY RUN] WOULD GIVE BACK"; return 0
    fi

    # ROT-INT-2 parity: this holder-cannot-demote branch was log-only — the primary's
    # switch_to_unstaked pages SWITCH BLOCKED for the same failure; a keypair-blocked holder
    # that keeps voting must page, not whisper.
    [[ ! -s "$UNSTAKED_KEYPAIR" ]] && {
        log_error "Unstaked keypair missing"
        alert "$reason" "N/A" "GIVE BACK BLOCKED — keypair problem"; return 1
    }
    log_info ">>> GIVING BACK to unstaked — $reason"

    # v0.6.9 (H4, B1 parity): bound every admin-socket call; a wedge on this HOLDER-demote path
    # escalates (safe direction: the staked identity must provably stop voting). Mirrors the
    # primary's switch_to_unstaked.
    local _rc
    if [[ "$VALIDATOR_TYPE" == "frankendancer" ]]; then
        timeout -k 5 "$SETIDENTITY_TIMEOUT" fdctl set-identity --config "$CONFIG_TOML" "$UNSTAKED_KEYPAIR" --force 2>&1 | while IFS= read -r l; do log_info "fdctl: $l"; done
        _rc=${PIPESTATUS[0]}
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1): bounded op completed — a TIMED-OUT op (rc 124/137) IS completed (`timeout` returned; the monitor is alive), so the pet fires BEFORE the wedge branch below — no-op outside the armed unit
        if [[ $_rc -eq 124 || $_rc -eq 137 ]]; then
            _giveback_wedged_escalate "fdctl set-identity to unstaked timed out (${SETIDENTITY_TIMEOUT}s) — admin socket wedged" "$reason"; return $?
        fi
    else
        local out
        # v0.6.9 (H4): bound remove-all; a hang here means the admin socket is wedged (set-identity
        # below would hang the same way) → escalate at once.
        out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" authorized-voter remove-all 2>&1); _rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1): bounded op completed — a TIMED-OUT op (rc 124/137) IS completed (`timeout` returned; the monitor is alive), so the pet fires BEFORE the wedge branch below — no-op outside the armed unit
        [[ -n "$out" ]] && log_info "remove-voter: $out"
        if [[ $_rc -eq 124 || $_rc -eq 137 ]]; then
            _giveback_wedged_escalate "authorized-voter remove-all timed out (${SETIDENTITY_TIMEOUT}s) — admin socket wedged" "$reason"; return $?
        fi
        # v0.5.9: path-as-argument (official Anza API)
        out=$(timeout -k 5 "$SETIDENTITY_TIMEOUT" "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" set-identity "$UNSTAKED_KEYPAIR" 2>&1); _rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1): bounded op completed — a TIMED-OUT op (rc 124/137) IS completed (`timeout` returned; the monitor is alive), so the pet fires BEFORE the wedge branch below — no-op outside the armed unit
        [[ -n "$out" ]] && log_info "set-identity: $out"
        if [[ $_rc -eq 124 || $_rc -eq 137 ]]; then
            _giveback_wedged_escalate "set-identity to unstaked timed out (${SETIDENTITY_TIMEOUT}s) — admin socket wedged" "$reason"; return $?
        fi
    fi

    sleep 1    # v0.5.9: reduced from 2s
    CURRENT_IDENTITY=$(get_local_identity) || true
    if [[ "$CURRENT_IDENTITY" == "$UNSTAKED_PUBKEY" ]]; then
        _vh_log_after_demote "giving back the staked identity"   # v0.7 (AG-1.3): the class and sha256 of the history file a warm swap would copy; never touched
        window_reset
        alert "$reason" "$UNSTAKED_PUBKEY" "GAVE BACK — unstaked ✅"; return 0
    else
        alert "$reason" "${CURRENT_IDENTITY:-unknown}" "GIVE BACK FAILED ❌"; return 1
    fi
}

# ========================= STANDBY SELF-FENCE (v0.6.9 H1) =======================
# Ported from the PRIMARY self-fence (v0.6.3 Block 3 → v0.6.8 B1/B2, function-for-function) for the
# PROMOTED holder. After a takeover this node holds and votes the staked identity — and inherits the
# PRIMARY's residual: a partitioned-but-voting promoted STANDBY + a BACKUP at TAKEOVER_DELAY=120s is
# the documented SPLIT-BRAIN-RESIDUAL scenario, previously with the shipped mitigation ABSENT here
# (the STAKED branch only logged "hold"). With H1 the N1 invariant ("the holder relinquishes before
# any spare takes") exists for the STANDBY→BACKUP hop too: worst-case self-fence 30s + margin ≤ 120s.
#
# HARD RULES (identical to the primary):
#   - Fires ONLY while CURRENT_IDENTITY == STAKED (the caller gates this).
#   - LOCAL signals ONLY. No external (T2/T3) RPC may ever trigger a self-fence — an external-RPC
#     outage must never demote a healthy holder. The N6 sub-check reads ONE LOCAL getVoteAccounts
#     (commitment=processed) — the same sampler shape as the liveness fence, but as on the primary the
#     DECISION input is own-vs-cluster lag, and "cannot determine" (unreadable own/cluster lastVote)
#     counts as healthy/no-signal: the holder self-fence needs POSITIVE local evidence; ambiguity
#     fails toward STAYING STAKED (no demote on garbage), while the take paths fail toward BLOCK.
#   - It may ONLY ever lead to give_back_identity → our OWN unstaked identity (the safe direction),
#     plus the H1.3 re-take lockout. Disable with STANDBY_SELF_FENCE=false.
#   - Respects DRY_RUN (give_back_identity logs "would give back", does not swap).
# Returns 0 if it self-fenced (caller should display + sleep + continue), 1 otherwise.

# v0.6.9 (H1, S4 port): pid of the running validator (any client), or empty if none is running.
# v0.7 (B7.1): the primary's function, body for body (AG-3.8's MainPID first, then B7.1's pgrep fallback that never answers an ADMIN CLIENT). The standby's own bounded admin calls
# (agave-validator --ledger L set-identity | authorized-voter | contact-info | monitor | exit | wait-for-restart-window) carry the validator's process name and run while the hard stop
# runs: `pgrep | head -1` could answer one of them, and the hard stop of a promoted STAKED holder would kill the client and leave the validator voting. The unit's MainPID (a canonical
# uint > 1 that is alive) is what systemd runs and the hard stop must kill; with no unit, MainPID 0 or a stopped one, every pgrep hit's argv is read (${PROC_ROOT:-/proc}/<pid>/cmdline,
# NUL-separated; PROC_ROOT is the test seam). A hit with one of those six words as an argument after argv[0], as a WHOLE word, is a client and is passed over (--identity
# /keys/set-identity.json is not one; the word after --ledger is that option's value, so a ledger directory called `monitor` is not one either). The first hit with --ledger and no such
# word wins, else the first hit that is not a client. A cmdline that cannot be read (no /proc entry, macOS) proves nothing: that hit counts as not-a-client, so with no readable cmdline
# at all the answer is the first pgrep hit, as before (the old behaviour is the floor). Only clients alive = no validator = empty. One pgrep per process name, in the old order
# (callers and stubs count them), the cmdline is read through ONE bounded `timeout -k 1 2 tr '\0' '\n'` (v0.7 B7.1b: a validator wedged inside the kernel can hold the mm lock that /proc/<pid>/cmdline takes, and an unbounded read would block this function - and the hard stop, the fence's stop path or the ceremony's check with it; a read that times out is a cmdline that cannot be read, which proves nothing). The pid prints with no newline, rc 0. Pinned with the primary's, the fence script's and the
# arm ceremony's copies by test_block7_rc1 (B7.1-14).
_validator_pid() {
    local p n c f w i sk sub led first pick _cl
    p=$(timeout 5 systemctl show -p MainPID --value "${VALIDATOR_SERVICE:-solana}" 2>/dev/null)
    if _canon_uint "$p" && [[ $p -gt 1 ]] && kill -0 "$p" 2>/dev/null; then printf '%s' "$p"; return 0; fi
    for n in agave-validator fdctl solana-validator; do
        [[ "$n" == "fdctl" && "$VALIDATOR_TYPE" != "frankendancer" ]] && continue
        first=""; pick=""
        for c in $(pgrep -x "$n" 2>/dev/null); do
            f="${PROC_ROOT:-/proc}/$c/cmdline"; sub=""; led=""; sk=""; i=0
            if [[ -r "$f" ]]; then
                _cl=$(timeout -k 1 2 tr '\0' '\n' < "$f" 2>/dev/null)
                while IFS= read -r w; do
                    i=$((i + 1))
                    [[ $i -gt 1 ]] || continue
                    [[ -z "$sk" ]] || { sk=""; continue; }
                    case "$w" in
                        --ledger) led=1; sk=1 ;;
                        --ledger=*) led=1 ;;
                        set-identity|authorized-voter|contact-info|monitor|exit|wait-for-restart-window) sub=1 ;;
                    esac
                done <<< "$_cl"
            fi
            [[ -z "$sub" ]] || continue
            [[ -n "$first" ]] || first=$c
            [[ -z "$led" ]] || { pick=$c; break; }
        done
        pick=${pick:-$first}
        [[ -z "$pick" ]] || { printf '%s' "$pick"; return 0; }
    done
    return 0
}

# ── [one-arm-state] shared classifier + startup refusal — BYTE-IDENTICAL in both daemons (test_one_arm_state) ──
# v0.7 (Block 5 skeleton, №1): after Block 5 there are TWO arm-states — DRY_RUN in the env, and
# WHICH fence unit file is installed (§2.3: arm-state IS which unit — structural, never an env
# flag). The two canonical paths are written ONLY by the `failover arm` ceremony (failover-arm.sh,
# run by the operator); until it has run on a host (and on the macOS harness) neither path
# exists, _fence_unit_state answers "none", and the refusal below is STRUCTURALLY INERT there.
FENCE_UNIT_REAL="/etc/systemd/system/solana-failover-fence.service"
FENCE_UNIT_PAGE_ONLY="/etc/systemd/system/solana-failover-fence-page-only.service"

# Echoes one of none|page-only|real. Pure `test -e` file classification — NO systemctl on this
# path (it runs at every startup, on bash 3.2 + macOS in the harness, and a hung systemctl must
# never wedge startup). page-only wins ONLY if the real unit is absent; BOTH present = `real` —
# an ambiguous arm state must fail TOWARD the №1 refusal (§2.3: ambiguity → inert + page), never
# toward "page-only" while a unit that can actually stop a validator sits installed.
_fence_unit_state() {
    if [[ -e "$FENCE_UNIT_REAL" ]]; then
        echo "real"
    elif [[ -e "$FENCE_UNIT_PAGE_ONLY" ]]; then
        echo "page-only"
    else
        echo "none"
    fi
}

# v0.7 (Block 5 skeleton, №1): ONE arm-state, enforced at startup (§2.3 [rev3/№1]). The deadly
# combination is DRY_RUN=true + the REAL fence unit: the fence can stop a LIVE validator while
# the operator believes the system inert — and it arises from exactly the gesture README teaches
# (sed -i DRY_RUN back to true "to switch off for a while"). Project rule: ambiguity → inert +
# page — REFUSE to start (the №3/unstaked-uniqueness fatal class) + CRITICAL page (the
# UNKNOWN-IDENTITY channel) naming BOTH alignment paths. DRY_RUN=false + page-only fence is the
# §2.3 table's third row — v0.6.x behavior, explicitly acceptable: WARN, not fatal. Every other
# combination is silent (normal). Inert wherever no fence unit exists (every host today).
_enforce_one_arm_state() {
    local _fus
    _fus=$(_fence_unit_state)
    if [[ "$DRY_RUN" == "true" && "$_fus" == "real" ]]; then
        log_error "FATAL: DRY_RUN=true but the REAL fence unit is installed ($FENCE_UNIT_REAL) — the fence can stop a live validator while the operator believes the system inert. REFUSING TO START (ambiguity → inert + page, §2.3). Align the arm-states: re-run 'failover arm' to install the page-only fence, or set DRY_RUN=false if arming was intended."
        alert "DRY_RUN=true + REAL fence unit installed — the fence can STOP a live validator while the operator believes the system inert. REFUSING TO START until the arm-states align: re-run 'failover arm' to install the page-only fence, or set DRY_RUN=false if arming was intended." "${STAKED_PUBKEY:-unknown}" "ONE ARM-STATE VIOLATION — REFUSING TO START 🚨"
        # v0.7 (Block 5 skeleton, reviewer fix): this daemon EXITS below — the pending-alert queue
        # drains ONLY in the main loop we are refusing to enter, so an undelivered page would sit
        # queued FOREVER (the next start refuses and queues again), and the refusal would be MUTE
        # on exactly the entry-blocker hosts (bash 5.2 pre-v0.6.10: Telegram delivery itself
        # broken). One bounded retry, then the journal states the OUTCOME — on a refusing daemon
        # journalctl is the only durable record, and it must say whether the push happened, not
        # merely that it was attempted. (The starvation page and TRIPWIRE BLIND re-ring from the
        # RUNNING loop; this path gets one shot — hence the explicit delivery check.)
        if [[ -n "$_pending_alert" ]]; then
            sleep 2
            flush_pending_alerts
        fi
        # (reviewer split): an empty _pending_alert has TWO meanings — the page WENT, or there
        # was NOWHERE to send it. On a path where the journal is the only durable channel,
        # "delivered" must never cover "no channel existed"; and "recorded NOWHERE" must not lie
        # when a webhook is configured (a real, fire-and-forget channel — delivery unverified).
        if [[ -n "$_pending_alert" ]]; then
            log_error "CRITICAL page NOT delivered — queued, but this daemon refuses to start and will not drain the queue; journalctl is your only record of this refusal."
        elif [[ "$TG_ENABLED" == "true" && -n "$TG_BOT_TOKEN" && -n "$TG_CHAT_ID" ]]; then
            log_error "CRITICAL page delivered — refusing to start."
        elif [[ -n "$WEBHOOK_URL" ]]; then
            log_error "CRITICAL page went to the webhook only (Telegram not configured; webhook delivery is fire-and-forget, unverified) — journalctl is the authoritative record of this refusal."
        else
            log_error "CRITICAL page had NO channel (Telegram and webhook both unconfigured) — this refusal is recorded NOWHERE but this journal."
        fi
        exit 1
    fi
    if [[ "$DRY_RUN" != "true" && "$_fus" == "page-only" ]]; then
        log_warn "⚠️ [one-arm-state] fence is page-only — v0.6.x behavior: the daemon can take identities but the holder is not fenced (§2.3 third row, acceptable). Re-run 'failover arm' to install the real fence when the fleet is ready."
    fi
    return 0
}
# ── [one-arm-state] end shared block ──

# ── [watchdog] monitor-side fence integration — BYTE-IDENTICAL in both daemons (test_monitor_fence_integration) ──
# v0.7 (Block 5.2): the native-systemd-watchdog transport + pre-READY live extension + §2.2
# fence-marker consumption (DESIGN-v0.7-ADDENDUM §2.2/§2.6, design-records/
# research-systemd-watchdog.md, systemd/failover-fence.sh). STRUCTURALLY INERT outside the armed unit,
# by construction: every watchdog function below no-ops unless PID 1 itself exported
# NOTIFY_SOCKET AND WATCHDOG_USEC into our environment (only the Block-5 monitor unit —
# Type=notify + WatchdogSec — does that, and only the `failover arm` ceremony installs it), and the
# marker consumer acts only when a fence outcome marker actually exists under FENCE_MARKER_DIR
# (only the real fence (5.1) writes those, and only the ceremony installs it). A v0.6.9-style host —
# the daemon under the old Type=simple unit, or run by hand — sees ZERO behavior change: no
# datagram, no startup probe, no chunked sleep, no marker action beyond two [[ -e ]] tests on
# files that do not exist there. Asserted, not asserted-in-prose: the inertness cases plus the
# zero-inertness grep-proof (no socat/NOTIFY_SOCKET reference outside this block) live in
# test_monitor_fence_integration.sh.

# Fence marker directory — MUST match the fence script's default (systemd/failover-fence.sh):
# the fence WRITES the §2.2 outcome markers there; this block CONSUMES them.
FENCE_MARKER_DIR="${FENCE_MARKER_DIR:-/var/lib/solana-failover}"

_WATCHDOG_READY=0              # set once READY=1 went out; pets gate on it (the watchdog arms at READY)
_fence_demoted_pending=0       # §2.2: a fenced-demoted marker awaits its first-clean-cycle clear (main loop)
_sd_notify_socat_logged=0      # socat-missing logged once per process
_last_sd_notify_fail_log=0     # failed-send log throttle (mono clock)

# The single activation gate for every watchdog mechanism in this block: TRUE iff PID 1 started
# us as the Type=notify monitor unit with WatchdogSec set — systemd exports NOTIFY_SOCKET for
# Type=notify and WATCHDOG_USEC only under WatchdogSec=, so both non-empty ⇔ under the armed
# unit. Structurally inert outside it: today's hosts and the test harness never set these, so
# every consumer takes its first-line return 0.
_watchdog_active() {
    [[ -n "${NOTIFY_SOCKET:-}" && -n "${WATCHDOG_USEC:-}" ]]
}

# One sd_notify datagram to $NOTIFY_SOCKET via socat — the systemd research record's chosen
# armed transport, mirrored exactly (design-records/research-systemd-watchdog.md, assumption 1,
# "Recommended concrete pet call": printf '%s' "$1" | socat -t0 - UNIX-SENDTO:"$NOTIFY_SOCKET";
# the @-abstract case split mirrors the fence's _fence_pet — the record's could-not-verify
# item 3). socat is unavoidably a forked CHILD of this shell, so the datagram's SCM_CREDENTIALS
# are socat's own, not the daemon's — the record's fork-and-exit attribution race applies to it
# as an auxiliary process on every target (the pidfd fix is systemd ≥ 257; the fleet ships
# 249–255). Per the 5.2 spec the payload therefore carries the MainPID claim (MAINPID=$$ — the
# daemon IS the unit's main PID, and bash expands $$ to the ORIGINAL shell's PID even inside
# $()-subshells, so pets sent from captured helpers claim the right PID) and the monitor unit
# sets NotifyAccess=all (without it PID 1 discards datagrams from non-main senders outright).
# Honest residual: a datagram whose socat already exited can still be dropped by the race —
# absorbed by the pet cadence (see _watchdog_pet's derivation), never by retry; a unix-datagram
# send is kernel-local, not the network-loss class.
# Bounded (timeout -k 2 5) + fire-and-forget: the rc is NEVER fatal — the watchdog FIRING is
# the failure semantics; a failed send logs at most once per ALERT_THROTTLE. socat missing →
# log once, return 0: the arm ceremony (5.3) hard-requires socat, and a running daemon must not
# die over a transport gap — under the armed unit the missed pets fence it via PID 1, which is
# the designed direction.
_sd_notify() {
    local _sn_rc _sn_now
    if ! command -v socat >/dev/null 2>&1; then
        if [[ "${_sd_notify_socat_logged:-0}" -eq 0 ]]; then
            _sd_notify_socat_logged=1
            log_warn "[watchdog] socat not found — cannot send sd_notify datagrams; under the armed unit PID 1 will fence on the missed pets (the arm ceremony hard-requires socat)"
        fi
        return 0
    fi
    case "$NOTIFY_SOCKET" in
        @*) printf '%s\nMAINPID=%s' "$1" "$$" | timeout -k 2 5 socat -t0 - "ABSTRACT-SENDTO:${NOTIFY_SOCKET#@}" >/dev/null 2>&1 ;;
        *)  printf '%s\nMAINPID=%s' "$1" "$$" | timeout -k 2 5 socat -t0 - "UNIX-SENDTO:${NOTIFY_SOCKET}" >/dev/null 2>&1 ;;
    esac
    _sn_rc=$?
    if [[ $_sn_rc -ne 0 ]]; then
        _sn_now=$(mono_now)
        if [[ $(( _sn_now - ${_last_sd_notify_fail_log:-0} )) -ge ${ALERT_THROTTLE:-600} ]]; then
            _last_sd_notify_fail_log=$_sn_now
            log_warn "[watchdog] sd_notify send failed (rc $_sn_rc) — never fatal; if pets keep failing PID 1 fires the watchdog after WatchdogSec (that IS the failure semantics)"
        fi
    fi
    return 0
}

# §5 per-op / per-cycle pet (WATCHDOG=1). Gated on the activation gate AND on READY having gone
# out (the watchdog arms at READY; pre-READY the startup path speaks EXTEND_TIMEOUT_USEC — B1).
#
# The A3 arithmetic — WatchdogSec=30 vs the REAL cycle, derived from this tree's actual bounds:
#   - Normal steady cycle (worst-case BOUNDS, healthy path): identity read 8 (timeout 8) +
#     internet ≤ 3 + tier-1 reads ≤ 10–16 (curl -m 5/10 × 2–3) + the inter-cycle sleep
#     (chunked — see below; counted here at the 3–5 s DEFAULTS) ≈ 24–32 s of bound. Typical
#     wall time is 1–6 s, but the BOUND already reaches WatchdogSec — one pet per cycle is not
#     enough even before any incident.
#   - Opt-in latency path (PRIMARY only, MAX_VOTE_LATENCY>0; shipped default 0 = off):
#     tier1_get_vote_latency adds 2 × curl -m 10 = 20 s of bound to the healthy staked cycle
#     (~49 s total) — outside the steady range above but inside the invariant: each added read
#     carries its own per-op pet, so the ≈ 22 s max-gap claim below is unchanged.
#   - Incident-path cycles COMPOUND bounds: a tiered confirm (curl -m 15 × 2 + -m 10), a
#     demote/take ladder (2 × (SETIDENTITY_TIMEOUT 15 + kill-grace 5) = 40), a hard stop
#     (stop 20 + kill-grace 3 + exit wait 15 + re-verify 15) and each page (Telegram -m 10 +
#     webhook -m 10) stack past ~170 s of bound inside ONE cycle.
# Therefore, per the A3 rule (worst case ≫ 15 s): pets fire ADDITIONALLY after EVERY bounded
# network/admin op (≥ 5 s bound — and, since the Block 6.3 fix round (M6), the standby's two
# curl -m 3 LOCAL getSlot reads too: Tier-1's precedes a petted TIER2 read, and the unpetted pair
# measured a 20 s inter-pet gap; the MAX_DELINQUENT_SLOTS reference, read FIRST since fix round 2,
# precedes the own-bank payload, and the unpetted pair measured 15 s) COMPLETES on the main-loop
# paths, EVERY main-loop/HOLD sleep goes through _watchdog_sleep (≤ 10 s chunks + a pet per
# completed chunk under the armed unit — so ANY legal CHECK_INTERVAL/TURBO_INTERVAL value is
# safe; no interval ceiling exists or is needed, and nothing here depends on the 3–5 s
# defaults), and an end-of-cycle pet closes every loop iteration. Resulting max inter-pet gap =
# the single longest bounded op + glue = (SETIDENTITY_TIMEOUT 15 + kill-grace 5) + ~2 ≈ 22 s <
# WatchdogSec 30 — at ZERO datagram loss. Honest residual, named: across a maximal 20 s op the
# gap exceeds WatchdogSec/2, so ONE discarded datagram immediately before such an op can stretch the
# observed gap past 30 s → a false fence. The discard class is kernel-local (PID 1
# notify-socket pressure / the record's fork-exit attribution race), not network loss.
# WHY THIS RESIDUAL NEEDS NO FIX (reviewer, 5.2 GO — the full argument, so the next reader does
# not "fix" it): look at WHICH ops create the 20 s class. (a) A set-identity/remove-all that ran
# to its full timeout = a WEDGED ADMIN SOCKET — exactly the condition the watchdog exists to
# fence; (b) systemctl stop inside the hard-stop = a node this daemon is already deliberately
# stopping. In both, the "false" fence lands on a node already heading to the same outcome by
# another path. The ONLY branch where the fence's outcome diverges from the daemon's intent is a
# wedged set-identity on the TAKE path (the daemon says TAKEOVER FAILED, never kill) — and there
# the spare still holds its unstaked identity, so the cost is availability only, never a
# double-sign. That is why the residual is ACCEPTED rather than engineered away: the INVARIANT
# below forbids the wrong fix (timer pets); this paragraph is why no fix is needed at all. The
# two levers (SETIDENTITY_TIMEOUT down, WatchdogSec up) remain E2E-gate material (§3.4),
# measured there, never asserted here.
# INVARIANT (load-bearing): a pet fires ONLY after an op completes — NEVER between an op's
# start and its completion — so a wedged admin call/curl stops the pet stream at its start and
# PID 1 fires after WatchdogSec: wedge detection IS the pets' absence. Do not "fix" a slow path
# by petting on a timer. COMPLETION includes a timeout return: rc 124/137 means `timeout`
# RETURNED — the monitor is alive and remediating — so every wedged-op branch pets BEFORE it
# escalates (hard stop / give-back escalate / unreachable-tier return); only an op that has
# not yet returned withholds pets.
_watchdog_pet() {
    _watchdog_active || return 0
    [[ "${_WATCHDOG_READY:-0}" -eq 1 ]] || return 0
    _sd_notify "WATCHDOG=1"
    return 0
}

# B1 (§2.2): READY=1 — sent ONLY after the first successful identity read (the startup wait
# loop's exit), plus the ONE documented HOLD exception (_consume_fence_markers). Enables the
# pets: WATCHDOG=1 is meaningless before the watchdog arms at READY.
_watchdog_ready() {
    _watchdog_active || return 0
    _WATCHDOG_READY=1
    _sd_notify "READY=1"
    log_info "[watchdog] READY=1 sent (first successful identity read) — WatchdogSec armed; per-op pets active"
    return 0
}

# B7.2: the one READY=1 outside the startup path and the HOLD exception - a REFUSED second copy (_single_instance_lock, flock status 77) under the armed unit. A Type=notify unit whose
# main process exits before READY=1 ends `failed` whatever the exit status, and `failed` dispatches OnFailure= - the real fence, on a validator that is perfectly healthy; after READY=1 an exit status the
# unit counts as success (SuccessExitStatus=3 in the monitor skeleton) ends it `inactive` with nothing dispatched (measured on systemd 255: systemd/README.md, "A refused second copy"). The refused copy
# calls this after its page and leaves at once: the watchdog arms at READY and this copy pets nothing. The same gate as every function of this block - nothing is sent outside the unit.
_watchdog_ready_refused() {
    _watchdog_active || return 0
    log_info "[watchdog] refused second copy: sending READY=1, then exit 3 (SuccessExitStatus=3 ends the unit as a clean stop; nothing is dispatched)"
    _sd_notify "READY=1"
    return 0
}

# B1 live-extension datagram. 60 s = 2× the wait-loop iteration's worst-case bound, derived:
# get_local_identity ≤ 8 (its own timeout) + _validator_pid ≈ 0 + _startup_phase_evidence ≤ 13
# (timeout -k 5, run bound 8 s) + sleep 5 = 26 s → ×2 = 52 → rounded UP to 60 (µs on the wire).
# The alert term (FF-1, fix round): the one-time H3 staked-unreachable alert (Telegram -m 10 +
# webhook -m 10 = 20 s bound) rides INSIDE a wait-loop iteration and is NOT in the 26 s base —
# uncorrected, an alert iteration that immediately FOLLOWS a one-iteration evidence flap
# composes to a 72 s EXTEND→EXTEND gap (the executed panel trace). The wait loop therefore
# re-sends EXTEND immediately BEFORE and immediately AFTER the alert (extend-after-bounded-op,
# mirroring per-op pets; both sends stay evidence-gated like every extension): pre-alert gap ≤
# flap 26 + sleep 5 + identity 8 + evidence 13 = 52 s < 60 (the pure-flap arithmetic),
# post-alert gap ≤ alert 20 + evidence 13 = 33 s < 60. Two CONSECUTIVE no-evidence probes
# still expire the deadline — that is the design (part-D (b)/(c): persistent no-evidence must
# time out into the fence), not a gap.
# Direction of the rounding, named: a too-SHORT deadline false-fences a healthy replaying
# validator (the §2.2 reboot brick — the exact bug live extension replaces); a too-LONG one
# delays a wedged start's fence by ≤ ~34 s, once, bounded — because a non-confirming iteration
# sends NOTHING at all (the deadline then simply expires).
_watchdog_extend_startup() {
    _watchdog_active || return 0
    _sd_notify "EXTEND_TIMEOUT_USEC=60000000"
    return 0
}

# B1: one wait-loop iteration's extension decision — extend iff POSITIVELY confirmed in
# startup/replay (process alive AND start-progress evidence); otherwise warn and send nothing
# (the deadline then expires into the fence path — the wait-loop call site carries the full
# part-D loop analysis). A separate helper so the wait-loop region stays sourceable bare in
# older seams (test_baseline_persistence P-e).
_watchdog_extend_if_starting() {
    _watchdog_active || return 0
    if [[ -n "$(_validator_pid)" ]] && _startup_phase_evidence; then
        _watchdog_extend_startup
    else
        log_warn "[watchdog] validator not positively in startup/replay — NOT extending the start timeout (a wedged start must time out into the fence path — §2.2)"
    fi
    return 0
}

# Watchdog-aware sleep for EVERY daemon sleep that can reach WatchdogSec: the ≥ 15 s sites
# (STARTUP_GRACE ×3, the primary's RECOVERY_CHECK_INTERVAL, the hard-stop re-verify) AND every
# main-loop/HOLD inter-cycle sleep (FF-B3/HOLD-B1, fix round: CHECK_INTERVAL/TURBO_INTERVAL
# are validated min-only — any legal operator value must be safe under the armed unit, so the
# inter-cycle sleep is CHUNKED rather than ceilinged). Under the armed unit a monolithic sleep
# ≥ WatchdogSec (30) starves the watchdog and false-fences a healthy, deliberately-idle
# monitor — so chunk to ≤ 10 s with a pet after each COMPLETED chunk (a chunk is a completed
# bounded op; the no-pet-mid-op invariant holds). OUTSIDE the unit: one plain `sleep`,
# byte-for-byte the old behavior — structural inertness.
_watchdog_sleep() {
    local _ws_left="$1" _ws_chunk
    if ! _watchdog_active; then
        sleep "$_ws_left"
        return 0
    fi
    case "$_ws_left" in ''|*[!0-9]*) sleep "$_ws_left"; return 0 ;; esac   # non-integer (no caller today) → plain
    while [[ $_ws_left -gt 0 ]]; do
        _ws_chunk=10
        [[ $_ws_left -lt 10 ]] && _ws_chunk=$_ws_left
        sleep "$_ws_chunk"
        _ws_left=$(( _ws_left - _ws_chunk ))
        _watchdog_pet
    done
    return 0
}

# §2.2 startup-phase evidence — BYTE-IDENTICAL twin of the FENCE's copy (systemd/
# failover-fence.sh; test_monitor_fence_integration asserts daemon↔fence byte-parity). ONE
# evidence definition at BOTH ends is load-bearing: the part-D dispatch-loop termination
# argument (see the wait-loop comment) holds only because what makes this daemon stop extending
# is exactly what makes the fence's third branch take the stop path on its next dispatch.
# agave-CLI-only (like the fence's copy): on a frankendancer box this probe fails → no
# extension → a long fd replay under the armed unit times out into the fence — consistent with
# the fence's documented fd-stop-only limitation (its header + systemd/README.md).
_startup_phase_evidence() {
    local out
    out=$(timeout -k 5 8 "$SOLANA_PATH/agave-validator" --ledger "$LEDGER_PATH" monitor 2>&1)
    # Word-anchored: 'restarting' contains 'starting' and is READY-node noise, NOT startup
    # evidence (the false-positive direction on this branch is 'do not fence'). With -i the
    # [^a-z] class is case-insensitive too, so 'Restarting' is equally excluded.
    printf '%s' "$out" | grep -qiE '(^|[^a-z])(starting|startup)'
}

# B1 marker freshness — BYTE-IDENTICAL twin of the FENCE's copy (systemd/failover-fence.sh;
# test_monitor_fence_integration asserts the daemon↔fence byte-parity — a future divergence is
# a suite-visible parity break, deliberately: same-boot semantics must mean the same thing at
# BOTH ends, or one end honors a marker the other ignores).
_marker_same_boot() {
    local f="$1" up now boot mt
    up=$(awk '{ print int($1) }' "${FENCE_PROC_ROOT:-/proc}/uptime" 2>/dev/null)
    case "$up" in ''|*[!0-9]*) return 1 ;; esac
    now=$(date +%s 2>/dev/null)
    case "$now" in ''|*[!0-9]*) return 1 ;; esac
    boot=$(( now - up ))
    mt=$(stat -c %Y "$f" 2>/dev/null)                              # GNU/busybox stat (deploy hosts)
    case "$mt" in ''|*[!0-9]*) mt=$(stat -f %m "$f" 2>/dev/null) ;; esac   # BSD stat (macOS harness)
    case "$mt" in ''|*[!0-9]*) return 1 ;; esac
    [[ "$mt" -lt $(( boot + 60 )) ]] && return 1
    return 0
}

# ── §2.2 marker consumption (Block 5.2 part C) ── called right after the single-instance lock in
# startup_checks (HOLD-1, fix round; that lock's refusal exits 3 after READY=1, a clean stop that never
# reaches the fence) — after the env is loaded, BEFORE every other fatal startup gate
# (binary/keypair/one-arm/numeric/vote-liveness) and the validator wait, deliberately:
#   - a fenced-STOPPED node's identity is unreadable forever, so the wait loop would spin and
#     the HOLD page would never fire if this ran later;
#   - ANY other fatal startup refusal that preceded this call would, on a fenced node under the armed
#     unit, loop monitor-exit → `failed` → OnFailure → fence-breaker → restart-monitor →
#     exit… forever (unbounded: StartLimitIntervalSec=0), paging or journal-spamming each pass;
#     entering HOLD first parks the node loudly instead, and the operator's post-recovery
#     restart re-runs every gate against the recovered state. This function needs only
#     FENCE_MARKER_DIR + the alert channels (STAKED_PUBKEY is guarded with :-unknown), so
#     running it first is sound.
# The page-only twin's marker (fenced-page-only) is deliberately IGNORED (§2.3: written by a
# DIFFERENT script in the un-armed state — never an input to the two-outcome state machine).
# NO marker → two [[ -e ]] tests and return: zero behavior change (assertable, asserted).
_consume_fence_markers() {
    local _m_stop="$FENCE_MARKER_DIR/fenced-stopped" _m_dem="$FENCE_MARKER_DIR/fenced-demoted" _hold_now _last_hold_page _hold_iv
    if [[ -e "$_m_stop" ]]; then
        if _marker_same_boot "$_m_stop"; then
            # §2.2 HOLD: the fence stopped — or, claim-more, could not VERIFY it stopped — the
            # validator THIS boot. Run NO takeover/recovery/self-fence logic; page CRITICAL,
            # re-page through ALERT_THROTTLE, poll the marker, and KEEP PETTING: a HOLD monitor
            # is alive and looping, and not petting would re-fire the fence against an
            # already-fenced node in a loop.
            log_error "[fence-marker] fenced-stopped (same boot) — HOLD: no monitoring logic runs; awaiting operator ($(head -1 "$_m_stop" 2>/dev/null))"
            alert "fenced-stopped — awaiting operator; unmask+start ONLY after confirming no spare holds the identity; clear ${FENCE_MARKER_DIR}/fenced-stopped to resume" "${STAKED_PUBKEY:-unknown}" "FENCED (stopped) — MONITOR IN HOLD 🚨"
            # The ONE documented exception to the B1 READY gate (READY only after an identity
            # read): the validator here is INTENTIONALLY down, so an identity read can never
            # succeed — without READY the unit's start would time out → `failed` → OnFailure →
            # the fence dispatches again, forever. READY in HOLD claims only "the monitor is
            # up, parked"; it claims nothing about the validator.
            # This implemented HOLD (READY=1 + continuous pets + throttled re-page) SUPERSEDES
            # addendum §2.2's ORIGINAL wording ("no watchdog re-arm, one CRITICAL page,
            # quiet") — ratified in the Block 5.2 spec (part C1): the original wording IS the
            # start-timeout → `failed` → OnFailure → re-fence loop this exception prevents,
            # and a pre-READY operator-clear exit 0 would land as a Type=notify "protocol"
            # failure → OnFailure → the fence re-writes fenced-stopped, silently undoing the
            # operator's clear.
            if _watchdog_active; then
                _WATCHDOG_READY=1
                _sd_notify "READY=1"
            fi
            # HOLD runs BEFORE numeric validation (marker consumption precedes every fatal
            # gate — HOLD-1), so sanitize the loop interval locally: garbage → 5.
            _hold_iv="${CHECK_INTERVAL:-5}"
            case "$_hold_iv" in ''|*[!0-9]*) _hold_iv=5 ;; esac
            _last_hold_page=$(mono_now)
            while [[ -e "$_m_stop" ]]; do
                heartbeat_ping   # the dead-man's switch stays live — observability, not monitoring logic
                _watchdog_pet    # a missed pet here would re-dispatch the fence in a loop
                _hold_now=$(mono_now)
                if [[ $(( _hold_now - _last_hold_page )) -ge ${ALERT_THROTTLE:-600} ]]; then
                    _last_hold_page=$_hold_now
                    alert "fenced-stopped — STILL awaiting operator; unmask+start ONLY after confirming no spare holds the identity; clear ${FENCE_MARKER_DIR}/fenced-stopped to resume" "${STAKED_PUBKEY:-unknown}" "FENCED (stopped) — MONITOR IN HOLD 🚨"
                fi
                _watchdog_sleep "$_hold_iv"   # FF-B3/HOLD-B1 (fix round): chunked under the armed unit — a legal CHECK_INTERVAL ≥ ~28 s must not starve WatchdogSec inside HOLD (plain sleep un-armed)
            done
            # Marker cleared by the operator → EXIT 0, deliberately not continue: a fresh start
            # re-runs EVERY startup check (keys, one-arm state, timing gates, the validator
            # wait) against the RECOVERED state — resuming mid-startup here would carry checks
            # validated against the pre-fence world. The unit is Restart=no: restarting the
            # monitor is the operator's explicit recovery step, not PID 1's.
            log_info "[fence-marker] fenced-stopped cleared by the operator — exiting 0 for a clean restart (Restart=no: restart the monitor as part of recovery)"
            alert_info "✅ fenced-stopped marker cleared — monitor exiting; restart it (systemctl start) to resume monitoring with fresh startup checks"
            exit 0
        fi
        # STALE (pre-boot) stopped marker: the host rebooted since the fence wrote it — nothing
        # it claims about "stopped" still holds, and the fence's own breaker no longer honors
        # stale markers. Same-boot semantics, BOTH ends — an asymmetry here would let one end
        # honor what the other ignores. Page once, monitor normally. The file is deliberately
        # NOT deleted (operator evidence; the page says clearing it is safe).
        # HOLD-3 (fix round): re-check existence first — the marker can VANISH between the
        # [[ -e ]] above and the freshness stat (an operator's clear mid-check lands here via
        # _marker_same_boot's failed stat), and paging "stale marker present — clearing it is
        # safe" about a file that no longer exists would lie. Vanished → silent normal startup
        # (exactly what the clear intended).
        if [[ -e "$_m_stop" ]]; then
            log_warn "[fence-marker] STALE fenced-stopped marker (pre-boot mtime) — ignoring; monitoring normally (same-boot semantics, both ends)"
            alert_warn "⚠️ stale fenced-stopped marker from a previous boot under ${FENCE_MARKER_DIR} — clearing it is safe; monitoring normally"
        fi
    fi
    if [[ -e "$_m_dem" ]]; then
        # §2.2: fenced-demoted, ANY age — a demoted marker only ever means "the fence demoted a
        # running validator", and normal monitoring re-verifies the running state immediately,
        # so marker freshness adds nothing here. Demoted-holder monitoring IS the existing main
        # loop (the UNSTAKED branch); this block owns only the marker's LIFECYCLE — cleared by
        # the monitor on its FIRST CLEAN CYCLE (the §2.2 contract), i.e. the first main-loop
        # cycle whose identity read succeeds (the hunk after the unreachable check).
        log_info "[fence-marker] fenced-demoted present ($(head -1 "$_m_dem" 2>/dev/null)) — normal demoted-holder monitoring; marker clears on the first clean cycle (§2.2)"
        alert_info "ℹ️ fence outcome: fenced-demoted — the fence demoted the validator (running, unstaked); monitoring resumes, marker clears on the first clean cycle"
        _fence_demoted_pending=1
    fi
    return 0
}
# ── [watchdog] end shared block ──

# v0.7 (Block 6.1): the [proof-gate] role adapter — deliberately OUTSIDE the byte-identical
# block below (the _rot_graceful_demote pattern: role facts stay per-daemon, the shared block
# stays byte-identical). The STANDBY daemon IS the spare posture: it owns attempt_takeover,
# the take path Block 6.4 wires the gate in front of.
_proof_role_is_spare() { return 0; }

# ── [proof-gate] spare-side relinquish-proof gate skeleton — BYTE-IDENTICAL in both daemons (test_proof_gate) ──
# v0.7 (Block 6.1, BLOCK6-PLAN §0/§5): the gate that will stand in front of the STAKED mutation
# on the ARMED spare. COST MODEL (reviewer condition 1, binding for the whole block): Block 6's
# worst outcome is DOUBLE-SIGN — the spare taking while the holder is alive — so every ambiguity
# below fails toward NOT-TAKING and toward REFUSING (the inverse of Block 5's availability-first
# calculus). NOT WIRED into any take path in this slice (wiring is 6.4, the Block-5 skeleton
# pattern): every function here exists, is unit-tested, and is INERT everywhere today —
# armed-gated (first-line `_watchdog_active || return 0`) AND role-gated (_proof_role_is_spare,
# the per-daemon adapter defined just above this block — the _rot_graceful_demote pattern), so
# un-armed hosts see ZERO behavior change (census-asserted in test_proof_gate, not prose).
# PER-PROVIDER FLOORS [6.0-COND-1]: the gate imposes NO floor of its own — a floor is a
# property of what each proof STANDS ON, so floors live in the providers (6.2 verified-demote:
# its own DELTA hold + post-proof re-sample, NOTHING of W+B — it stands on a positive
# observation that the demoted state is live NOW, the polarity inversion G2 exists for; 6.3
# watchdog-elapsed: the token-derived elapsed_floor — it stands on time, the WEAKEST of the
# three evidence kinds, its chain made longer BY CONSTRUCTION: elapsed_floor < TAKEOVER_DELAY
# is REFUSED at intake and re-asserted in _derive_proof_floors — never presumed). A
# global floor would punish the stronger proof with the longer wait and would move the
# live-tested un-armed 60 s path; TAKEOVER_DELAY is untouched by the whole block — it stays the
# un-armed path's own constant.
PROOF_STATE_DIR="${PROOF_STATE_DIR:-/var/lib/solana-failover}"   # MUST match failover-arm.sh ARM_STATE_DIR (the spare arm stores pairing-token there — the FENCE_MARKER_DIR precedent: one canonical dir, env-overridable as the test seam)

_proof_providers=""          # registered proof-provider fns, space-separated (6.2 registers verified-demote, 6.3 watchdog-elapsed; a future holder→spare channel lands here without touching the gate). empty registry — the gate REFUSES (fail toward not-taking).
_proof_provider_labels=""    # human provider names parallel to the registry (registration appends both) — the PAIRED posture prints MEASURED registry content, never a remembered claim (v0.7 Block 6.2)
_proof_last_verdict=""       # the last structured verdict the gate consumed/minted — one k=v| line, never a boolean (§3a.1/[rev3/№7])
_proof_token_st=""           # _proof_token_scan result: none|invalid|page-only|ok
_proof_token_gen=""          # parsed token fields (valid only when _proof_token_st is ok/page-only)
_proof_token_w=""
_proof_token_b=""
_proof_token_fence=""
_proof_unpaired_why=""       # _proof_unpaired_scan result ("" = paired ok)
_proof_floor_why=""          # _derive_proof_floors failure reason ("" = floor converged); names the non-converging/overflowed floor for the §2.7 page

# crc helper — BYTE-PARITY with failover-arm.sh's _pairing_crc (test_proof_gate cmp's all three
# copies): the 5.3 token emission's exact mechanics (`cksum | awk`; INTEGRITY, not security).
# The arm EMITS through its copy and the intake VERIFIES through it; this copy re-verifies at
# every read. A reimplementation here would let parse and emit drift — the S-1 twin class.
_pairing_crc() { printf '%s' "$1" | cksum 2>/dev/null | awk '{print $1}'; }

# one k=v field from a |-separated record (token line or verdict record) — the house `field`
# idiom (tests/lib/harness.sh field() speaks the same shape).
_proof_field() { printf '%s' "$1" | tr '|' '\n' | grep "^$2=" | head -1 | cut -d= -f2-; }

# _proof_token_scan — classify the STORED pairing token into _proof_token_st (none | invalid |
# page-only | ok) and fill _proof_token_gen/_w/_b/_fence/_line (variables, not echo: callers need the
# fields in THIS shell — a $()-captured classifier would strand them in a subshell; _line is the
# exact classified line, set once the crc and the canonical fields verify — watchdog-elapsed keys
# its token adoption on it, 6.3 fix round 2 R4). The token
# is the 5.3 emission's exact shape: v0.7|gen=N|watchdog=W|relinquish_bound=B|fence=F|host=H|crc.
# crc re-verified at EVERY scan (claim=check: the intake verified at store time, but a file can
# rot on disk like any other; an unverifiable token is an INVALID token → the loud unpaired
# posture, never a silently-derived floor). fence=page-only is a VALID pairing that buys
# NOTHING on the time path (page-only relinquishes nothing — it pages), classified apart so the
# posture text can say why.
_proof_token_scan() {
    local _pts_f="$PROOF_STATE_DIR/pairing-token" _pts_line _pts_crc _pts_payload _pts_gen _pts_w _pts_b _pts_fence
    _proof_token_st=""; _proof_token_gen=""; _proof_token_w=""; _proof_token_b=""; _proof_token_fence=""; _proof_token_line=""
    if [[ ! -f "$_pts_f" ]]; then _proof_token_st="none"; return 0; fi
    _pts_line=$(head -1 "$_pts_f" 2>/dev/null)
    case "$_pts_line" in "v0.7|gen="*) : ;; *) _proof_token_st="invalid"; return 0 ;; esac
    _pts_crc="${_pts_line##*|}"; _pts_payload="${_pts_line%|*}"
    case "$_pts_crc" in ''|*[!0-9]*) _proof_token_st="invalid"; return 0 ;; esac
    [[ "$(_pairing_crc "$_pts_payload")" == "$_pts_crc" ]] || { _proof_token_st="invalid"; return 0; }
    _pts_gen=$(_proof_field "$_pts_line" gen); _pts_w=$(_proof_field "$_pts_line" watchdog)
    _pts_b=$(_proof_field "$_pts_line" relinquish_bound); _pts_fence=$(_proof_field "$_pts_line" fence)
    # M4 (Block 6.3 fix round): the ONE canonical-integer validator — the arm EMITS canonical fields
    # (a counter, an arithmetic sum, the unit's WatchdogSec), so a leading-zero or overlong field is a
    # hand edit or a forgery: INVALID, never normalized. `10#` alone would still WRAP a 20-digit field
    # modulo 2^64 (e.g. watchdog=2^64+30 reads as 30 — a floor derived from bounds the token does not
    # carry), which the convergence backstop below cannot always see.
    _canon_uint "$_pts_gen" || { _proof_token_st="invalid"; return 0; }
    _canon_uint "$_pts_w"   || { _proof_token_st="invalid"; return 0; }
    _canon_uint "$_pts_b"   || { _proof_token_st="invalid"; return 0; }
    _proof_token_gen=$((10#$_pts_gen)); _proof_token_w=$((10#$_pts_w)); _proof_token_b=$((10#$_pts_b))
    _proof_token_fence="$_pts_fence"; _proof_token_line="$_pts_line"
    case "$_pts_fence" in
        real)      _proof_token_st="ok" ;;
        page-only) _proof_token_st="page-only" ;;
        *)         _proof_token_st="invalid" ;;
    esac
    return 0
}

# _proof_unpaired_scan — sets _proof_unpaired_why from a fresh token scan ("" = paired ok, i.e.
# a valid fence=real token). Everything else is the §2.7 unpaired posture, with the reason.
_proof_unpaired_scan() {
    _proof_token_scan
    case "$_proof_token_st" in
        ok)        _proof_unpaired_why="" ;;
        none)      _proof_unpaired_why="no pairing token stored" ;;
        page-only) _proof_unpaired_why="token fence=page-only — page-only relinquishes nothing" ;;
        *)         _proof_unpaired_why="stored pairing token invalid (crc/shape)" ;;
    esac
    return 0
}

# ── _derive_proof_floors — THE derivation site (§3a.3: derived, not configured) ────────────────
# ONE site per daemon (twin): NO other script re-declares elapsed_floor / MARGIN_ELAPSED /
# N_HEAD / ELAPSED_HEAD_GAP_MAX / ELAPSED_RATE_MIN_SPAN — test_proof_gate censuses the assignment sites (the N-is-all rule
# applied to constants, allowlist style). Armed-only and token-fed: the floors exist ONLY when a valid
# fence=real token is stored — the right to use time as proof is exactly what attestation buys
# (the condition-4 comment at the gate below). G2's DELTA does NOT live here — it is 6.2's,
# per-provider (a positive-observation hold; no W+B component).
_derive_proof_floors() {
    _watchdog_active || return 0
    _proof_token_scan
    _proof_floor_why=""
    [[ "$_proof_token_st" == "ok" ]] || { _proof_floor_why="no valid fence=real pairing token (state=${_proof_token_st})"; return 1; }
    # MARGIN_ELAPSED — the slack between the elapsed floor and W+B. It IS the staleness
    # allowance the independent-head cross-check enforces: the two are COUPLED BY DERIVATION
    # (N_HEAD below is computed FROM this value), so raising the staleness tolerance visibly
    # raises the floor — never one without the other.
    MARGIN_ELAPSED=10
    # elapsed_floor = W + B + MARGIN_ELAPSED (=100 at the shipped W=30/B=60): the
    # watchdog-elapsed provider's floor — silence measured on the spare's mono clock must reach
    # this before attested time counts as proof (consumed by the [elapsed-provider] region, 6.3 — it
    # READS the three values below and never re-derives them).
    elapsed_floor=$(( _proof_token_w + _proof_token_b + MARGIN_ELAPSED ))
    # N_HEAD [6.0-COND-3] — derived from what the cross-check GUARDS, never from B: a liveness
    # view lagging the true head by X seconds freezes the spare's last-seen-liveness stamp, so
    # measured silence OVERSTATES true silence by <= X + τ (τ below); soundness of the elapsed floor
    # needs measured - X - τ >= W + B, i.e. X <= MARGIN_ELAPSED - 1 s with τ BUDGETED (Block 6.3.1).
    # N_HEAD = slots(MARGIN_ELAPSED - 1) = 2.5 slots/s x (MARGIN_ELAPSED - 1) (integer form
    # (MARGIN - 1)*5/2 = 22 slots; 25 before 6.3.1, with τ unbudgeted — the floor stays 100: a TIGHTENING,
    # which is allowed; loosening N_HEAD alone is not, below). 2.5 slots/s (400 ms slots) is an ASSUMED
    # rate — a floor below the real one, not a model of it: mainnet MEASURED ~3.7 slots/s on 2026-09-26
    # (docs/SAFETY.md, 'Slot time'), so 22 slots is ~5.9 s there — STRICTER than its 9 s derivation (more
    # blind reads: availability, never a take). A SLOWER cluster stretches N_HEAD slots past the budget in
    # SECONDS (22 slots at 2.0 slots/s are 11 s against 9 s). [elapsed-rate] (6.3.1) NARROWS that and does not
    # close it (6.3.1 fix round 1, the panel's CC-1/AV-1/T2/L2 — the earlier "never more than MARGIN_ELAPSED -
    # 1 seconds of chain at a mint" is retracted): the provider measures ONE head (this spare's own confirmed
    # head, the [own-view] samples) at two TIMES across its silence span and ABSTAINS (blind) when that head
    # AVERAGED < 2.5 slots/s over the span. It does NOT bound a slowdown late in the span (N_HEAD's slots are
    # counted at the rate of the last ~22 slots, which a >= 100 s average does not bound), a SHRINKING own lag
    # (a spare catching up adds the lag it sheds to Δslot) or a confirmation HOLD at the anchor sample (the held
    # slots add to Δslot): at a mint N_HEAD's slots CAN be more than MARGIN_ELAPSED - 1 seconds of chain — the
    # slow-cluster residual stands, named with its executed worlds in docs/SAFETY.md ('Slot time'). (The two
    # heads of ONE evaluation — the payload's cluster-max and the own processed getSlot, <= 1 s apart by
    # [elapsed-gap] — give a LAG, not a rate.) Lag beyond N_HEAD SLOTS reads as BLIND (wait) — availability,
    # never a take.
    # The other terms of "measured - true", named (6.3 fix round, M2 — they are NOT absorbed
    # through MARGIN_ELAPSED: MARGIN drives N_HEAD, and N_HEAD is never loosened — pre-reg. (b)):
    #   δ — the START stamp's lead over the observation it stands for. A start stamped BEFORE the
    #       read that established it leads that answer by the read's latency (one T2 curl -m 10
    #       timeout + a 7 s pet + a slow T3 answer ≈ 27 s — the F2 red: minted with true silence
    #       86 s < W+B 90 s). Every seam writer of the start now stamps AFTER the answer arrived,
    #       so δ <= 0 by construction: measured can only UNDERSTATE the silence at the start end.
    #   τ — mono_now's truncation to whole seconds: a difference of two stamps can exceed the
    #       elapsed time by < 1 s. BUDGETED (Block 6.3.1, the reviewer's decision): the 1 s taken off
    #       MARGIN_ELAPSED in N_HEAD's derivation above, so X (<= 22 slots / 2.5 slots/s = 8.8 s) + τ
    #       (< 1 s) stays under MARGIN_ELAPSED AT the assumed rate or faster; [elapsed-rate] refuses a slower
    #       span AVERAGE only (the slow-cluster residual above).
    # [6.3 reviewer pre-registration, recorded here BEFORE anyone is under pressure] N_HEAD may
    # NOT be loosened alone. 22 slots (25 before 6.3.1) is ~9 s of chain — tight for public RPC, and Block 10 may
    # well measure vantages failing this cross-check with takeovers starving. The correct response
    # is then to raise MARGIN_ELAPSED, which raises the elapsed floor WITH it through the line
    # below; relaxing N_HEAD on its own would buy availability by silently widening the staleness
    # a sound floor must exclude. The coupling IS the property this derivation exists for —
    # decoupling it under availability pressure is the most natural and the most wrong move.
    N_HEAD=$(( (MARGIN_ELAPSED - 1) * 5 / 2 ))
    # ELAPSED_HEAD_GAP_MAX (6.3 fix round 2, R3 — FX-2) — the most MONO seconds watchdog-elapsed's
    # head read may land after its payload read, measured op to op (each stamp taken right after its
    # op's post-op pet, so the span holds the head read's pet, the LOCAL getSlot and a few string
    # ops), for its two-sided head compare to mean anything: the bank advances while the gap runs,
    # so a gap of g seconds shifts that compare by the slot rate x g. DERIVED: a pet (one socat
    # datagram under `timeout`) and a LOCAL getSlot (a loopback curl) are each milliseconds on a
    # healthy host — MEASURED 4 ms and 4-5 ms (20 runs each, docker bash:5.2 on the test box, a
    # local responder standing in for the node) — so the true span is well under 1 s; mono_now
    # truncates both stamps to whole seconds, so a true span under 1 s MEASURES 0 or 1 — a bound of
    # 0 would blind a healthy host at every second boundary it straddles, so 1 is the smallest bound
    # that never blinds a healthy host. A measured span <= 1 s is a true span < 2 s (< 5 slots at
    # the assumed 2.5 slots/s, < 7.4 at the measured ~3.7); 2 or more — a stalled pet, a slow or
    # timed-out local read (the house bound-counting: pet 7 + curl -m 5 = 12 s) — reads BLIND:
    # availability, never a take. Deliberately NOT derived from MARGIN_ELAPSED: it bounds a gap
    # between two reads, not the view's staleness. What the gap does NOT cover — the payload read's
    # own pet and parse, which run inside the sampler before the first stamp — is named in
    # [elapsed-provider].
    ELAPSED_HEAD_GAP_MAX=1
    # ELAPSED_RATE_MIN_SPAN (Block 6.3.1, D4 e) — the shortest own-head span over which [elapsed-rate] may
    # certify the rate at all. Its bound is the ABSTAINING one: the span runs from the anchor sample's PRE
    # stamp to the latest sample's POST stamp, so the true time between the two snapshots is < Δt + 1 s
    # (mono_now truncates), hence rate_true > Δslot / (Δt + 1), and ">= 2.5 slots/s" is certified iff
    # 2·Δslot >= 5·(Δt + 1). Below a minimum span that verdict would be quantization and confirmation jitter,
    # not rate: a HEALTHY confirmed head may be held back by up to the 22-slot budget ([own-view] OWN_HEAD_H)
    # at the latest end and the truncation costs up to 1 s, so at the MEASURED mainnet ~3.7 slots/s the bound
    # needs 3.7·(Δt − 1) − 22 >= 2.5·(Δt + 1), i.e. Δt >= (3.7 + 22 + 2.5) / 1.2 = 23.5 → 24 s. Below it:
    # BLIND (abstain). At a mint the span is the silence span itself (>= the floor), so this binds only when
    # the anchor came late. The derivation budgets the 22-slot hold at the LATEST end (the abstaining
    # direction) and never at the ANCHOR end (the certifying direction): a hold at the anchor sample adds its
    # slots to Δslot (the slow-cluster residual above). Named cost of the conservative bound: a SMOOTH own head
    # at exactly the assumed 2.5 slots/s is not certified (Δslot = 2.5·Δt < 2.5·(Δt + 1)) — watchdog-elapsed
    # abstains there; the same rate with the confirmed head held 10 slots more than usual around the anchor
    # sample certifies (docs/SAFETY.md, 'Slot time').
    ELAPSED_RATE_MIN_SPAN=24
    # convergence backstop [6.0-COND-1] (panel L-1): in honest arithmetic the floor W+B+MARGIN is
    # ALWAYS > 0 and >= W and >= B (W,B >= 0, MARGIN > 0), so a violation PROVES 64-bit integer
    # overflow — a token whose watchdog (or bound) is large enough that the sum wrapped past 2^63.
    # BOTH wrap directions are fatal and BOTH fail toward NOT-TAKING: a non-positive floor makes the
    # 6.3 predicate `measured_silence >= floor` true for ANY silence incl. 0 (take-on-no-silence,
    # the double-sign), and a floor that no longer dominates its own inputs is the "never converges
    # = broken gate" the plan pre-registered against. Correct REGARDLESS of the arm ceiling (defense
    # in depth): a token planted straight on disk, or fed from any future env source, that bypassed
    # intake still fails safe HERE. On failure the floor is INVALID → return non-zero;
    # _proof_startup_check routes to the §2.7 unpaired posture + a CRITICAL page that names the
    # non-converging floor, NEVER a healthy PAIRED line.
    if [[ $elapsed_floor -le 0 || $elapsed_floor -lt $_proof_token_w || $elapsed_floor -lt $_proof_token_b ]]; then
        _proof_floor_why="derived watchdog-elapsed floor ${elapsed_floor} did not converge (watchdog=${_proof_token_w}, relinquish_bound=${_proof_token_b}, margin ${MARGIN_ELAPSED}) — arithmetic overflow: the floor must be > 0 and >= watchdog and >= relinquish_bound"
        return 1
    fi
    # floor-vs-timer MINIMUM backstop (6.1 reviewer condition; defense in depth like the
    # convergence assert above — the intake refuses this pairing at P5, so reaching here means
    # the token bypassed intake, the daemon was re-configured after pairing, or a future feed
    # skipped the ceremony): arming must never make the spare FASTER to take than not-arming.
    # watchdog-elapsed stands on time — the WEAKEST of the three evidence kinds — so its floor
    # must be >= the un-armed timer path's TAKEOVER_DELAY by construction, not by presumption.
    # A non-numeric/unset TAKEOVER_DELAY is cannot-verify -> invalid floor (fail toward
    # NOT-TAKING; on the holder-role daemon the section-2.7 consumer is role-gated, so an
    # invalid floor stays inert data there).
    local _pdf_delay
    _pdf_delay="${TAKEOVER_DELAY:-}"
    case "$_pdf_delay" in ''|*[!0-9]*)
        _proof_floor_why="cannot check the elapsed floor against the un-armed timer path: TAKEOVER_DELAY='${_pdf_delay:-unset}' is not numeric (cannot-verify fails toward NOT-TAKING)"
        return 1
    ;; esac
    if [[ $elapsed_floor -lt $((10#$_pdf_delay)) ]]; then
        _proof_floor_why="derived elapsed_floor ${elapsed_floor}s is SHORTER than the un-armed timer path TAKEOVER_DELAY=${_pdf_delay}s (watchdog=${_proof_token_w}, relinquish_bound=${_proof_token_b}, margin ${MARGIN_ELAPSED}) — arming must never make the spare FASTER to take than not-arming; the intake refuses this pairing, so this token bypassed intake or the delay changed after pairing"
        return 1
    fi
    return 0
}

# ── require_relinquish_proof — the gate shell (BLOCK6-PLAN §0) ─────────────────────────────────
# THE CONDITION-4 COMMENT (at the gate, where the temptation lives): attestation buys exactly
# ONE thing — the RIGHT to use time as proof, at the bounds the token carries. The token is
# pairing METADATA, not holder state: it says the holder was ARMED with (watchdog,
# relinquish_bound, fence=real) at pairing generation N; it does NOT say the fence is alive NOW
# (rot is invisible to the spare by design, §2.1 — the holder self-enforces via [fence-rot]).
# The tempting shortcut — "we are paired, therefore the holder is v0.7, therefore its watchdog
# will fence it" — is CLOSED here: pairing speaks of configuration at generation N, never of
# what that box is doing now.
# Consumes/mints a STRUCTURED verdict, never a boolean (§3a.1/[rev3/№7]) — one k=v| line:
#   proven= provider= observation_id= vantage= obs_since= blind_until= observed_at=
# where vantage/obs_since/blind_until are the Block-3 freshness triple fed FROM the existing
# seam globals (_liveness_first_provider / _liveness_obs_since / _last_blind_end — NO second
# freshness system; suites read the triple ONLY via dump_freshness, the S-1 twin-drift rule)
# and observed_at is a MONO stamp of the LAST read the verdict rests on (0 = none).
# Returns: 0 = accepted proof — or the gate does not exist behaviorally (un-armed / non-spare:
# v0.6.x take semantics unchanged, zero new reads, zero new refusals); 1 = REFUSED (no accepted
# proof → no take); 2 = BYPASSED (ALLOW_UNFENCED_TAKEOVER=true, the existing double-opt-in
# lever) — a DISTINCT outcome so the 6.4 wiring inherits the per-take scream point without
# redesign: the CRITICAL page fires HERE at the bypass itself (§2.6 every-start-scream class;
# the every-START half lives in _proof_startup_check). 6.4 must case on 2 explicitly — a bare
# `|| return 1` would read bypassed as refused (safe direction, but not the lever's contract).
require_relinquish_proof() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    local _rrp_prov _rrp_v _rrp_n=0 _rrp_posture
    if [[ "${ALLOW_UNFENCED_TAKEOVER:-false}" == "true" ]]; then
        _proof_last_verdict="proven=bypassed|provider=operator-override|observation_id=|vantage=${_liveness_first_provider:-}|obs_since=${_liveness_obs_since:-0}|blind_until=${_last_blind_end:-0}|observed_at=$(mono_now)"
        alert "ALLOW_UNFENCED_TAKEOVER=true — this take BYPASSES the relinquish-proof gate (no proof the holder relinquished; double-sign risk). Unset the lever unless this is a deliberate, temporary override." "${STAKED_PUBKEY:-unknown}" "PROOF GATE BYPASSED 🚨"
        return 2
    fi
    for _rrp_prov in $_proof_providers; do
        _rrp_n=$((_rrp_n + 1))
        _rrp_v=$("$_rrp_prov") || _rrp_v=""
        [[ -n "$_rrp_v" ]] || continue
        _proof_last_verdict="$_rrp_v"
        if [[ "$(_proof_field "$_rrp_v" proven)" == "yes" ]]; then
            log_info "[proof-gate] relinquish proof ACCEPTED — provider=$(_proof_field "$_rrp_v" provider) observation=$(_proof_field "$_rrp_v" observation_id) (the freshness age bound is enforced at the MUTATION EDGE by _proof_age_edge_check, not here)"
            return 0
        fi
    done
    # no provider proved. claim=check on the posture text: the §2.7 line describes the UNPAIRED
    # posture and prints the MEASURED registry (6.3 fix round, X4 — never the remembered
    # "verified-demote ONLY" on a spare where G2 is not even configured); a PAIRED spare that
    # merely lacks a proof gets the factual variant instead.
    _proof_token_scan
    if [[ "$_proof_token_st" == "ok" ]]; then
        _rrp_posture="holder attested (token gen=${_proof_token_gen}) but no registered provider proved relinquish"
    else
        _rrp_posture="proof providers: $(_proof_unpaired_registry) — holder not attested; silence-based take disabled — upgrade/pair the holder (arm prints the token)"
    fi
    _proof_last_verdict="proven=no|provider=none|observation_id=|vantage=${_liveness_first_provider:-}|obs_since=${_liveness_obs_since:-0}|blind_until=${_last_blind_end:-0}|observed_at=0"
    log_warn "[proof-gate] REFUSE: no accepted relinquish proof — MEASURED: providers registered=${_rrp_n}, proven verdicts=0; REQUIRED: >=1 accepted proof (fail toward NOT-TAKING). ${_rrp_posture}"
    return 1
}

# ── _proof_age_edge_check [6.0-COND-2] — verdict freshness enforced AT THE MUTATION EDGE ───────
# Designed to sit AFTER _fresh_proof_recheck and the own-view veto, INSIDE the span the A8 rule governs
# (no network, no alerts; one bounded local veto read allowed — Block 6.3.1), immediately before
# set-identity (wiring is 6.4) — a clock-only (mono) comparison, because the recheck itself
# reads the network and an acceptance-time check would leave the proof up to
# PROOF_MAX_AGE + R_worst old at set-identity.
#
# PROOF_MAX_AGE — DERIVED, not picked (the [6.0-COND-2] verdict→mutation arithmetic), from a
# census of EVERY read between verdict acceptance and set-identity in the CURRENT standby take
# path (attempt_takeover → take_staked_identity → _fresh_proof_recheck → mutation; the slice-5
# A8 census held zero network after the recheck's return-0; since Block 6.3.1 the rule reads: no network,
# no alerts; one bounded local veto read allowed — re-derived below):
#   R_worst — the edge-REACHABLE worst of the ONE read in the span (before 6.3.1), the recheck's sampler
#   call (get_staked_liveness_sample), under the ARMED unit (the gate only exists armed):
#       2 x curl -m 10                    = 20 s   (T2 full timeout + T3 slow SUCCESS; a
#                                                   both-timeout run ABORTS the recheck, so the
#                                                   edge is never reached on that path)
#       2 x per-op pet (timeout -k 2 5)   = 14 s   (5 s + 2 s kill-grace each, the house
#                                                   bound-counting)
#       parse/clock glue (3 jq + mono_now) =  2 s
#                                  R_worst = 36 s
#   acceptance_slack (gate-accept → recheck entry: tier_summary string glue; bounded ops
#   censused ZERO)                          =  3 s
#   margin (scheduler/load headroom, ~28 % of the 39 s worst reachable span, rounded to land
#   the budget on a round figure; rounding UP loosens the budget — the unsafe direction — by
#   < 1 s, absorbed by the composition below) = 11 s
#   PROOF_MAX_AGE = 36 + 3 + 11             = 50 s
# RE-DERIVED at Block 6.3.1 (the 6.1 "D4" arithmetic redone, PROOF_MAX_AGE NOT changed): the span now
# holds a SECOND read after the recheck — the own-view veto ([own-view] _own_view_veto: ONE LOCAL_RPC
# batch, curl -m 2, then its per-op pet): its worst = 2 s + a 7 s pet + ~1 s of parse glue (3 jq on a
# two-member batch + 2 mono_now) = 10 s, so R_worst = 36 + 10 = 46 s and the worst REACHABLE span is
# acceptance slack 3 + 46 = 49 s <= 50 — it still converges, by 1 s (it was 11 s). The healthy path gains
# milliseconds (a loopback read + a datagram pet): still ≈ 2–4 s at the edge. Reported, not changed: the
# margin is now 1 s; per-provider ages are 6.4's blocker D1 (watchdog-elapsed's worst evaluation below —
# 74 s at the edge before this read — gains the same 10 s). PLACEMENT, for 6.4: each take function reads a
# PRE-TAKE own-head sample (curl -m 2 + its pet: 9 s worst) BEFORE the recheck; 6.4's gate must sit AFTER
# that sample — placed before it, the span is 3 + 9 + 46 = 58 s > 50 and does not converge.
# FIX ROUNDS 1-3 (PROOF_MAX_AGE NEVER changed): fix round 1 (R3) had the recheck ask the PINNED vantage first
# (R_worst 19 s: the span 3 + 19 + 10 = 32 s, gate-first 41 s) and so skipped a recovered TIER2 showing the holder
# voting (the delta panel's DL-1: a voting holder taken 21-34 s into its voting); fix round 2 (S1) read both
# distinct tiers AT ONCE (the same 19 s) and took a voting holder in other worlds (the delta panel 2's LB-1: with
# TIER2 hanging, the pinned TIER3 answer was TIER2's timeout old at the take — a holder resuming inside that wait
# was taken; LB-2: a recovered TIER2's non-advancing answer no longer aborted as a flip — the reference's flip
# abort re-pins onto it, and the next verdict sees the vote). Fix round 3 REMOVED both: the recheck is the 6.3
# build's ONE sequential sampler call again — the arithmetic above stands (R_worst 36 + 10 = 46 s; the span 49 s
# <= 50, margin 1 s; 58 s gate-first, which does NOT converge). The own-head samples fix rounds 1-2 added (before
# the probe, the prefetch, the confirm's reads, each gossip-advisory read and the fence's reads, and between the
# watchdog-elapsed evaluation's tiers) all sit before the take function — outside this span; none sits inside
# the re-check. What the removal brings back, named in docs/SAFETY.md ('The spare's own view'): the MIRROR
# residual — the 6.3 build's own (the pair pinned on a splicing or lagging TIER2 while an honest TIER3 shows the
# holder voting — the one call never reads TIER3 while TIER2 answers) — and AV-6's starvation — the first 6.3.1
# build's, an availability regression against the 6.3 build (the pre-take sample's LOCAL read + TIER2's time to
# failure — its timeout, or an unusable answer that arrives late — + TIER3 + the veto's LOCAL read outlast
# OWN_HEAD_H: after TIER2's timeout, TIER3 7 s or slower with prompt LOCAL reads, 5 s with every LOCAL read at
# 1 s — every veto BLIND, the starvation page; on a real host one second less is BLIND at some phases, the
# stamps being whole seconds).
# HEALTHY PATH (typical one-curl success ~1 s + glue): verdict age at the edge ≈ 2–4 s — ≥ 12x
# under the budget; the worst REACHABLE path of THIS span (39 s before 6.3.1 — 49 s with the veto read —
# acceptance → recheck → veto → set-identity) clears it (by 11 s, now by 1 s): convergence proven WITH
# margin FOR THAT SPAN — i.e. for a verdict that is fresh
# when the gate accepts it (the slice-4 floor lesson — a bound right in meaning that never converges
# is a broken gate). SCOPE, named (6.3 fix round 2, R10): the census covers the acceptance→mutation
# span only, never a provider's own evaluation before it. watchdog-elapsed's verdict is already 44 s
# old at its mint in its worst MINTING evaluation (its observed_at is the evaluation start; MEASURED
# on a file clock at the house bound-counting — test_elapsed_provider (12c-tail) — and 83 s at this
# edge; 35 / 74 s before 6.3.1 fix round 2's own-head sample between the evaluation's two tiers)
# — THE ELAPSED PROVIDER'S WORST EVALUATION DOES NOT CONVERGE UNDER PROOF_MAX_AGE; 6.4 decides
# (re-derive, or accept the non-convergence as availability — the edge refuses, never a take): the
# tail census at the [elapsed-provider] mint site. PROOF_MAX_AGE is not changed by that note.
# NOTE (reviewer condition C2, claim=check): this number and G2's DELTA were briefly EQUAL
# (both 50) and the comment here said so — a numeric coincidence, never a derivation. G2_DELTA is
# now 60 (the research record's figure, restored once per-provider floors retired the timer-fit
# constraint) and the coincidence is gone. They remain DIFFERENT OBJECTS — a positive-observation
# hold DURATION vs a verdict STALENESS bound — and nothing here reads the other: no code path
# assumes any ordering between PROOF_MAX_AGE and G2_DELTA (the provider's own withdrawal compare
# below is age-vs-PROOF_MAX_AGE, never hold-vs-age). Do not unify them, and do not re-derive one
# from the other if they collide again.
# COMPOSITION (why age-check + recheck TOGETHER, not either alone): the recheck's staked-vote
# pin owns the flip-back-then-vote direction — a holder that re-takes and votes AFTER the
# verdict's last read lifts lastVote above the episode's pinned min-rule baseline and ABORTS at
# the final re-check; NO snapshot-based verdict can see that direction. The edge check owns the
# other axis: it bounds how stale the verdict's newest evidence may be at the mutation instant
# (the recheck cannot know what the verdict rested on). The pin bounds BEHAVIOR; the edge check
# bounds STALENESS — they compose, they do not merge (each system reads ONCE per decision; the
# recheck's staked-lastVote pin and the verdict's observation stay DIFFERENT OBJECTS).
PROOF_MAX_AGE=50
_proof_age_edge_check() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    local _pae_obs _pae_age
    _pae_obs=$(_proof_field "${_proof_last_verdict:-}" observed_at)
    # no 0-sentinel arithmetic (the reviewer's Block-3 class note): observed_at absent/0/garbage
    # means NO read backs the verdict — refuse outright, never compute now-0.
    case "$_pae_obs" in ''|0|*[!0-9]*)
        log_warn "[proof-gate] edge check REFUSE: the verdict carries no usable observed_at ('${_pae_obs:-}') — a proof with no read behind it is not fresh, it is absent (fail toward NOT-TAKING)"
        return 1
    ;; esac
    _pae_age=$(( $(mono_now) - _pae_obs ))
    # symmetric clamp (panel L-2): observed_at absent/0/garbage is refused above; the MIRROR case is
    # observed_at > mono_now (age < 0) — a verdict stamped AHEAD of this spare's mono clock. A verdict
    # from the future is not fresh, it is impossible (clock inversion / vantage skew); like the
    # 0-sentinel case it fails toward NOT-TAKING rather than reading "fresh". Closed now, before
    # 6.2/6.3 mint observed_at from independent network/vantage reads (the plan's own skew attacks).
    if [[ $_pae_age -lt 0 ]]; then
        log_warn "[proof-gate] edge check REFUSE: verdict observed_at is in the FUTURE — MEASURED: verdict age ${_pae_age}s (observed_at ahead of this spare's mono clock); REQUIRED: age >= 0. A proof from the future is impossible, not fresh (clock inversion / skew) — fail toward NOT-TAKING"
        return 1
    fi
    if [[ $_pae_age -le $PROOF_MAX_AGE ]]; then
        return 0
    fi
    log_warn "[proof-gate] edge check REFUSE: proof STALE at the mutation edge — MEASURED: verdict age ${_pae_age}s; REQUIRED: <= ${PROOF_MAX_AGE}s (PROOF_MAX_AGE, derived above). The take must re-prove (fail toward NOT-TAKING)"
    return 1
}

# ── the §2.7 LOUD unpaired state [6.0-COND-4] — every-start scream + standing status line ──────
# An armed spare with no (or invalid) pairing token — or a fence=page-only token, for the time
# path — is not attested: once 6.4 wires the gate it can take only via verified-demote (6.2), NEVER
# on silence; in this release no gate exists (require_relinquish_proof is called nowhere) and its
# take follows v0.6.x semantics, which the 6.3 re-check and the own-view veto can only hold. The
# posture must SCREAM either way, not sit in a doc: (a) a CRITICAL page at EVERY daemon startup (the
# safety-page channel; called from startup_checks in both daemons — deliberately UNTHROTTLED across
# restarts, the §2.6 every-start-scream rule, same class as ALLOW_UNFENCED_TAKEOVER), and (b) a standing
# line on the periodic status surface (the v0.6.4 ♥ Heartbeat block — called from the main
# loop's heartbeat site, once per HEARTBEAT_INTERVAL, same wording every interval).
_proof_startup_check() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    if [[ "${ALLOW_UNFENCED_TAKEOVER:-false}" == "true" ]]; then
        # the 6.1 half of the lever integration: the every-START scream (the per-take half is
        # the gate's `bypassed` outcome above).
        alert "ALLOW_UNFENCED_TAKEOVER=true on an ARMED spare — every take will BYPASS the relinquish-proof gate (no proof the holder relinquished; double-sign risk) — in Alpenglow mode (v0.7) no take is made at all, so nothing is bypassed today; this is the retained path's lever. Unset the lever unless this is a deliberate, temporary override." "${STAKED_PUBKEY:-unknown}" "PROOF GATE BYPASS ARMED 🚨"
    fi
    _g2_register   # v0.7 (Block 6.2): register the verified-demote provider (armed+spare already gated above; self-gates on PRIMARY_UNSTAKED_PUBKEY + vantage config) BEFORE the posture lines below, so they print the real registry
    _elapsed_register   # v0.7 (Block 6.3): register the watchdog-elapsed provider — ONLY over a token that classifies ok at _derive_proof_floors (silent otherwise: the §2.7 posture below is the loud part) — BEFORE the posture lines, so the PAIRED line prints the measured registry
    _proof_unpaired_scan
    if [[ -z "$_proof_unpaired_why" ]]; then
        if _derive_proof_floors; then
            log_info "[proof-gate] armed spare PAIRED: token gen=${_proof_token_gen} (watchdog=${_proof_token_w}s, relinquish_bound=${_proof_token_b}s, fence=real) → elapsed_floor=${elapsed_floor}s, N_HEAD=${N_HEAD} slots (proof providers registered: ${_proof_provider_labels:-NONE}; the gate is not wired into any take path)"
            # (6.3 fix round 4, W3) registered, but a symlinked token proves nothing — say why, loudly (fix
            # round 5, R-SYM: nor does a token whose directory is reached through a symlink — the same line)
            local _psc_why
            if [[ "${_elapsed_registered:-0}" == "1" ]] && _psc_why=$(_elapsed_tok_symlink_why 2>/dev/null); then
                log_warn "[proof-gate] armed spare PAIRED, but watchdog-elapsed CANNOT prove: ${_psc_why}"
            fi
            return 0
        fi
        # a VALID-shape fence=real token whose floor did NOT converge (the overflow/wrap backstop
        # above): an INVALID pairing, not a healthy PAIRED spare — the §2.7 CRITICAL page, naming
        # the non-converging floor, NEVER the PAIRED line (fail toward NOT-TAKING). Both §2.7 pages here put the verdict and the
        # fix first: a phone's lock-screen preview shows only the first ~80 characters.
        alert "armed spare pairing INVALID — re-arm the holder first and re-pair this spare with the fresh token it prints (${_proof_floor_why}); a corrupted/forged, overflowing, or mis-bounded token is NOT a healthy pairing. This release has no relinquish-proof gate: no provider's verdict conditions any take, armed or not; this spare takes on v0.6.x semantics, which the 6.3 re-check and the own-view veto can only hold. From the release that wires the gate, an invalidly paired spare's silence-based take is disabled." "${STAKED_PUBKEY:-unknown}" "ARMED SPARE NOT ATTESTED 🚨"
        return 0
    fi
    alert "holder not attested — pair it: arm the holder first and copy the token it prints (${_proof_unpaired_why}). This release has no relinquish-proof gate: no provider's verdict conditions any take, armed or not; this spare takes on v0.6.x semantics, which the 6.3 re-check and the own-view veto can only hold. From the release that wires the gate, an unpaired spare's silence-based take is disabled." "${STAKED_PUBKEY:-unknown}" "ARMED SPARE NOT ATTESTED 🚨"
    return 0
}
# (6.3 fix round, M8 — INT-5) the PAIRED-but-UNREGISTERED posture: registration happens at startup
# ONLY (no lazy registration in this build), so a spare paired while its monitor runs has a token
# that classifies ok and NO watchdog-elapsed provider — the unpaired line above goes quiet while
# the silence-based provider is still not registered. The status surface says so, loudly, every interval
# (a restart registers it; a token whose floor does not derive is named instead — restarting would
# not register that one). (6.3 fix round 4, W3) A REGISTERED provider whose token is a symlink cannot
# prove either — the same surface names that too, every interval; so does one whose token DIRECTORY is
# reached through a symlink (fix round 5, R-SYM).
_proof_status_line() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    _proof_unpaired_scan
    if [[ -z "$_proof_unpaired_why" ]]; then
        if [[ "${_elapsed_registered:-0}" == "1" ]]; then
            local _psl_why
            _psl_why=$(_elapsed_tok_symlink_why 2>/dev/null) && log_warn "[proof-gate] paired (token gen=${_proof_token_gen}), but watchdog-elapsed CANNOT prove: ${_psl_why}"
            return 0
        fi
        if _derive_proof_floors; then
            log_warn "[proof-gate] paired (token gen=${_proof_token_gen}), but watchdog-elapsed is NOT registered — restart the monitor to register (registration runs at startup only; proof providers registered now: ${_proof_provider_labels:-NONE})"
        else
            log_warn "[proof-gate] paired token present (gen=${_proof_token_gen}), but watchdog-elapsed is NOT registered and would not register: ${_proof_floor_why} — this release has no relinquish-proof gate (takes follow v0.6.x semantics, which the 6.3 re-check and the own-view veto can only hold); re-arm the holder and re-pair this spare: from the release that wires the gate, an invalidly paired spare's silence-based take is disabled"
        fi
        return 0
    fi
    log_info "[proof-gate] holder not attested (${_proof_unpaired_why}) — this release has no relinquish-proof gate: no provider's verdict conditions any take; this spare takes on v0.6.x semantics, which the 6.3 re-check and the own-view veto can only hold. Pair it: arm the holder first and copy the token it prints — from the release that wires the gate, an unpaired spare's silence-based take is disabled"
    return 0
}
# _proof_unpaired_registry — the MEASURED provider set behind require_relinquish_proof's REFUSE posture (reached only
# once 6.4 wires the gate; the §2.7 page and status line print no registry — no provider's verdict conditions a take in
# this release) (6.3 fix round, X4): the registered labels that can still prove WITHOUT attestation — watchdog-elapsed
# cannot (it proves only over an attested holder) — as "<labels> ONLY", or "NONE — no provider can
# prove here" when nothing else is registered (G2 unconfigured). Measured, never remembered.
_proof_unpaired_registry() {
    local _pur_l _pur_out=""
    for _pur_l in ${_proof_provider_labels:-}; do
        [[ "$_pur_l" == "watchdog-elapsed" ]] && continue
        _pur_out="${_pur_out:+$_pur_out }$_pur_l"
    done
    if [[ -n "$_pur_out" ]]; then printf '%s ONLY' "$_pur_out"; else printf 'NONE — no provider can prove here'; fi
    return 0
}
# ── [proof-gate] end shared block ──

# v0.7 (Block 6.2): the [g2-provider] incident adapter — per-daemon, deliberately OUTSIDE the
# byte-identical region below (the _proof_role_is_spare pattern: role/episode facts stay
# per-daemon, the shared block stays byte-identical). On this SPARE daemon the G2 trigger surface
# is the SAME one the Option-A fast path polls from: an open delinquency episode
# (FIRST_DELINQUENT_TIME is stamped at the first delinquent sighting and cleared by the
# episode-close resets) — "a suspected relinquish". The MAIN-LOOP call site additionally scopes
# stepping to the UNSTAKED (spare-postured) branch, so a promoted holder never keeps polling a
# stale episode while it holds staked.
_g2_incident_active() { [[ ${FIRST_DELINQUENT_TIME:-0} -gt 0 ]]; }

# ── [g2-provider] verified-demote (G2) proof provider — BYTE-IDENTICAL in both daemons (test_g2_provider) ──
# v0.7 (Block 6.2, DESIGN-v0.7-ADDENDUM §2.4 + [rev3/№2], BLOCK6-PLAN §2): the first REAL proof
# provider behind the [proof-gate] registry. COST MODEL (reviewer condition 1, binding): the worst
# outcome is DOUBLE-SIGN — the spare taking while the holder is alive — so G2 is a PROOF provider,
# not a detector: every ambiguity below answers cannot-determine or not-proven, NEVER proven. A
# forged or degenerate environment (cached RPC, replayed snapshots, one provider behind two names)
# must never mint a proven verdict; what it CAN cost is availability (G2 stays silent and the
# un-armed timer path governs — the gate is NOT wired into any take path in this slice; 6.4 wires).
#
# WHAT G2 PROVES (polarity, §2.4): the holder's UNSTAKED ContactInfo observed at the STAKED
# identity's exact gossip endpoint at T1 AND still present >= G2_DELTA later on the SAME two
# pinned vantages proves "the demoted state is live NOW" — a live publisher re-signs its unstaked
# ContactInfo every ~7.5 s and a stale (publisher-gone) entry cannot survive 30 s in a remote CRDS
# table (15 s unstaked-origin expiry + <= 15 s late re-insert bound, expiry on each vantage's own
# LOCAL wall clock — design record research-crds-staked-timeout.md, source-verified). A live
# publisher holding the unstaked key on THAT box means the box cannot sign staked votes (the vote
# gates). This is NOT "the flip happened once" — it is a positive, current observation, which is
# why G2's floor is its own DELTA hold and carries NOTHING of W+B ([6.0-COND-1], per-provider).
# WHAT G2 CANNOT SEE (D2 composition, stated again at the minting site): flip-back-then-vote after
# the T2 read — the recheck's staked-vote pin owns that direction at the mutation edge (6.4), and
# _proof_age_edge_check bounds this verdict's staleness there (observed_at = the T2 read).
#
# THE ANTI-FORGERY LAYER SET (enumerated so "complete guard set" stays a measured claim, not a
# remembered one — the D3 multilayer controls in test_g2_provider neuter each one ALONE and prove
# the fall-through, then neuter ALL of them and prove the forged acceptance comes back):
#   [g2-det-batch]         the snapshot answer must BE a 2-element JSON-RPC batch response
#   [g2-det-batch-id]      every member (and the getBlockTime read) must echo OUR fresh id
#   [g2-det-slot-advance]  the vantage's own confirmed head, batched INTO the proof-bearing
#                          response, must advance >= G2_SLOT_ADVANCE_FLOOR across the hold
#   [g2-det-clock]         getBlockTime(that batched slot) within ±G2_CLOCK_BUDGET of this clock
#   [g2-det-advance-a/-b]  the vantage's node table must not be byte-frozen across the hold
#   [g2-det-crossvantage]  the two vantages must not serve byte-identical node tables
# plus, at ceremony time only: REFUSE[P6-batch] (this vantage can serve the batch at all) and
# REFUSE[P6-vantage] (the two vantage names do not resolve to one address set).
# WHAT THE SET DOES NOT DEFEAT (named residual, design record verify-rpc-batch-and-churn.md §4,
# private tree; restated in SAFETY.md): an ACTIVE, PROTOCOL-AWARE intermediary that splits our
# batch, forwards getSlot to a live node and answers getClusterNodes from storage under our id.
# Binding the anchor raises the bar from passive cache / naive replay to that; it does not clear
# it, and no unsigned snapshot protocol can.
#
# EPISODE VS THE SPARE'S OWN STAKED TENURE (panel fix round, L3-N1): _g2_step is scoped to the
# spare posture, so a promoted spare stops stepping — but the half-run attempt and its T1 anchors
# merely PAUSED in memory. Executed: a manual set-identity interlude (staked at t=16, unstaked
# again at t=34) let the attempt RESUME and mint within seconds of re-demotion, on T1 stamps that
# predate the spare's own staked tenure, with every mid-hold poll of the gap skipped. The spare
# daemon therefore calls _g2_reset at its STAKED-branch entry (a per-daemon call site, censused in
# test_g2_provider (9d)).
# WHY THE RESUMED HOLD WAS NOT UNSOUND, recorded per claim=check — this is hygiene, not a forgery
# fix: the mint is T2-ANCHORED. Proven requires the unstaked entry PRESENT at a FRESH T2 read, and
# a stale entry cannot outlive the <= 30 s CRDS bound; a holder that re-staked during the gap
# stops re-signing it, so T2 comes back absent -> not-proven. Missed mid-hold polls remove EARLY
# kills, they never add evidence. Resetting anyway makes the invariant checkable without that
# argument: an attempt never spans the spare's own staked tenure.
#
# STRUCTURALLY INERT everywhere today: every entrypoint no-ops unless _watchdog_active AND
# _proof_role_is_spare AND registered (PRIMARY_UNSTAKED_PUBKEY configured) — zero reads, zero
# events, zero state on every un-armed host (census-asserted in test_g2_provider, not prose).
# A PER-CYCLE STATE MACHINE, never a blocking wait: _g2_step advances at most ONE bounded batch
# per main-loop cycle and NEVER sleeps (zero sleep sites in this region, census-asserted).
# Worst added gap per cycle (the A3-style bound census, all sites in this region — re-derived in
# the panel fix round: the JSON-RPC BATCH merges the old getSlot read into the getClusterNodes
# read, so a snapshot is now TWO reads, not three):
#     idle (baseline refresh, cadence-gated) : 1 x curl -m 5  + 1 pet (7 s)          = 12 s
#     t1a/t1b/t2a/t2b (batch + getBlockTime) : 2 x curl -m 5  + 2 pets               = 24 s
#     hold (cheap presence poll)             : 1 x curl -m 5  + 1 pet                = 12 s
#     proven / disabled / unregistered       : zero reads                            =  0 s
# Worst case 24 s — the same class as the existing per-cycle externals (confirm + liveness, two
# curl -m 10 each) and always in the SAFE direction: a slow G2 cycle can only make this spare see
# its own take gates LATER, never earlier. Each read is petted post-op (a timeout return IS
# completion — the FF-B1 rule); _G2_READ_PACE_SECS floors the read cadence so the 1 s turbo loop
# cannot hammer the vantages. G2 state is DELIBERATELY memory-only (never in save_state): a T1
# anchor restored into a restarted daemon would be exactly the stale-anchor class this house
# refuses — a restart mid-incident answers cannot-determine (no baseline) and the timer governs.

# [§2.4 derivation — the ONE declaration site; census-asserted, injection-red in the suite]
# G2_CLOCK_BUDGET: the vantage clock-error budget (seconds) — how far a vantage's view of cluster
# wall time may sit from this spare's wall clock in EITHER direction before its snapshots are
# untrustworthy for freshness. G2_DELTA derives FROM it, and the derivation is the project's own
# research record's (design-records/research-crds-staked-timeout.md:94 — "Minimal provably
# sufficient DELTA = 30s + max tolerated vantage clock error. Recommend DELTA = 60s (covers 30s
# bound + purge granularity + a generous 25s+ vantage clock-error budget)"):
#     30 s  provable CRDS bound: 15 s unstaked-origin expiry + <= 15 s late re-insert window
#   + 25 s  G2_CLOCK_BUDGET — the clock-error budget that record calls for; its :95 residual
#           ("both clocks being >25s wrong simultaneously") is stated AGAINST this number, so a
#           SMALLER budget widens that residual instead of narrowing it
#   +  5 s  purge granularity (the ~100 ms gossip-loop purge pass) + rounding margin
#   = 60 s  G2_DELTA
# WHY THIS NUMBER MOVED TWICE (recorded per claim=check; the same history is in docs/SAFETY.md):
# the record recommended 60/25 -> §2.4 deployed 50/20 for ONE stated reason, to fit the whole hold
# inside the 60 s un-armed timer -> [6.0-COND-1] then made proof floors PER-PROVIDER, so G2's floor
# is its own hold and never TAKEOVER_DELAY, which retired that reason -> back to the record's
# 60/25. THE COST, named: verified-demote's own branch answers ~10 s later than it did. The timer
# path is UNCHANGED, because the gate is ADDITIVE — it can only fail to block a take that the
# pre-existing logic already authorized, never cause one — so a later G2 answer is availability,
# never safety. G2's OWN floor [6.0-COND-1]: no W+B component — it stands on a positive
# observation (see the polarity comment above), and a global floor would punish the stronger proof
# with the longer wait. Kill-list at this number (§2.4): flip-then-flip-back dies by the <= 30 s
# CRDS expiry inside the 60 s hold plus the T2 absence check; correlated-fleet-lag dies because
# expiry is wall-clock-LOCAL on each vantage (a lagged replica still purges on time).
# WHAT THE BUDGET ACTUALLY BOUNDS (panel fix round, claim-check G2-N1 — the earlier wording said
# the freshness detector "consumes the SAME budget", which over-claimed): the ±budget compare
# below bounds the CHAIN-HEAD lag of a vantage's answer (getBlockTime of the slot it just served
# vs this spare's wall clock). CRDS purge, by contrast, fires on the vantage's LOCAL SYSTEM clock
# (research-crds-staked-timeout.md Q3) — a DIFFERENT physical clock, which the ±budget cannot
# see. The two are the same NUMBER by design (one budget for "how wrong may a vantage's sense of
# time be"), and mutating it moves both the hold and the compare (the N_HEAD/MARGIN_ELAPSED
# coupling pattern), but they are not the same MEASUREMENT. The slow-vantage-LOCAL-clock case is
# a named residual (SAFETY.md), caught — where it is caught at all — by the churn-vs-purge
# argument at the advance detector below, never by this compare.
G2_CLOCK_BUDGET=25
G2_DELTA=$(( 30 + G2_CLOCK_BUDGET + 5 ))
# G2_SLOT_ADVANCE_FLOOR (panel fix round, G2-B1 layer 2): the minimum number of slots a vantage's
# OWN confirmed head must advance between its T1 and its T2 snapshot before either snapshot may
# testify about NOW. DERIVATION, from DELTA and nothing else: at the ASSUMED 2.5 slots/s (400 ms
# slots — the rate every seconds figure in this build assumes) an honest vantage advances ~150 slots
# across a 60 s hold (mainnet MEASURED ~3.7 slots/s on 2026-09-26 — ~220 slots; docs/SAFETY.md,
# 'Slot time'); the floor is set at ~1 slot/s x DELTA = 60 slots = 40 % of the
# assumed rate (~27 % of the measured one), a deliberately loose tolerance so ordinary cluster
# slowdowns and per-vantage replay lag stay green — a floor BELOW the lowest plausible rate, never a
# model of the rate (a faster cluster only widens its margin). This layer trusts NO clock — not this
# spare's, not the cluster's — so it is the clock-free backstop for the ±budget compare above
# (G2-N1's spare-clock assumption). DIRECTION when the cluster genuinely stalls: advance < floor
# → cannot-determine → G2 stays silent and the un-armed timer path governs. Availability, never
# safety.
G2_SLOT_ADVANCE_FLOOR=$G2_DELTA
_G2_BASELINE_REFRESH_SECS=60   # idle-state baseline re-read cadence — availability-only (a stale endpoint fails toward not-proven, never toward proven; see _g2_step), so a plain constant like FENCE_ROT_CHECK_SECS's class, no env channel
_G2_READ_PACE_SECS=2           # minimum seconds between read-batches in the t1/hold/t2 states — bounds vantage load under the 1 s turbo loop; pacing only, never a proof input

_g2_registered=0               # registration latch (one registration per process)
_g2_disabled=""                # non-empty = the startup tripwire reason: G2 answers cannot-determine for this entire run (vantages not distinct / missing)
_g2_state="idle"               # idle | t1a | t1b | hold | t2a | t2b | proven (one state advance per _g2_step call, at most one read-batch)
_g2_gen=0                      # proof-attempt generation — incremented at every T1 arm; carried in observation_id so a verdict names WHICH attempt minted it
_g2_answer="cannot"            # the provider's current verdict class: cannot | no | yes (every ambiguity initializes and fails toward cannot)
_g2_reason="not yet evaluated" # MEASURED refusal/progress reason for the verdict record and logs (never a static figure)
_g2_staked_endpoint=""         # the BASELINE: ip:port of STAKED_PUBKEY's own gossip ContactInfo, captured PRE-INCIDENT
_g2_baseline_ts=0              # mono stamp of the last baseline refresh (0 = never captured)
_g2_nobl_warned=0              # once-per-episode latch for the no-baseline warn
_g2_t1_ts_a=0                  # per-vantage T1 mono stamps (per-vantage comparison, never cross)
_g2_t1_ts_b=0
_g2_t1_hash_a=""               # per-vantage T1 payload fingerprints (cksum crc-len of the getClusterNodes RESULT projection — see _g2_snap)
_g2_t1_hash_b=""
_g2_t1_slot_a=0                # per-vantage T1 confirmed slot, read from the SAME batched response as the T1 payload (0 = unset)
_g2_t1_slot_b=0
_g2_rid=0                      # JSON-RPC request-id counter (seeded mono at registration, +2 per snapshot): every batch carries ids never used before, and the echo MUST match — a replayed response is caught by its stale id alone
_g2_t2_hash_a=""               # vantage-A T2 fingerprint, held for the cross-vantage check at t2b
_g2_t2_slot_a=0                # vantage-A T2 batched slot, held for the PROVEN line's measured advance
_g2_t2_ts=0                    # mono stamp of the COMPLETED T2 read — the proven verdict's observed_at
_g2_verdict=""                 # the minted proven verdict record (stamps frozen at mint; ages via observed_at)
_g2_last_read_ts=0             # _G2_READ_PACE_SECS anchor (mono)
_g2_flip=0                     # alternates the baseline/hold-poll vantage so one dead vantage cannot monopolize the cheap reads
_g2_env_alert_ts=0             # throttle anchor for the environment-suspicion pages (cache / one-source / clock-skew)

# _g2_url_host — host part of an RPC URL (scheme/path/port stripped) for the distinctness tripwire.
# Prefix/suffix parameter expansion only — no pattern-substitution expansion (the CI facts job
# pins those lines per daemon: the bash-5.2 patsub_replacement class), no external calls.
# BRACKETED IPv6 (panel fix round, L3-N2): a naive `%%:*` cut truncates `[::1]:8899` to `[`, so
# ANY two bracketed-IPv6 vantages collapsed to the same host and tripped the same-host tripwire
# with a FALSE reason ("one failure domain") — safe direction (permanent cannot-determine) but a
# misleading page and G2 silently unavailable for the run. The bracket form is cut at the `]`.
_g2_url_host() {
    local _g2u="$1"
    case "$_g2u" in *"://"*) _g2u="${_g2u#*://}" ;; esac
    _g2u="${_g2u%%/*}"; _g2u="${_g2u%%\?*}"
    case "$_g2u" in
        "["*) _g2u="${_g2u%%]*}]" ;;   # [2001:db8::1]:8899 -> [2001:db8::1] (the literal IS the host)
        *)    _g2u="${_g2u%%:*}" ;;
    esac
    printf '%s' "$_g2u"
}

# throttled environment-suspicion page (the _recheck_abort_alert idiom: first page immediate,
# repeats per ALERT_THROTTLE; per-event log_warn lines are never throttled). GLOBAL, not
# per-episode: it guards the operator channel — a cache-fronted vantage does not stop being
# cache-fronted when the episode resets.
_g2_env_alert() {
    if [[ ${_g2_env_alert_ts:-0} -gt 0 ]]; then
        [[ $(( $(mono_now) - _g2_env_alert_ts )) -ge ${ALERT_THROTTLE:-600} ]] || return 0
    fi
    _g2_env_alert_ts=$(mono_now)
    alert_warn "$1"
}

# _g2_reset <why> — drop the in-flight attempt AND the verdict, back to idle. The baseline and the
# generation counter survive (pre-incident state / attempt lineage); everything the PROOF stands on
# dies with the reset — a withdrawn verdict must never be re-servable.
_g2_reset() {
    _g2_state="idle"; _g2_answer="cannot"; _g2_reason="${1:-reset}"
    _g2_t1_ts_a=0; _g2_t1_ts_b=0; _g2_t1_hash_a=""; _g2_t1_hash_b=""
    _g2_t1_slot_a=0; _g2_t1_slot_b=0
    _g2_t2_hash_a=""; _g2_t2_slot_a=0; _g2_t2_ts=0; _g2_verdict=""; _g2_nobl_warned=0
    return 0
}

# _g2_arm <why> — start (or restart) a proof attempt: fresh generation, clean T1/T2 state, T1
# sampling begins next paced cycle. Every re-arm after a kill goes through here so observation_id
# can never mix stamps from two attempts. Deliberately does NOT touch _g2_answer/_g2_reason: a
# kill's not-proven verdict must stay reportable while the new attempt samples (only fresh
# evidence may change the answer).
_g2_arm() {
    _g2_gen=$(( _g2_gen + 1 ))
    _g2_t1_ts_a=0; _g2_t1_ts_b=0; _g2_t1_hash_a=""; _g2_t1_hash_b=""
    _g2_t1_slot_a=0; _g2_t1_slot_b=0
    _g2_t2_hash_a=""; _g2_t2_slot_a=0; _g2_t2_ts=0; _g2_verdict=""
    _g2_state="t1a"
    log_info "[g2-provider] proof attempt gen=${_g2_gen} armed (${1:-}) — T1 snapshot of both vantages begins (endpoint anchor ${_g2_staked_endpoint})"
    return 0
}

# _g2_snap <vantage-url> <label> — ONE bounded per-vantage snapshot: a JSON-RPC BATCH carrying the
# freshness anchor (the vantage's own confirmed slot) TOGETHER WITH the proof-bearing
# getClusterNodes payload, then that slot's cluster time via getBlockTime.
# Results via globals (this runs in the MAIN shell — a $()-captured helper would strand the state):
#   _g2_snap_ok        1 = every read answered and parsed (0 => cannot-determine, never absent)
#   _g2_snap_why       why ok=0 (measured)
#   _g2_snap_present   1 = a PRIMARY_UNSTAKED_PUBKEY entry sits at EXACTLY _g2_staked_endpoint
#   _g2_snap_misplaced non-empty = a watched entry was seen at a DIFFERENT endpoint (that endpoint)
#   _g2_snap_hash      fingerprint (cksum crc-len) of the getClusterNodes RESULT projection
#   _g2_snap_slot      the confirmed slot carried by the SAME response as the payload
#   _g2_snap_skew      vantage cluster-time minus this spare's wall clock, seconds (signed)
#   _g2_snap_fresh     1 = |skew| <= G2_CLOCK_BUDGET (inclusive both directions)
# Each curl is bounded (-m 5, the peer_has_relinquished gossip-read bound) and petted post-op — a
# timeout return IS completion (FF-B1). "Cache-Control: no-cache" rides every read (the C1 belt);
# G2 does NOT trust it — the detectors below are the proof, the header is politeness.
#
# WHY A BATCH (panel fix round, G2-B1 BLOCKER — the shipped v1 hole): the freshness anchor used to
# be its OWN HTTP request, so it validated a DIFFERENT object than the proof rested on. A vantage
# serving honest live getSlot/getBlockTime while replaying only the getClusterNodes body minted
# PROVEN (executed). One POST now carries BOTH, so the slot is CONTENT-ADDRESSED TO THE BODY that
# carries the proof: a replayed body arrives with ITS slot, whose block time is old (skew fails)
# and which does not advance across the hold (slot-advance fails). JSON-RPC batching verified by
# execution against mainnet-beta/agave 4.2.1 — design record verify-rpc-batch-and-churn.md
# (private tree): a [getSlot,getClusterNodes] batch returns a 2-element ARRAY with our ids
# preserved. Members are matched BY id, NEVER by position (JSON-RPC 2.0 permits any order), and
# the ids are fresh per request, so a naive cache replaying an older response is caught by the id
# echo alone. Any malformation — not an array, wrong length, missing/duplicated id, unparseable
# member — lands cannot-determine, never proven. The vantage's ability to serve the batch at all
# is verified at the ARM (REFUSE[P6-batch]); this is the run-time re-check.
# NAMED RESIDUAL (design record §4, restated in SAFETY.md): binding raises the bar from passive
# cache / naive replay to ACTIVE, PROTOCOL-AWARE tampering (an intermediary that splits the batch,
# forwards getSlot live and answers getClusterNodes from storage under our id). It does not defeat
# that, and G2 does not claim to.
_g2_snap() {
    local _g2s_url="$1" _g2s_label="$2" _g2s_body _g2s_rc _g2s_slot _g2s_bt _g2s_wall _g2s_pk _g2s_scan _g2s_askew _g2s_ida _g2s_idb _g2s_idc _g2s_nodes
    _g2_snap_ok=0; _g2_snap_why=""; _g2_snap_present=0; _g2_snap_misplaced=""
    _g2_snap_hash=""; _g2_snap_slot=0; _g2_snap_skew=0; _g2_snap_fresh=0
    # fresh ids, never reused in this process (mono-seeded at registration, +3 per snapshot: two
    # batch members plus the getBlockTime that follows)
    _g2_rid=$(( _g2_rid + 3 )); _g2s_ida=$_g2_rid; _g2s_idb=$(( _g2_rid + 1 )); _g2s_idc=$(( _g2_rid + 2 ))
    _g2s_body=$(curl -s -m 5 "$_g2s_url" -X POST -H "Content-Type: application/json" -H "Cache-Control: no-cache" -d "[{\"jsonrpc\":\"2.0\",\"id\":${_g2s_ida},\"method\":\"getSlot\",\"params\":[{\"commitment\":\"confirmed\"}]},{\"jsonrpc\":\"2.0\",\"id\":${_g2s_idb},\"method\":\"getClusterNodes\"}]" 2>/dev/null)
    _g2s_rc=$?
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above); no-op outside the armed unit
    if [[ $_g2s_rc -ne 0 ]]; then
        _g2_snap_why="vantage ${_g2s_label} snapshot batch unreachable (curl rc=${_g2s_rc})"
        return 0
    fi
    # [g2-det-batch]: the answer MUST be a JSON-RPC batch response — a 2-element array. Anything
    # else (a single object, a split answer, an HTML error page, truncated JSON) means the anchor
    # is not bound to the payload, so nothing here may testify: cannot-determine.
    if ! printf '%s' "$_g2s_body" | jq -e 'type == "array" and length == 2' >/dev/null 2>&1; then
        _g2_snap_why="vantage ${_g2s_label} did not answer the [getSlot,getClusterNodes] BATCH with a 2-element array — the freshness anchor is not bound to the proof payload (batching unsupported, split by an intermediary, or unparseable), cannot-determine"
        return 0
    fi
    # [g2-det-batch-id]: match members BY OUR ID (never by position — JSON-RPC permits any order),
    # and require EXACTLY ONE member per id. A stale/replayed response carries stale ids and dies
    # here on the echo alone, before any content is looked at.
    _g2s_slot=$(printf '%s' "$_g2s_body" | jq -r --arg id "$_g2s_ida" '[.[] | select((.id|tostring) == $id)] | if length == 1 then (.[0].result // empty) else empty end' 2>/dev/null)
    # M4 (Block 6.3 fix round): the ONE canonical-integer validator — a non-canonical slot ("0009999",
    # 2^64+N) is an unusable slot here, never an operand of the slot-advance arithmetic at T2 (an
    # arithmetic error there would discard the whole main loop).
    if ! _canon_uint "$_g2s_slot"; then
        _g2_snap_why="vantage ${_g2s_label} batch carried no usable getSlot member echoing our id=${_g2s_ida} ('${_g2s_slot}') — id mismatch (a replayed/cached response) or an unusable slot"
        return 0
    fi
    _g2s_nodes=$(printf '%s' "$_g2s_body" | jq -c --arg id "$_g2s_idb" '[.[] | select((.id|tostring) == $id)] | if length == 1 then (.[0].result) else empty end' 2>/dev/null)
    if [[ -z "$_g2s_nodes" || "$_g2s_nodes" == "null" ]]; then
        _g2_snap_why="vantage ${_g2s_label} batch carried no usable getClusterNodes member echoing our id=${_g2s_idb} — id mismatch (a replayed/cached response), an error member, or no result"
        return 0
    fi
    _g2_snap_slot=$_g2s_slot
    # The fingerprint is over the getClusterNodes RESULT projection, canonicalised by jq -c — NOT
    # over the raw HTTP body. Deliberate: the raw body now carries OUR OWN per-request id, which
    # would make every body differ and render the advance / cross-vantage layers vacuous by our
    # own hand. What this hash witnesses is stated at the advance detector below.
    _g2_snap_hash=$(printf '%s' "$_g2s_nodes" | cksum 2>/dev/null | awk '{print $1 "-" $2}')
    # presence at EXACTLY the baseline endpoint. The endpoint match is LOAD-BEARING: it proves the
    # demoted state is live on THAT box (agave set-identity keeps ports, so a self-fenced holder
    # re-advertises its unstaked identity at exactly the endpoint its staked identity last used —
    # the F-A anchor, live-tested). A watched key present SOMEWHERE ELSE proves only that a
    # publisher exists elsewhere (a non-holder peer in a multi-node topology) — recorded in
    # _g2_snap_misplaced for the refusal text, NEVER counted as the proof.
    # ALL gossip values are scanned (panel fix round, G2-N2): present iff ANY entry for the watched
    # key sits at the baseline endpoint. The old `head -1` decided on the FIRST entry, so a
    # topology listing the key elsewhere-first read as not-proven while the real entry sat further
    # down — a false NEGATIVE (safe direction, availability only), fixed here.
    # shellcheck disable=SC2086
    for _g2s_pk in $PRIMARY_UNSTAKED_PUBKEY; do
        _g2s_scan=$(printf '%s' "$_g2s_nodes" | jq -r --arg pk "$_g2s_pk" --arg ep "$_g2_staked_endpoint" '[ .[]? | select(.pubkey == $pk) | .gossip // empty ] | (if (index($ep) != null) then "1" else "0" end) + " " + ((map(select(. != $ep)) | .[0]) // "")' 2>/dev/null)
        case "$_g2s_scan" in
            "1 "*) _g2_snap_present=1 ;;
            "0 "?*) [[ -z "$_g2_snap_misplaced" ]] && _g2_snap_misplaced="${_g2s_scan#0 }" ;;
        esac
        [[ $_g2_snap_present -eq 1 ]] && break
    done
    # freshness anchor [MY-2, snapshot-freshness vs the clock budget — reviewer-flagged addition]:
    # getClusterNodes carries NO wallclock field (RpcContactInfo: pubkey/gossip/rpc/version/…— the
    # §2.4 "wallclocks move constantly" is WHY live payloads churn, not a readable field), so the
    # snapshot's time signature is the chain head the vantage returned IN THE SAME RESPONSE as the
    # payload, resolved to cluster time by getBlockTime. getBlockTime is CONTENT-ADDRESSED by slot:
    # an honest answer about an old slot is an OLD time, so a body replayed together with its own
    # slot fails here. ASSUMES A CORRECT SPARE CLOCK (panel fix round, G2-N1): the compare's
    # reference is this host's wall clock, so a spare whose clock drifts by ~R seconds would
    # collapse the skew of an R-seconds-old replay toward 0. The clock-FREE backstop is the
    # slot-advance layer (G2_SLOT_ADVANCE_FLOOR, checked at T2) — it trusts neither clock.
    # Residual (named in SAFETY.md): an environment that actively FORGES fresh times for old slots
    # defeats this — no unsigned snapshot protocol can beat a full forger.
    # This read carries a fresh id too and REQUIRES the echo: every G2 request in this region is
    # id-bound, so no G2 answer can be a stored copy of an earlier one ([g2-det-batch-id]).
    _g2s_bt=$(curl -s -m 5 "$_g2s_url" -X POST -H "Content-Type: application/json" -H "Cache-Control: no-cache" -d "{\"jsonrpc\":\"2.0\",\"id\":${_g2s_idc},\"method\":\"getBlockTime\",\"params\":[${_g2s_slot}]}" 2>/dev/null | jq -r --arg id "$_g2s_idc" 'if ((.id|tostring) == $id) then (.result // empty) else empty end' 2>/dev/null)
    _watchdog_pet   # §5 per-op pet: bounded op completed; no-op outside the armed unit
    if ! _canon_uint "$_g2s_bt"; then   # M4: canonical or unusable — never the skew arithmetic below
        _g2_snap_why="vantage ${_g2s_label} getBlockTime(${_g2s_slot}) gave no usable time echoing our id=${_g2s_idc} ('${_g2s_bt}')"
        return 0
    fi
    # the daemons' ONE G2 wall-clock read (the mono rule stands everywhere else in this region):
    # cluster time is Unix wall time, so ONLY a wall-clock compare is meaningful here. Counted by
    # the CI facts job's per-daemon wall-clock line pin (.github/workflows/ci.yml) — this line IS
    # the Block-6.2 pin bump (primary 20->21, standby 21->22), updated with the pin's comment.
    _g2s_wall=$(date +%s)
    _g2_snap_skew=$(( _g2s_bt - _g2s_wall ))
    # both directions, INCLUSIVE at the budget (the (1i)/(1l) boundary convention): a snapshot
    # frozen in the past fails LOW (replay), one from the future fails HIGH (clock inversion) —
    # either way it cannot testify about NOW. [g2-det-clock]
    _g2s_askew=$_g2_snap_skew; [[ $_g2s_askew -lt 0 ]] && _g2s_askew=$(( 0 - _g2s_askew ))
    [[ $_g2s_askew -le $G2_CLOCK_BUDGET ]] && _g2_snap_fresh=1
    _g2_snap_ok=1
    return 0
}

# _g2_register — called from _proof_startup_check (armed + spare role already gated there).
# Registration is what makes G2 exist at all: unconfigured (no PRIMARY_UNSTAKED_PUBKEY) spares
# get NO provider, zero events, zero reads — the same structural-inertness bar as un-armed.
_g2_register() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    [[ "$_g2_registered" == "0" ]] || return 0
    [[ -n "${PRIMARY_UNSTAKED_PUBKEY:-}" ]] || return 0   # nothing to watch — silent by design (the §2.7 posture line carries the registry state)
    # vantage pinning: env knobs first, else the EXISTING distinct tiers (TIER2 = paid provider,
    # TIER3 = public RPC — distinct failure domains the wizards already enforce and startup
    # already checks; G2 inherits that grounding instead of inventing a third pair of URLs).
    G2_VANTAGE_A="${G2_VANTAGE_A:-${TIER2_RPC:-}}"
    G2_VANTAGE_B="${G2_VANTAGE_B:-${TIER3_RPC:-}}"
    # the vantage distinctness tripwire (startup, armed): identical URLs or one shared host make
    # "present on BOTH vantages" a single witness wearing two names — G2 is then permanently
    # cannot-determine for this run (once the gate is wired, that fails toward not-taking; in this
    # release no G2 answer conditions any take; a CRITICAL page names the fix). The
    # deeper CNAME/IP-level case cannot be seen from here — it belongs to the Block-6 panel and,
    # where it matters (a shared cache serving shared bytes), to the cross-vantage detector below.
    if [[ -z "$G2_VANTAGE_A" || -z "$G2_VANTAGE_B" ]]; then
        _g2_disabled="fewer than two vantages configured (A='${G2_VANTAGE_A:-}' B='${G2_VANTAGE_B:-}')"
    elif [[ "$(_norm_rpc_url "$G2_VANTAGE_A")" == "$(_norm_rpc_url "$G2_VANTAGE_B")" ]]; then
        _g2_disabled="G2_VANTAGE_A == G2_VANTAGE_B (one vantage wearing two names)"
    elif [[ -n "$(_g2_url_host "$G2_VANTAGE_A")" && "$(_g2_url_host "$G2_VANTAGE_A")" == "$(_g2_url_host "$G2_VANTAGE_B")" ]]; then
        _g2_disabled="G2 vantages share one host '$(_g2_url_host "$G2_VANTAGE_A")' — one failure domain"
    fi
    # SHARED VANTAGE with the vote-liveness tiers (reviewer condition C1, item 4 — FLAGGED FOR
    # RATIFICATION: mine, not the reviewer's words). The arm ceremony owns the loud version and the
    # fix text; this exists because the arm is a ONE-TIME ceremony while this daemon runs forever,
    # and the operator reading a running spare's log deserves the same statement. A log_warn, never
    # a page: the condition is a CONFIG property, constant for the whole run, so §2.7's "loud, not
    # documentary" class is a warn — paging it at every start would train the operator to ignore
    # pages. URL-LEVEL ONLY, deliberately: the daemon performs NO DNS (a resolver call is an
    # unbounded external read inside the monitor loop, and resolution belongs to arm time, where
    # REFUSE[P6-vantage] and the arm's overlap notice both do it). A shared vantage hiding behind
    # two hostnames is therefore INVISIBLE here and visible at the arm — said plainly in the text.
    local _g2r_pair _g2r_vl _g2r_tl _g2r_u _g2r_t _g2r_h _g2r_shared=""
    for _g2r_pair in A:2 A:3 B:2 B:3; do
        _g2r_vl="${_g2r_pair%%:*}"; _g2r_tl="${_g2r_pair##*:}"
        if [[ "$_g2r_vl" == "A" ]]; then _g2r_u="$G2_VANTAGE_A"; else _g2r_u="$G2_VANTAGE_B"; fi
        if [[ "$_g2r_tl" == "2" ]]; then _g2r_t="${TIER2_RPC:-}"; else _g2r_t="${TIER3_RPC:-}"; fi
        [[ -n "$_g2r_u" && -n "$_g2r_t" ]] || continue
        _g2r_h=$(_g2_url_host "$_g2r_u")
        if [[ "$(_norm_rpc_url "$_g2r_u")" == "$(_norm_rpc_url "$_g2r_t")" ]]; then
            _g2r_shared="${_g2r_shared:+$_g2r_shared; }G2_VANTAGE_${_g2r_vl} == TIER${_g2r_tl}_RPC by identical normalized URL"
        elif [[ -n "$_g2r_h" && "$_g2r_h" == "$(_g2_url_host "$_g2r_t")" ]]; then
            _g2r_shared="${_g2r_shared:+$_g2r_shared; }G2_VANTAGE_${_g2r_vl} == TIER${_g2r_tl}_RPC by same host '${_g2r_h}'"
        fi
    done
    if [[ -n "$_g2r_shared" ]]; then
        log_warn "[g2-provider] SHARED VANTAGE (degraded, not disabled): G2 and vote-liveness SHARE VANTAGES: one compromised vantage supplies BOTH halves of the double-sign condition — a false verified-demote proof AND a false-frozen vote observation — so the proof gate's additivity does NOT hold on this host. MEASURED: ${_g2r_shared} — by normalized-URL and host compare only (this daemon does no DNS; the arm ceremony resolves). The liveness readers iterate TIER2_RPC then TIER3_RPC (docs/SAFETY.md, verified-demote residual 2). Fix: point G2_VANTAGE_A/G2_VANTAGE_B at a third endpoint in a SEPARATE failure domain, then re-run 'failover arm' — that restores additivity for verified-demote ONLY: watchdog-elapsed's silence and the vote-FROZEN observation stay one TIER2/TIER3 input on every host (docs/SAFETY.md, Shared vantages)"
    fi
    if [[ -n "$_g2_disabled" ]]; then
        _g2_answer="cannot"; _g2_reason="vantage tripwire: ${_g2_disabled}"
        alert "G2 verified-demote vantages are NOT distinct — ${_g2_disabled}. verified-demote is permanently cannot-determine for this run (fail toward NOT-TAKING). Fix G2_VANTAGE_A/G2_VANTAGE_B (or TIER2_RPC/TIER3_RPC) to two bank-bearing RPC providers in DISTINCT failure domains." "${STAKED_PUBKEY:-unknown}" "G2 VANTAGES NOT DISTINCT 🚨"
    else
        _g2_answer="cannot"; _g2_reason="registered — no baseline yet"
    fi
    _proof_providers="${_proof_providers:+$_proof_providers }_g2_provider"
    _proof_provider_labels="${_proof_provider_labels:+$_proof_provider_labels }verified-demote"
    _g2_registered=1
    _g2_rid=$(mono_now)   # request-id seed: a restarted daemon starts ABOVE its own previous ids (mono is boot-monotonic), so no run can be answered with the previous run's stored responses
    log_info "[g2-provider] registered: verified-demote — vantage A host=$(_g2_url_host "$G2_VANTAGE_A") B host=$(_g2_url_host "$G2_VANTAGE_B") (URLs withheld from logs: they may carry keys), watching ${PRIMARY_UNSTAKED_PUBKEY} at the holder's staked endpoint, DELTA=${G2_DELTA}s (30s CRDS bound + ${G2_CLOCK_BUDGET}s clock budget + 5s purge/rounding)${_g2_disabled:+ — DISABLED: ${_g2_disabled}}"
    return 0
}

# ── _g2_step — the per-cycle state machine advance (called from the main loop, spare posture;
#    "main loop" stays lowercase HERE: the test harness cuts each daemon at the first line
#    matching the uppercase marker — a premature match would truncate the seam mid-region) ──
# One call = at most one bounded read-batch, never a wait: DELTA elapses across CYCLES on the mono
# clock while the loop keeps doing its normal work. State map (each transition logged):
#   idle   no incident: refresh the baseline endpoint on cadence; on incident -> arm T1
#   t1a/t1b  T1 snapshot of vantage A then B (paced): present on BOTH at the baseline endpoint ->
#            hold; on ONE -> cannot-determine, retry (blind-ish); ABSENT (parsed, not there) ->
#            not-proven, re-arm; unreachable/stale-clock -> cannot-determine, retry
#   hold   until T2 >= T1+G2_DELTA (per vantage — gated on the LATER T1 stamp): one cheap
#          alternating presence poll per paced cycle; an OBSERVED absence -> NOT-PROVEN + full
#          reset (the flip-then-flip-back kill: a re-staked holder stops re-signing the unstaked
#          entry, CRDS purges it <= 30 s — inside the hold by derivation); an unreachable poll is
#          BLINDNESS, not absence — it kills nothing and proves nothing (T2 owns the proving)
#   t2a/t2b  T2 re-snapshot of the SAME pinned vantages (per-vantage comparison, never cross) +
#            every detector, slot-advance FIRST (the clock-free one); all pass -> mint proven;
#            else per-detector cannot/no
#   proven  dormant (zero reads): the verdict ages via observed_at; past PROOF_MAX_AGE it is
#           WITHDRAWN and the machine re-arms — a provider must never serve a verdict the
#           mutation edge would refuse anyway
_g2_step() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    [[ "$_g2_registered" == "1" ]] || return 0
    [[ -z "$_g2_disabled" ]] || return 0
    local _g2p_now _g2p_hold_a _g2p_hold_b _g2p_url _g2p_lab
    _g2p_now=$(mono_now)
    if ! _g2_incident_active; then
        [[ "$_g2_state" != "idle" ]] && { log_info "[g2-provider] episode closed — attempt gen=${_g2_gen} dropped (state ${_g2_state})"; _g2_reset "idle (no incident)"; }
        _g2_answer="cannot"; _g2_reason="idle (no incident)"
        # baseline capture/refresh — PRE-INCIDENT ONLY (§2.4 state 1): the endpoint is pinned from
        # the era the holder was healthy. It is not proof-critical in the dangerous direction: the
        # unstaked ContactInfo is CRDS-SIGNED by the unstaked key itself (no third party can
        # fabricate it — research-setidentity-gossip-semantics.md condition 4), so a wrong/forged
        # baseline endpoint can only make the real entry NOT match -> not-proven, never proven.
        if [[ $_g2_baseline_ts -eq 0 || $(( _g2p_now - _g2_baseline_ts )) -ge $_G2_BASELINE_REFRESH_SECS ]]; then
            _g2_flip=$(( 1 - _g2_flip ))
            if [[ $_g2_flip -eq 1 ]]; then _g2p_url="$G2_VANTAGE_A"; _g2p_lab="A"; else _g2p_url="$G2_VANTAGE_B"; _g2p_lab="B"; fi
            local _g2p_body _g2p_rc _g2p_ep
            _g2p_body=$(curl -s -m 5 "$_g2p_url" -X POST -H "Content-Type: application/json" -H "Cache-Control: no-cache" -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null)
            _g2p_rc=$?
            _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above); no-op outside the armed unit
            _g2_baseline_ts=$_g2p_now
            if [[ $_g2p_rc -eq 0 ]] && echo "$_g2p_body" | jq -e '.result' &>/dev/null; then
                _g2p_ep=$(echo "$_g2p_body" | jq -r --arg sp "$STAKED_PUBKEY" '.result[]? | select(.pubkey == $sp) | .gossip // empty' 2>/dev/null | head -1)
                if [[ -n "$_g2p_ep" && "$_g2p_ep" != "$_g2_staked_endpoint" ]]; then
                    log_info "[g2-provider] baseline: holder's STAKED ContactInfo at ${_g2p_ep} (vantage ${_g2p_lab}${_g2_staked_endpoint:+; was ${_g2_staked_endpoint}})"
                    _g2_staked_endpoint="$_g2p_ep"
                fi
                # staked entry absent on this read: KEEP the captured baseline — the staked entry
                # lingers ~48 h in CRDS, so visible-then-gone means vantage trouble, not a demote.
            fi
        fi
        return 0
    fi
    case "$_g2_state" in
        idle)
            if [[ -z "$_g2_staked_endpoint" ]]; then
                _g2_answer="cannot"; _g2_reason="no baseline captured pre-incident — endpoint anchor unknown"
                if [[ $_g2_nobl_warned -eq 0 ]]; then
                    _g2_nobl_warned=1
                    log_warn "[g2-provider] incident open but NO baseline endpoint was captured pre-incident (daemon started mid-episode?) — verified-demote answers cannot-determine for this episode; the timer path governs"
                fi
                return 0
            fi
            _g2_arm "incident open (the Option-A trigger surface: a suspected relinquish episode)"
            _g2_answer="cannot"; _g2_reason="attempt gen=${_g2_gen} armed — T1 sampling"
            ;;
        t1a|t2a)
            # pace guard (the _recheck_abort_alert 0-sentinel idiom: the FIRST read is never made
            # to wait; only repeats are paced)
            if [[ ${_g2_last_read_ts:-0} -gt 0 ]]; then
                [[ $(( _g2p_now - _g2_last_read_ts )) -lt $_G2_READ_PACE_SECS ]] && return 0
            fi
            _g2_last_read_ts=$_g2p_now
            _g2_snap "$G2_VANTAGE_A" "A"
            if [[ $_g2_snap_ok -ne 1 ]]; then
                _g2_answer="cannot"; _g2_reason="${_g2_snap_why} (${_g2_state})"
                return 0
            fi
            if [[ $_g2_snap_fresh -ne 1 ]]; then
                _g2_answer="cannot"; _g2_reason="vantage A cluster-time skew ${_g2_snap_skew}s outside ±${G2_CLOCK_BUDGET}s budget (${_g2_state}) — snapshot cannot testify about NOW (replay/frozen view)"
                log_warn "[g2-provider] ${_g2_reason}"
                _g2_env_alert "⚠️ G2 vantage A answers with cluster time ${_g2_snap_skew}s off this spare's clock (budget ±${G2_CLOCK_BUDGET}s) — replayed/frozen view or broken clock; verified-demote holds cannot-determine."
                return 0
            fi
            if [[ $_g2_snap_present -ne 1 ]]; then
                _g2_answer="no"; _g2_reason="unstaked entry ABSENT at ${_g2_staked_endpoint} on vantage A (${_g2_state})${_g2_snap_misplaced:+ — seen at DIFFERENT endpoint ${_g2_snap_misplaced}: a publisher elsewhere proves nothing about THIS box}"
                if [[ "$_g2_state" == "t2a" ]]; then
                    log_warn "[g2-provider] T2 absence on vantage A after $(( _g2p_now - _g2_t1_ts_a ))s of hold — NOT-PROVEN, full reset (flip-back kill): ${_g2_reason}"
                    _g2_arm "re-arm after T2 absence on A"
                fi
                return 0
            fi
            if [[ "$_g2_state" == "t1a" ]]; then
                _g2_t1_ts_a=$_g2p_now; _g2_t1_hash_a="$_g2_snap_hash"; _g2_t1_slot_a=$_g2_snap_slot
                _g2_state="t1b"; _g2_reason="T1 vantage A captured — sampling B"
            else
                # slot-advance, vantage A [g2-det-slot-advance] (panel fix round, G2-B1 layer 2):
                # the confirmed head this vantage returned IN THE SAME RESPONSE as the T2 payload
                # must be at least G2_SLOT_ADVANCE_FLOOR slots ahead of the one it returned with
                # its T1 payload. This is the anti-replay/anti-cache duty, moved here from the
                # whole-body compare below: a stored answer replays ITS slot, and a stored slot
                # does not advance. Clock-free — it trusts neither this spare's clock nor the
                # cluster's. A genuinely stalled cluster (or a vantage stuck in replay) advances
                # too little and lands cannot-determine: availability, never safety.
                if [[ $(( _g2_snap_slot - _g2_t1_slot_a )) -lt $G2_SLOT_ADVANCE_FLOOR ]]; then
                    _g2_answer="cannot"; _g2_reason="vantage A confirmed head advanced only $(( _g2_snap_slot - _g2_t1_slot_a )) slots across $(( _g2p_now - _g2_t1_ts_a ))s (T1 slot ${_g2_t1_slot_a} -> T2 slot ${_g2_snap_slot}); REQUIRED: >= ${G2_SLOT_ADVANCE_FLOOR} — a frozen/replayed head or a stalled cluster cannot testify about NOW, cannot-determine"
                    log_warn "[g2-provider] ${_g2_reason}"
                    _g2_env_alert "⚠️ G2 vantage A advanced only $(( _g2_snap_slot - _g2_t1_slot_a )) slots in $(( _g2p_now - _g2_t1_ts_a ))s (floor ${G2_SLOT_ADVANCE_FLOOR}) — a replayed/frozen chain head or a stalled cluster; verified-demote holds cannot-determine."
                    _g2_arm "re-arm after slot-advance floor on A"
                    return 0
                fi
                # node-table advance, vantage A [g2-det-advance-a]. WHAT THIS CATCHES, EXACTLY
                # (panel fix round, G2-B2 — the shipped v1 comment claimed more than the mechanism
                # delivers): the fingerprint is over the WHOLE getClusterNodes result, so identity
                # across the hold catches a TOTALLY FROZEN response — a naive whole-payload cache.
                # It does NOT prove the unstaked-at-endpoint entry was re-observed live: on real
                # mainnet the body churns constantly (measured: three consecutive reads differ in
                # size — verify-rpc-batch-and-churn.md, private tree), so a frozen proof entry
                # riding on other nodes' churn passes this compare. That case is owned by the
                # slot-advance layer above, not here. Hashing the proof projection instead would
                # NOT help: in the honest case the projection is IDENTICAL at T1 and T2 — that
                # identity IS the hold being proven.
                # WHY BYTE-DISTINCTNESS STILL MATTERS (the physical argument, B2.3): a single
                # source that KEEPS the stale unstaked entry across the whole G2_DELTA hold must
                # either FREEZE its CRDS table — a local clock slow enough to reject fresh gossip
                # stops the body churning, and this layer plus the cross-vantage compare fire — or
                # genuinely re-sign it, which means a LIVE publisher, i.e. the true proof. That
                # churn-vs-purge tension is what this layer is really buying. A future maintainer
                # relaxing it is removing that, not removing a redundant cksum.
                if [[ "$_g2_snap_hash" == "$_g2_t1_hash_a" ]]; then
                    _g2_answer="cannot"; _g2_reason="vantage A payload BYTE-IDENTICAL across $(( _g2p_now - _g2_t1_ts_a ))s (fingerprint ${_g2_snap_hash}) — cache suspected, cannot-determine"
                    log_warn "[g2-provider] ${_g2_reason}"
                    _g2_env_alert "⚠️ G2 vantage A served a byte-identical getClusterNodes payload $(( _g2p_now - _g2_t1_ts_a ))s apart — a cache in front of the RPC; verified-demote holds cannot-determine. Pin a non-cached vantage."
                    _g2_arm "re-arm after cache suspicion on A"
                    return 0
                fi
                _g2_t2_hash_a="$_g2_snap_hash"; _g2_t2_slot_a=$_g2_snap_slot
                _g2_state="t2b"; _g2_reason="T2 vantage A verified — sampling B"
            fi
            ;;
        t1b|t2b)
            if [[ ${_g2_last_read_ts:-0} -gt 0 ]]; then
                [[ $(( _g2p_now - _g2_last_read_ts )) -lt $_G2_READ_PACE_SECS ]] && return 0
            fi
            _g2_last_read_ts=$_g2p_now
            _g2_snap "$G2_VANTAGE_B" "B"
            if [[ $_g2_snap_ok -ne 1 ]]; then
                _g2_answer="cannot"; _g2_reason="${_g2_snap_why} (${_g2_state})"
                return 0
            fi
            if [[ $_g2_snap_fresh -ne 1 ]]; then
                _g2_answer="cannot"; _g2_reason="vantage B cluster-time skew ${_g2_snap_skew}s outside ±${G2_CLOCK_BUDGET}s budget (${_g2_state}) — snapshot cannot testify about NOW (replay/frozen view)"
                log_warn "[g2-provider] ${_g2_reason}"
                _g2_env_alert "⚠️ G2 vantage B answers with cluster time ${_g2_snap_skew}s off this spare's clock (budget ±${G2_CLOCK_BUDGET}s) — replayed/frozen view or broken clock; verified-demote holds cannot-determine."
                return 0
            fi
            if [[ $_g2_snap_present -ne 1 ]]; then
                if [[ "$_g2_state" == "t1b" ]]; then
                    # present on ONE vantage only — a half-witnessed world is blind-ish, not proof
                    # and not disproof: cannot-determine, and the whole T1 pair re-samples (the two
                    # T1 reads must be near-contemporaneous or the "both vantages" claim is a splice).
                    _g2_answer="cannot"; _g2_reason="unstaked entry on vantage A but ABSENT on B at T1${_g2_snap_misplaced:+ (B sees it at ${_g2_snap_misplaced})} — one-vantage view, retrying the T1 pair"
                    _g2_state="t1a"
                else
                    _g2_answer="no"; _g2_reason="unstaked entry ABSENT at ${_g2_staked_endpoint} on vantage B at T2${_g2_snap_misplaced:+ — seen at DIFFERENT endpoint ${_g2_snap_misplaced}}"
                    log_warn "[g2-provider] T2 absence on vantage B after $(( _g2p_now - _g2_t1_ts_b ))s of hold — NOT-PROVEN, full reset (flip-back kill): ${_g2_reason}"
                    _g2_arm "re-arm after T2 absence on B"
                fi
                return 0
            fi
            # cross-vantage identity [MY-1, reviewer-flagged addition] [g2-det-crossvantage]: two
            # DISTINCT bank-bearing vantages each hold a private CRDS table and serialize it in
            # their own iteration order — byte-identical node tables from both are not
            # "agreement", they are ONE source wearing two names.
            # WHAT THIS CATCHES, EXACTLY (panel fix round, G2-B2 — the shipped v1 comment claimed
            # more): byte-identity across vantages catches a shared source that serves the SAME
            # bytes to both. It does NOT catch one source that varies anything per vantage (a
            # request-id echo, a re-serialization, an injected nonce) — that was executed and
            # minted. Byte-distinctness is therefore NECESSARY, NOT SUFFICIENT, for "two failure
            # domains". The enforceable part of that requirement lives at the ARM: identical URLs
            # / identical hostnames (the startup tripwire below) and identical RESOLVED ADDRESS
            # SETS (REFUSE[P6-vantage]). Two genuinely different IPs belonging to one provider
            # remain an OPERATOR responsibility — stated plainly here and in the manual, not
            # pretended away.
            if [[ "$_g2_state" == "t1b" && -n "$_g2_t1_hash_a" && "$_g2_t1_hash_a" == "$_g2_snap_hash" ]]; then
                _g2_answer="cannot"; _g2_reason="T1 payloads BYTE-IDENTICAL across vantages A and B (fingerprint ${_g2_snap_hash}) — one source suspected behind two names"
                log_warn "[g2-provider] ${_g2_reason}"
                _g2_env_alert "⚠️ G2 vantages A and B served BYTE-IDENTICAL getClusterNodes payloads — they are likely one provider/cache behind two names (no independent corroboration); verified-demote holds cannot-determine. Use two genuinely distinct providers."
                _g2_arm "re-arm after cross-vantage identity at T1"
                return 0
            fi
            if [[ "$_g2_state" == "t2b" && -n "$_g2_t2_hash_a" && "$_g2_t2_hash_a" == "$_g2_snap_hash" ]]; then
                _g2_answer="cannot"; _g2_reason="T2 payloads BYTE-IDENTICAL across vantages A and B (fingerprint ${_g2_snap_hash}) — one source suspected behind two names"
                log_warn "[g2-provider] ${_g2_reason}"
                _g2_env_alert "⚠️ G2 vantages A and B served BYTE-IDENTICAL getClusterNodes payloads — they are likely one provider/cache behind two names (no independent corroboration); verified-demote holds cannot-determine. Use two genuinely distinct providers."
                _g2_arm "re-arm after cross-vantage identity at T2"
                return 0
            fi
            if [[ "$_g2_state" == "t1b" ]]; then
                _g2_t1_ts_b=$_g2p_now; _g2_t1_hash_b="$_g2_snap_hash"; _g2_t1_slot_b=$_g2_snap_slot
                _g2_state="hold"
                _g2_answer="cannot"; _g2_reason="hold 0s/${G2_DELTA}s — T1 stamps A=${_g2_t1_ts_a} B=${_g2_t1_ts_b}"
                log_info "[g2-provider] T1 complete gen=${_g2_gen}: unstaked entry at ${_g2_staked_endpoint} on BOTH vantages (stamps A=${_g2_t1_ts_a} B=${_g2_t1_ts_b}, batched slots A=${_g2_t1_slot_a} B=${_g2_t1_slot_b}) — holding ${G2_DELTA}s"
            else
                # slot-advance, vantage B [g2-det-slot-advance] (same mechanism as A)
                if [[ $(( _g2_snap_slot - _g2_t1_slot_b )) -lt $G2_SLOT_ADVANCE_FLOOR ]]; then
                    _g2_answer="cannot"; _g2_reason="vantage B confirmed head advanced only $(( _g2_snap_slot - _g2_t1_slot_b )) slots across $(( _g2p_now - _g2_t1_ts_b ))s (T1 slot ${_g2_t1_slot_b} -> T2 slot ${_g2_snap_slot}); REQUIRED: >= ${G2_SLOT_ADVANCE_FLOOR} — a frozen/replayed head or a stalled cluster cannot testify about NOW, cannot-determine"
                    log_warn "[g2-provider] ${_g2_reason}"
                    _g2_env_alert "⚠️ G2 vantage B advanced only $(( _g2_snap_slot - _g2_t1_slot_b )) slots in $(( _g2p_now - _g2_t1_ts_b ))s (floor ${G2_SLOT_ADVANCE_FLOOR}) — a replayed/frozen chain head or a stalled cluster; verified-demote holds cannot-determine."
                    _g2_arm "re-arm after slot-advance floor on B"
                    return 0
                fi
                # node-table advance, vantage B [g2-det-advance-b] (same mechanism and the same
                # narrowed claim as A: a TOTALLY frozen response, not a re-observed proof entry)
                if [[ "$_g2_snap_hash" == "$_g2_t1_hash_b" ]]; then
                    _g2_answer="cannot"; _g2_reason="vantage B payload BYTE-IDENTICAL across $(( _g2p_now - _g2_t1_ts_b ))s (fingerprint ${_g2_snap_hash}) — cache suspected, cannot-determine"
                    log_warn "[g2-provider] ${_g2_reason}"
                    _g2_env_alert "⚠️ G2 vantage B served a byte-identical getClusterNodes payload $(( _g2p_now - _g2_t1_ts_b ))s apart — a cache in front of the RPC; verified-demote holds cannot-determine. Pin a non-cached vantage."
                    _g2_arm "re-arm after cache suspicion on B"
                    return 0
                fi
                # ── the verdict-minting site (all detectors passed on both vantages) ──
                # D2 COMPOSITION (the D4-arithmetic class, stated where the verdict is born): this
                # snapshot pair CANNOT see flip-back-then-vote after this read — the recheck's
                # staked-vote pin (_fresh_proof_recheck) owns that direction at the mutation edge
                # (6.4 wiring), and _proof_age_edge_check bounds THIS verdict's staleness there:
                # observed_at below is the T2 read stamp, so the edge check measures exactly the
                # window this proof has been aging. Different objects — the pin bounds BEHAVIOR,
                # the edge bounds STALENESS — they compose, they never merge.
                # SEVERITY OF A FALSE PROOF (panel fix round, B3 — verified by reading BLOCK6-PLAN
                # §5 and §6.4 before stating it): the gate is an ADDITIONAL requirement placed IN
                # FRONT of the staked mutation, never a trigger for one. The pre-existing,
                # live-tested v0.6.x path — delinquency detection, the vote-frozen observation and
                # _fresh_proof_recheck — must still pass on its own. So a false PROVEN here cannot
                # BY ITSELF cause a take; it can only fail to BLOCK a take that logic already
                # authorized. A double-sign therefore needs BOTH a false G2 proof AND a
                # false-frozen vote observation of a holder that is in fact alive and voting.
                _g2_t2_ts=$_g2p_now
                _g2p_hold_a=$(( _g2_t2_ts - _g2_t1_ts_a )); _g2p_hold_b=$(( _g2_t2_ts - _g2_t1_ts_b ))
                _g2_verdict="proven=yes|provider=verified-demote|observation_id=g2:gen=${_g2_gen}:t1=${_g2_t1_ts_a}:t2=${_g2_t2_ts}|vantage=${_liveness_first_provider:-}|obs_since=${_liveness_obs_since:-0}|blind_until=${_last_blind_end:-0}|observed_at=${_g2_t2_ts}"
                _g2_state="proven"; _g2_answer="yes"
                _g2_reason="proven gen=${_g2_gen}: held ${_g2p_hold_a}s(A)/${_g2p_hold_b}s(B) >= ${G2_DELTA}s"
                log_warn "[g2-provider] verified-demote PROVEN gen=${_g2_gen}: holder's unstaked identity at ${_g2_staked_endpoint} held ${_g2p_hold_a}s (A) / ${_g2p_hold_b}s (B) >= ${G2_DELTA}s on both pinned vantages, confirmed heads advanced $(( _g2_t2_slot_a - _g2_t1_slot_a )) (A) / $(( _g2_snap_slot - _g2_t1_slot_b )) (B) slots >= ${G2_SLOT_ADVANCE_FLOOR} with each slot batched INTO the response carrying the proof, node tables advanced per vantage, cross-vantage distinct, cluster-time within ±${G2_CLOCK_BUDGET}s — the demoted state is live NOW (observed_at=${_g2_t2_ts}; the gate is not wired into any take path in this build)"
            fi
            ;;
        hold)
            if [[ $(( _g2p_now - _g2_t1_ts_b )) -ge $G2_DELTA ]]; then
                _g2_state="t2a"
                _g2_reason="hold complete ($(( _g2p_now - _g2_t1_ts_b ))s >= ${G2_DELTA}s) — T2 re-snapshot"
                return 0
            fi
            _g2_answer="cannot"; _g2_reason="hold $(( _g2p_now - _g2_t1_ts_b ))s/${G2_DELTA}s"
            if [[ ${_g2_last_read_ts:-0} -gt 0 ]]; then
                [[ $(( _g2p_now - _g2_last_read_ts )) -lt $_G2_READ_PACE_SECS ]] && return 0
            fi
            _g2_last_read_ts=$_g2p_now
            _g2_flip=$(( 1 - _g2_flip ))
            if [[ $_g2_flip -eq 1 ]]; then _g2p_url="$G2_VANTAGE_A"; _g2p_lab="A"; else _g2p_url="$G2_VANTAGE_B"; _g2p_lab="B"; fi
            local _g2p_body2 _g2p_rc2 _g2p_pk2 _g2p_ep2 _g2p_seen2
            _g2p_body2=$(curl -s -m 5 "$_g2p_url" -X POST -H "Content-Type: application/json" -H "Cache-Control: no-cache" -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null)
            _g2p_rc2=$?
            _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above); no-op outside the armed unit
            if [[ $_g2p_rc2 -ne 0 ]] || ! echo "$_g2p_body2" | jq -e '.result' &>/dev/null; then
                return 0   # blind poll: unreachable is NOT absence — it kills nothing and proves nothing (T2 owns the proving)
            fi
            _g2p_seen2=0
            # ALL gossip values scanned, same rule as _g2_snap (panel fix round, G2-N2): present
            # iff ANY entry for the watched key sits at the baseline endpoint. `head -1` here made
            # an elsewhere-first ordering read as a mid-hold ABSENCE, which KILLS the attempt —
            # the same false negative as the T1/T2 site, and louder.
            # shellcheck disable=SC2086
            for _g2p_pk2 in $PRIMARY_UNSTAKED_PUBKEY; do
                _g2p_ep2=$(echo "$_g2p_body2" | jq -r --arg pk "$_g2p_pk2" --arg ep "$_g2_staked_endpoint" '[ .result[]? | select(.pubkey == $pk) | .gossip // empty ] | if (index($ep) != null) then "1" else "0" end' 2>/dev/null)
                [[ "$_g2p_ep2" == "1" ]] && { _g2p_seen2=1; break; }
            done
            if [[ $_g2p_seen2 -ne 1 ]]; then
                _g2_answer="no"; _g2_reason="unstaked entry ABSENT at ${_g2_staked_endpoint} on vantage ${_g2p_lab} mid-hold ($(( _g2p_now - _g2_t1_ts_b ))s in) — flip-back"
                log_warn "[g2-provider] mid-hold absence on vantage ${_g2p_lab} — NOT-PROVEN, full reset (the flip-then-flip-back kill): ${_g2_reason}"
                _g2_arm "re-arm after mid-hold absence"
            fi
            ;;
        proven)
            # dormant (zero reads): staleness is the mutation edge's job [6.0-COND-2]. But a
            # verdict older than PROOF_MAX_AGE would be refused there anyway — serving it is
            # noise, so it is WITHDRAWN and the machine re-proves from a fresh T1 (a withdrawal,
            # never an extension: nothing here can make old evidence younger).
            case "${PROOF_MAX_AGE:-}" in ''|*[!0-9]*) : ;; *)
                if [[ $(( _g2p_now - _g2_t2_ts )) -gt $PROOF_MAX_AGE ]]; then
                    log_info "[g2-provider] proven verdict gen=${_g2_gen} aged $(( _g2p_now - _g2_t2_ts ))s > PROOF_MAX_AGE=${PROOF_MAX_AGE}s — WITHDRAWN; re-proving from a fresh T1"
                    _g2_arm "re-prove after verdict aged out"
                fi
            ;; esac
            ;;
    esac
    return 0
}

# ── _g2_provider — the registered provider fn (consumed by require_relinquish_proof) ──────────
# The gate runs providers in a $() SUBSHELL, so this is a pure STATE REPORTER: zero network, zero
# writes (a write here would be stranded in the subshell), one structured verdict line on stdout.
# proven=yes is served ONLY from the minted verdict record (stamps frozen at T2); every other
# state answers its measured cannot/no with the reason — never a boolean, never a default-yes.
_g2_provider() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    [[ "$_g2_registered" == "1" ]] || return 0
    if [[ -n "$_g2_disabled" ]]; then
        printf 'proven=cannot|provider=verified-demote|observation_id=|vantage=%s|obs_since=%s|blind_until=%s|observed_at=0|g2_state=disabled|g2_reason=%s\n' "${_liveness_first_provider:-}" "${_liveness_obs_since:-0}" "${_last_blind_end:-0}" "vantage tripwire: ${_g2_disabled}"
        return 0
    fi
    if [[ "$_g2_state" == "proven" && -n "$_g2_verdict" ]]; then
        printf '%s\n' "$_g2_verdict"
        return 0
    fi
    printf 'proven=%s|provider=verified-demote|observation_id=|vantage=%s|obs_since=%s|blind_until=%s|observed_at=0|g2_state=%s|g2_reason=%s\n' "$_g2_answer" "${_liveness_first_provider:-}" "${_liveness_obs_since:-0}" "${_last_blind_end:-0}" "$_g2_state" "$_g2_reason"
    return 0
}
# ── [g2-provider] end shared block ──

# v0.7 (Block 6.3): the [elapsed-provider] incident adapter — per-daemon, deliberately OUTSIDE the
# byte-identical region below (the _g2_incident_active pattern: role/episode facts stay per-daemon,
# the shared block stays byte-identical). On this SPARE daemon the provider keys on the SAME surface
# as G2 and the take path: an open delinquency episode (FIRST_DELINQUENT_TIME is stamped at the first
# local-delinquent sighting and cleared by every episode-close reset). The MAIN-LOOP call site sits
# in the UNSTAKED branch AFTER the Tier-1 health gate (see the call site for why).
_elapsed_incident_active() { [[ ${FIRST_DELINQUENT_TIME:-0} -gt 0 ]]; }

# ── [elapsed-provider] watchdog-elapsed (attested time) proof provider — BYTE-IDENTICAL in both daemons (test_elapsed_provider) ──
# v0.7 (Block 6.3, BLOCK6-PLAN §3/§0, DESIGN-v0.7-ADDENDUM §2.1 + the §2.4 re-adopted independent-
# head item): the second provider behind the [proof-gate] registry — TIME as proof. COST MODEL
# (reviewer condition 1, binding): the worst outcome is DOUBLE-SIGN — the spare taking while the
# holder is alive — and time is the WEAKEST evidence kind (a silence measured on a clock, never an
# observation of the relinquish itself), so every ambiguity below answers blind, no or cannot, NEVER
# proven. NOT WIRED into any take path in this build (6.4 wires the gate); inert everywhere today.
#
# THE CONDITION-4 COMMENT, AT THE PROVIDER END (the gate end carries it too — both ends of the
# temptation): the pairing token says the holder was ARMED with (watchdog W, relinquish_bound B,
# fence=real) at pairing generation N. Pairing speaks of CONFIGURATION at gen N, never of what that
# box is doing now — fence rot is invisible to the spare by design (§2.1; the holder self-enforces via
# [fence-rot]). What attestation buys here is exactly ONE thing: the right to use TIME as proof, at
# the token's bounds — and only while the token classifies ok at the ONE derivation site
# (_derive_proof_floors), checked at registration, at every evaluation AND at every serve of a
# standing verdict (6.3 fix round, M1: a token removed, turned page-only, rotted or re-paired under a
# dormant verdict withdraws it at once — the gate never sees a proof the token in force does not
# support), and only for silence observed AFTER the token now in force was adopted (N4 — "the token
# now in force" is its FULL classified line plus the stored file's identity since fix round 2, R4).
#
# WHAT A PROVEN VERDICT STANDS ON — the layer set, enumerated so "complete" stays a measured claim
# (test_elapsed_provider (5) neuters each layer ALONE and observes the fall-through to a NAMED surviving
# layer, then neuters ALL of them and observes the forged acceptance come back — on two archetypes: the
# seam-regression line (5a)–(5d) and the REACHABLE post-blindness state (5e)–(5h)):
#   [elapsed-token]  the stored token classifies ok through _derive_proof_floors (fence=real, crc-valid,
#                    canonical fields, floor converged and >= TAKEOVER_DELAY) — the floors are READ from
#                    that one site, never re-derived here (the constants census in test_proof_gate stays
#                    exact); at serve time it must still classify ok with the gen the verdict carries (M1)
#                    and still BE the token the verdict was minted under (fix round 2, R4 — the same full
#                    key as below); and the silence counts only from when this provider first saw the
#                    token now in force — a provider-local mono stamp per TOKEN, keyed on its full
#                    classified line (gen, watchdog, relinquish_bound, fence, host, crc) AND the stored
#                    file's identity (inode, size, change time), so ANY change of the stored file — a
#                    same-gen re-pair with other bounds, another host's token, a rewrite back to the same
#                    bytes that no step saw — is a new adoption, and a withdrawal for a token reason clears
#                    it: a re-pair never lends its bounds to silence measured under another token (N4, R4).
#                    A symlinked token (fix round 4, W3) or token directory (fix round 5, R-SYM) never
#                    proves; the blind spots left are named at _elapsed_tok_ident
#   [elapsed-blind]  no STAMPED blindness since the start: the Block-3 seam shows an observed span this
#                    episode (_liveness_obs_since > 0 — a stamped blind cycle zeroes it) and a blind_until
#                    newer than a floor refuses on its OWN line (defense in depth under a seam whose
#                    observed span failed to restart). Stretches nobody TRIED to observe are not stamped
#                    and do not restart the clock: lastVote's on-chain monotonicity and the head-checked
#                    final read cover them (Block 3's argument for unprobed stretches)
#   [elapsed-floor]  silence on this spare's MONO clock since the start of that observed span >=
#                    elapsed_floor = W + B + MARGIN_ELAPSED (the derivation site says why each term) — at
#                    the mint; and at every serve the re-derived floor must not exceed the silence the
#                    verdict was minted on (M1: a raised bound withdraws the verdict it no longer covers)
#   [elapsed-gap]    the head read landed within ELAPSED_HEAD_GAP_MAX (derived at the ONE derivation
#                    site) of the payload read — measured op to op, each stamp taken right after its op's
#                    post-op pet; the bank moves while the gap runs, so a wider gap shifts the two-sided
#                    compare below by the slot rate × the gap and the compare is not meaningful → BLIND
#                    (fix round 2, R3 — FX-2; see the head paragraph below for what it bounds)
#   [elapsed-head]   the liveness payload's cluster-max lastVote within ±N_HEAD slots of an INDEPENDENT
#                    head: this spare's OWN bank (LOCAL_RPC getSlot, commitment=processed)
#   [elapsed-own]    (Block 6.3.1, D2) no OWN-BANK "holder voting" observation inside the silence: its start
#                    is max(observed_since, blind_until, token adoption, [own-view] _own_bank_active_time) —
#                    a LOCAL not-delinquent read inside the open episode, or a VOTING own-view veto, restarts
#                    the silence; at the mint (a floor from it) AND at every serve (a later one withdraws)
#   [elapsed-rate]   (Block 6.3.1, D4 e) this spare's OWN confirmed head — ONE head at two TIMES: the
#                    [own-view] samples at the silence start and now — advanced at a provable >= 2.5 slots/s
#                    over the silence span (the abstaining bound 2·Δslot >= 5·(Δt + 1) over at least
#                    ELAPSED_RATE_MIN_SPAN), else BLIND: N_HEAD is a count of SLOTS, and a slow cluster would
#                    stretch it past MARGIN_ELAPSED − 1 seconds (the derivation site says why)
#   [elapsed-seam]   at every SERVE (the reporter's _elapsed_verdict_why — the dormant step's re-check
#                    too): the seam still shows an observed span (observed_since > 0) and the freshness
#                    triple the verdict carries (vantage / observed_since / blind_until) is still the
#                    seam's — any change withdraws it (6.3 fix round: T1 — the REACHABLE post-blindness
#                    state, _note_blind_cycle zeroing observed_since under a kept pin, is refused here
#                    even with [elapsed-blind] gone; M7 — a vantage re-pin under a standing verdict can
#                    no longer leave the served triple disagreeing with dump_freshness)
# and, below them, the observation itself: ONE fresh read through the ONE liveness sampler
# (get_staked_liveness_sample) on the episode's PINNED vantage, in which the holder's staked lastVote
# has not moved past the episode baseline — the read the silence measurement rests on (observed_at).
#
# WHY THIS SPARE'S OWN BANK IS THE HEAD (Block 6.3 D0, executed on the real main loop in
# test_elapsed_provider §11): every other input of the take path's liveness surface — external
# confirm, the vote-FROZEN sample, the mutation-edge recheck and this provider's own silence — rides
# TIER2_RPC/TIER3_RPC, where one intermediary can serve a LAGGED view whose cluster-max still
# advances (the Block-3 tip guard tests advance, not rate). LOCAL_RPC does not traverse them: no
# TIER2/TIER3 intermediary can lower this head to hide a lagged view. commitment=processed is
# load-bearing BOTH ways — the RPC default (finalized, ~32 slots behind) would alone understate the
# view's lag by more than N_HEAD (the unsafe direction) and would put every live view ~32 slots AHEAD
# of the head (a permanent false blind). The compare is TWO-SIDED ("within"): the view more than
# N_HEAD behind this bank is a lagged fleet; this bank more than N_HEAD behind a live view is a stale
# REFERENCE — a lagging or cut-off spare, which the Tier-1 gate does not catch (agave's getHealth
# compares the node against what its OWN blockstore has observed, so a node that cannot observe the
# cluster moving on reads ok — test_elapsed_provider (11e)/(11h)). Both read BLIND: availability,
# never safety. THE GAP (6.3 fix round 2, R3 — FX-2): the head is read AFTER the payload, and the
# bank moves while the time between the two answers runs — that time inflates the view-behind side
# and DEFLATES the bank-behind side by the slot rate x the time, so a bank lagging a live view by up
# to N_HEAD + rate x (that time) slots still passes: the HIDDEN LAG. [elapsed-gap] bounds the part a
# stamp can see — from the sampler's return (after the payload op's post-op pet and its parse) to
# the head read's completion (after its pet): <= ELAPSED_HEAD_GAP_MAX = 1 s measured on the
# truncating mono clock, < 2 s true, or BLIND. Not stamped, named: the payload op's OWN pet and the
# sampler's parse — they run inside the sampler's $() (the stamp that sat there was M3's field,
# reverted in R1); the parse MEASURED ~0.11 s (mac test box, bash 3.2: the real sampler, 20 runs on
# a 2,001-account 830 KB payload), the pet a datagram (4 ms measured). The time between the answers
# is therefore under 2.2 s on a healthy host — a hidden lag under 6 slots at 2.5 slots/s and under 9
# at 3.7 (docs/SAFETY.md, Slot time), on top of N_HEAD = 22 (25 before 6.3.1) — and under 9.2 s at the house
# bound-counting with the payload's pet stalled at its full 7 s: under 23 slots at 2.5/s, under 35 at
# 3.7. (The text this replaces said "<= 7 s, ~17 slots": it counted the payload's pet and missed the
# head read's own curl -m 5 + pet, which nothing bounded — MEASURED, every read at its bound and every
# pet 7 s, the pre-fix tree MINTED with this bank 50-55 slots behind the view; since R3 that world
# reads HEAD GAP, blind.)
# WHAT [elapsed-gap] STILL DOES NOT BOUND (6.3 fix round 3, S5 — CC2-2/P3-R3-1): the payload's OWN
# snapshot -> delivery. The sampler's getVoteAccounts answer is computed at the server at REQUEST time
# and arrives up to its own curl -m 10 later, so the view it reports is a snapshot up to that much older
# than the arrival the stamp records — a hidden lag of rate x (payload snapshot -> delivery), up to 25
# slots at 2.5/s and 37 at 3.7. It is reachable ONLY when the view is itself stale-on-arrival (a slow or
# early-snapshot external provider), i.e. inside the "bank and view lagging together" residual below; a
# live-and-current view carries a snapshot within its transfer time. DOCUMENTED RESIDUAL, not bounded by
# ELAPSED_HEAD_GAP_MAX (that stamp is the ANSWER's arrival, not its snapshot): a provider that snapshots
# at request and delivers 9 s later with free pets mints with the bank 44 slots (~18 s) behind the live
# chain = N_HEAD 22 + 22 at 2.5 slots/s (47 = 25 + 22 before 6.3.1; MEASURED; pinned as a DOCUMENTED
# RESIDUAL, test_elapsed_provider (5l)). Bounding it would need the sampler to stamp BEFORE its
# call and treat (head answer - payload request) as the gap, which fails toward blind on every slow tier;
# deferred with the gate's wiring (6.4). No change to ELAPSED_HEAD_GAP_MAX here.
# WHAT IT DOES NOT SEE, named: this bank and the view lagging TOGETHER — a view that trails the chain
# while this bank trails it by as much (the head compare is relative); the spare partitioned together
# with its tiers after the episode opened used to be this class too (its processed bank freezes within
# ~8 votes and the co-partitioned view with it — the compare passes and the provider MINTED on the 6.3 build,
# test_elapsed_provider (11i)) — since 6.3.1 [elapsed-rate] refuses it: a frozen own head advances at 0
# slots/s (blind); a host suspend or VM pause the uptime clock counts meets the floor with no observation
# and ends on one read;
# a bank at the same height on ANOTHER fork (the compare is on slot NUMBERS); and a splicer that
# proxies the head LIVE while freezing the staked lastVote passes it by construction — lag is what it
# measures, splicing is not (docs/SAFETY.md, the standing shared-input property: on EVERY config this
# provider's silence and the take path's vote-FROZEN observation are ONE input).
#
# BLINDNESS IS LIFE, THROUGH THE SEAM — and this region WRITES NOTHING to it: _liveness_obs_since
# re-pins at every observed life (the VOTING verdicts) and resets on every stamped blind cycle, so the
# silence clock restarts exactly as Block 3 defines it (every one of those stamps is taken AFTER the
# answer that established it — 6.3 fix round, M2). The provider's OWN unusable read answers blind and
# proves nothing; it is NOT stamped as a blind cycle, and life the provider sees is NOT re-based
# here (the take path's vote-liveness gate registers it, with the full N3 re-anchor, against the SAME
# unmoved pin). Why not stamping is sound: a verdict is minted only on a USABLE read compared against
# the episode pin, and lastVote is monotonic on-chain, so a vote landed while this provider could not
# read shows as an advance at its next usable read — the argument Block 3 records for unprobed
# stretches; the S-3 hazard that made blindness-is-life necessary for the N3 anchor (an anchor that
# predates the blindness) cannot arise here, because the silence starts at the observed span, which
# the seam re-pins after every stamped blindness. And unwired means unwired: this build must not move
# the take path's anchor through a provider's side effect.
#
# STRUCTURALLY INERT everywhere today: every entrypoint that READS no-ops unless _watchdog_active AND
# _proof_role_is_spare AND registered (a valid token at startup) — zero reads and zero events on every
# un-armed, holder or unpaired host (census-asserted in test_elapsed_provider). The one call that runs
# there is the standby's STAKED-branch _elapsed_reset: it rewrites only this region's own in-memory
# verdict variables (no read, no event, no seam write).
# A PER-CYCLE STEP, never a blocking wait: zero NETWORK reads below its floor and while a minted
# verdict stands (dormant); at most ONE evaluation per paced cycle. Every step with an open incident —
# the dormant verdict's re-check included — and every serve of a standing verdict re-classifies the
# stored token at the derivation site: a local file read + cksum, ~20 ms measured (mac test box; ~8 ms
# on Linux), ZERO network (M1: dormant is zero-NETWORK, no longer zero-I/O). Worst added gap per cycle
# (the A3-style census — the evaluation MEASURED at 55 s + glue in test_elapsed_provider (12c-tail),
# 46 s before 6.3.1 fix round 2 put an own-head sample between the two tiers; since 6.3 fix round 2 (R3)
# that worst evaluation answers HEAD GAP, blind — it never mints):
#     below floor / dormant proven / paced / not registered : zero network reads               ~  0 s
#     evaluation: the sampler (T2 curl -m 10 + pet 7 s, then T3 curl -m 10 + pet 7 s)         = 34 s
#                 + (6.3.1 fix round 2, S2) the own-head sample between them (curl -m 2 + pet 7 s) = 9 s
#                 + the head read (curl -m 5 + pet 7 s) + parse glue (~2 s)                   = 14 s
#                                                                           worst evaluation  = 57 s
# (a pet is `timeout -k 2 5`, counted as 7 s — the house bound-counting.) Every read is petted
# post-op (the sampler pets its own; the head read below) — a timeout return IS completion (FF-B1).
# The op that precedes this step on the standby — Tier-1's getSlot (curl -m 3) — is petted too since
# the 6.3 fix round (M6): unpetted, it and the sampler's T2 read stacked into a MEASURED 20 s gap
# between consecutive pets. MEASURED now, the same house bound-counting world (every read at its full
# -m bound, every pet 7 s, T2 failing — test_elapsed_provider (12f)): at most 17 s between consecutive
# pets through this step = one op + one pet < WatchdogSec 30. Always the SAFE direction: a slow
# evaluation can only make this spare reach its own take gates LATER. State is DELIBERATELY
# memory-only (never in save_state): a restarted daemon re-evaluates from the seam.
_ELAPSED_READ_PACE_SECS=2        # min seconds between evaluations while candidate-but-not-proven — bounds TIER2/TIER3 load under the 1 s turbo loop (the _G2_READ_PACE_SECS class and value); pacing only, never a proof input

_elapsed_registered=0            # registration latch (one registration per process; only with a token that classifies ok)
_elapsed_answer="cannot"         # current verdict class: cannot | blind | no | yes (every ambiguity initializes and fails toward cannot)
_elapsed_reason="not yet evaluated"  # MEASURED reason for the verdict record and logs (never a static figure)
_elapsed_verdict=""              # the minted proven verdict record (stamps frozen at the mint; ages via observed_at)
_elapsed_since=0                 # the silence start the minted verdict rests on = max(observed_since, blind_until, token adoption) at the mint
_elapsed_obs_ts=0                # the minted verdict's observed_at: the EVALUATION START (mono, taken before its fresh read) — fix round 2, R1
_elapsed_mint_silence=0          # the silence (s) the minted verdict rests on — a re-derived floor above it withdraws the verdict (M1)
_elapsed_triple=""               # the freshness triple (vantage/observed_since/blind_until) at the mint — the served triple must still be the seam's (M7)
_elapsed_tok_key=""              # the FULL key of the token this provider last adopted: its classified line + the stored file's identity ("" = none in force: the next ok classification is a NEW adoption) — N4, R4
_elapsed_tok_gen=""              # that token's gen (for the logs and reasons only — the key above decides)
_elapsed_tok_since=0             # provider-local mono stamp of that adoption — silence observed before it does not count (N4)
_elapsed_mint_key=""             # the token key the minted verdict rests on — at every serve the key in force must still be it (R4)
_elapsed_last_read_ts=0          # _ELAPSED_READ_PACE_SECS anchor (mono; 0 = the first evaluation never waits)
_elapsed_rate_for=""             # [elapsed-rate] (6.3.1): the silence start the rate anchor below belongs to ("" = none)
_elapsed_rate_anchor=""          # [elapsed-rate] (6.3.1): the FIRST [own-view] own-head sample ("pre:post:slot") taken at/after that start

# _elapsed_reset <why> — drop the verdict and back to cannot. Registration survives (it is config),
# and so does the token adoption stamp (it belongs to the token, not to an episode — the dormant
# step clears it on a withdrawal for a TOKEN reason, R4).
_elapsed_reset() {
    _elapsed_answer="cannot"; _elapsed_reason="${1:-reset}"
    _elapsed_verdict=""; _elapsed_since=0; _elapsed_obs_ts=0; _elapsed_mint_silence=0; _elapsed_triple=""; _elapsed_mint_key=""
    return 0
}

# _elapsed_tok_ident — the STORED token's identity: "<inode> <size> <change time>" of the token FILE
# (GNU/busybox stat -L -c, else BSD stat -L -f; an opaque string compared for EQUALITY only — never as a
# time). A rewrite changes it even when the bytes come back identical (the ceremony stores tmp+mv: a new
# inode or at least a new change time; an in-place edit: a new change time), so a rot-and-restore that no
# step saw is still a new token (fix round 2, R4 — the reporter runs inside the gate's $() and cannot record
# what it saw). A SYMLINK at the token path → rc 1 on every platform (fix round 4, W3 — P4-S3-REPOINT):
# round 3 (S3) keyed the link's TARGET (stat -L), which made a link re-pointed away and back invisible at
# any spacing, while the link's own identity misses every rewrite of the target — no single identity sees
# both, so a symlinked token fails toward NOT proving, with the loud reason _elapsed_tok_symlink_why prints
# (`failover arm` always stores a regular file: tmp + mv -f replaces a link). A dangling link and a link
# loop are symlinks too: rc 1 here on every platform (round 3's comment claimed that for the dangling link,
# which BSD stat -L reports as the link itself). Any other stat failure → rc 1 (nothing printed); the caller
# fails toward NOT proving. A DIRECTORY at the path yields an identity — the token classification at the ONE
# derivation site runs first everywhere and refuses it (a dangling link, a link loop and a directory all
# fail that classification first: "no pairing token stored" at startup). W3's blindness one level up (fix
# round 5, R-SYM — P5T-ANCESTOR-SYMLINK): a symlinked STATE DIRECTORY re-pointed away and back leaves the
# token file under it untouched, so no file identity sees it (proven at +100 s on every earlier tree,
# de21927 through 02c8e54) — so a token whose directory does not canonicalize to itself (cd -P / pwd -P of
# PROOF_STATE_DIR differs from PROOF_STATE_DIR as configured: a symlink anywhere on the path, or any
# spelling that is not the resolved path — a trailing '/', an internal '//', '.', '..', a relative path — a LEADING '//' is kept by pwd -P as its own root and passes, with no symlink on it) → rc 1, with
# the loud reason _elapsed_tok_symlink_why prints. Strictly tighter; AVAILABILITY: a symlinked state
# directory disables watchdog-elapsed until PROOF_STATE_DIR is pointed at the resolved path (`failover arm`
# writes through the link into that same directory). Not visible: a rewrite back to identical bytes within
# one ctime granule (a kernel tick on ns-timestamp filesystems; 1 s on ext4 with 128-byte inodes, ext3,
# HFS+) — the inode number does not help (ext4 reuses it across a tmp+mv); and the state directory's contents
# swapped away and back between two steps — a rename, a transient symlink, a mount (the key sees only the
# token file's identity: proven at +100 s on every tree, this one included — test_elapsed_provider (3l-R5a), a DOCUMENTED RESIDUAL). Zero network;
# armed + registered paths only.
_elapsed_tok_ident() {
    local _eti_f="$PROOF_STATE_DIR/pairing-token" _eti_o
    [[ -L "$_eti_f" ]] && return 1   # W3: a symlinked token never keys an adoption (see _elapsed_tok_symlink_why)
    [[ "$(CDPATH='' cd -P -- "$PROOF_STATE_DIR" 2>/dev/null && pwd -P)" == "$PROOF_STATE_DIR" ]] || return 1   # R-SYM: nor does a token whose directory is not its own resolved path
    if _eti_o=$(stat -L -c '%i %s %z' "$_eti_f" 2>/dev/null) && [[ -n "$_eti_o" && "$_eti_o" != *$'\n'* ]]; then
        printf '%s' "$_eti_o"; return 0
    fi
    if _eti_o=$(stat -L -f '%i %z %Fc' "$_eti_f" 2>/dev/null) && [[ -n "$_eti_o" && "$_eti_o" != *$'\n'* ]]; then
        printf '%s' "$_eti_o"; return 0
    fi
    return 1
}

# _elapsed_tok_symlink_why — prints the LOUD reason (rc 0) when the stored pairing token is a symlink, or
# (fix round 5, R-SYM) when its directory is not its own resolved path; else rc 1 (nothing printed). The ONE
# text the step, the reporter and the [proof-gate] posture/status lines print (fix round 4, W3). Zero
# network.
_elapsed_tok_symlink_why() {
    local _etw_p
    if [[ -L "$PROOF_STATE_DIR/pairing-token" ]]; then
        printf 'the pairing token is a symlink — store it as a regular file, as `failover arm` does (%s: a link re-pointed away and back is invisible to any one file identity, so no silence counts under it)' "$PROOF_STATE_DIR/pairing-token"
        return 0
    fi
    _etw_p=$(CDPATH='' cd -P -- "$PROOF_STATE_DIR" 2>/dev/null && pwd -P)
    [[ "$_etw_p" == "$PROOF_STATE_DIR" ]] && return 1
    printf "the pairing token's directory is reached through a symlink — point PROOF_STATE_DIR at the resolved path (PROOF_STATE_DIR=%s resolves to %s: a directory re-pointed away and back is invisible to the token file's identity, so no silence counts under it)" "$PROOF_STATE_DIR" "${_etw_p:-nothing (unresolvable)}"
    return 0
}

# _elapsed_verdict_why <now> — "" while the minted verdict still stands, else the MEASURED reason it
# no longer does. ZERO NETWORK, and no write that outlives the call: the reporter and the dormant step
# both call it inside $(), so the derivation site's globals are re-set in that subshell only. A
# verdict stands only while its episode is open; [elapsed-seam] an observed span still stands under it
# and the freshness triple it carries is still the seam's (a new observed life, a stamped blindness
# or a vantage re-pin since the mint all withdraw it — M7); [elapsed-token] the stored token STILL
# classifies ok at the ONE derivation site (a local file read + cksum — M1), with the gen its
# observation_id carries, the re-derived elapsed_floor does not exceed the silence it was minted
# on, and it is still the SAME token — its full classified line and the stored file's identity (fix
# round 2, R4: a same-gen re-pair, another host's token or a rewrite withdraws it); and it is no older
# than PROOF_MAX_AGE, measured from observed_at = the evaluation start (R1) — serving an older one is
# noise (the mutation edge refuses it anyway).
_elapsed_verdict_why() {
    local _evw_now="$1" _evw_since="${_liveness_obs_since:-0}" _evw_blind="${_last_blind_end:-0}" _evw_triple _evw_gen _evw_ident
    _elapsed_incident_active || { printf 'episode closed'; return 0; }
    # [elapsed-seam] (1) an observed span must stand under the verdict — the reachable post-blindness
    # state (T1): _note_blind_cycle zeroes observed_since and KEEPS the pin
    if [[ $_evw_since -le 0 ]]; then
        printf 'the seam moved under the verdict: no observed span now (observed_since=0 — a stamped blindness since the mint, or a verdict minted on none)'
        return 0
    fi
    # [elapsed-seam] (2) the served triple must still be the seam's (M7)
    _evw_triple="${_liveness_first_provider:-}/${_evw_since}/${_evw_blind}"   # '/'-joined: a verdict record's fields are '|'-separated
    if [[ "$_evw_triple" != "$_elapsed_triple" ]]; then
        printf 'the seam moved under the verdict: freshness triple (vantage/observed_since/blind_until) %s at the mint, now %s (observed life, a stamped blindness or a vantage re-pin since)' "$_elapsed_triple" "$_evw_triple"
        return 0
    fi
    # [elapsed-own] at SERVE time (Block 6.3.1, D2): an own-bank "holder voting" observation after the silence
    # the verdict rests on began — a LOCAL not-delinquent read in the episode, or a VOTING own-view veto — breaks it
    case "${_own_bank_active_time:-0}" in ''|*[!0-9]*) printf 'the own-bank voting stamp is unusable (%s)' "${_own_bank_active_time:-}"; return 0 ;; esac
    if [[ ${_own_bank_active_time:-0} -gt $_elapsed_since ]]; then
        printf 'the own bank showed the holder VOTING at mono %s, after the silence the verdict rests on began (%s) — its silence is broken (D2)' "${_own_bank_active_time}" "$_elapsed_since"
        return 0
    fi
    # [elapsed-token] at SERVE time (M1): the token in force must still license THIS verdict
    _derive_proof_floors || { printf 'token no longer classifies ok at the derivation site: %s' "$_proof_floor_why"; return 0; }
    _evw_gen="${_elapsed_verdict#*|observation_id=elapsed:gen=}"; _evw_gen="${_evw_gen%%:*}"
    if [[ "$_proof_token_gen" != "$_evw_gen" ]]; then
        printf 'the stored token changed under the verdict: gen=%s in force now, the verdict rests on gen=%s (re-paired: its silence restarts at the adoption)' "$_proof_token_gen" "$_evw_gen"
        return 0
    fi
    # [elapsed-floor] (the serve half, M1): the floor in force must still be covered by the minted silence
    if [[ $elapsed_floor -gt $_elapsed_mint_silence ]]; then
        printf 'the re-derived elapsed_floor %ss exceeds the %ss of silence the verdict was minted on' "$elapsed_floor" "$_elapsed_mint_silence"
        return 0
    fi
    # [elapsed-token] (the serve half of R4): the FULL token in force — its classified line and the stored
    # file's identity — must still be the one this verdict was minted under (same gen and a covered floor
    # are not enough: a same-gen re-pair with a LOWER floor, another host's token with the same bounds, a
    # rewrite back to the same bytes)
    if ! _evw_ident=$(_elapsed_tok_ident); then
        _elapsed_tok_symlink_why || printf 'the stored token file identity is unreadable (stat) — a rewrite since the mint cannot be excluded'
        return 0
    fi
    if [[ "${_proof_token_line} @ ${_evw_ident}" != "$_elapsed_mint_key" ]]; then
        printf 'the stored token changed under the verdict: the same gen=%s, but not the token it was minted under (its classified line or its stored file changed — a re-pair, another host'"'"'s token, or a rewrite; its silence restarts at the adoption)' "$_proof_token_gen"
        return 0
    fi
    case "${PROOF_MAX_AGE:-}" in ''|*[!0-9]*) printf 'PROOF_MAX_AGE unusable (%s)' "${PROOF_MAX_AGE:-unset}"; return 0 ;; esac
    if [[ $(( _evw_now - _elapsed_obs_ts )) -gt $PROOF_MAX_AGE ]]; then
        printf 'aged %ss > PROOF_MAX_AGE=%ss' "$(( _evw_now - _elapsed_obs_ts ))" "$PROOF_MAX_AGE"
        return 0
    fi
    return 0
}

# _elapsed_register — called from _proof_startup_check (armed + spare already gated there). The
# provider exists ONLY over an attested holder: a token that does not classify ok at the derivation
# site (none / invalid / page-only / non-converging / shorter than TAKEOVER_DELAY) registers NOTHING
# and emits nothing — the §2.7 posture printed by _proof_startup_check already says, loudly, that
# the holder is not attested (and that, once the gate is wired, its silence-based take is disabled).
# Registration adopts the token in force (N4: its stamp is now —
# nothing observed before this process started exists in the seam anyway), keyed on the full token
# (R4; an unreadable file identity leaves the key short, so the first evaluation re-adopts — later).
_elapsed_register() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    [[ "$_elapsed_registered" == "0" ]] || return 0
    _derive_proof_floors || { return 0; }   # [elapsed-token]
    _proof_providers="${_proof_providers:+$_proof_providers }_elapsed_provider"
    _proof_provider_labels="${_proof_provider_labels:+$_proof_provider_labels }watchdog-elapsed"
    _elapsed_registered=1
    _elapsed_tok_key="${_proof_token_line} @ $(_elapsed_tok_ident)"; _elapsed_tok_gen="$_proof_token_gen"; _elapsed_tok_since=$(mono_now)
    _elapsed_reset "registered — no evaluation yet"
    log_info "[elapsed-provider] registered: watchdog-elapsed — token gen=${_proof_token_gen} (watchdog=${_proof_token_w}s, relinquish_bound=${_proof_token_b}s, fence=real) → floor ${elapsed_floor}s of observed silence (W+B+MARGIN_ELAPSED = ${_proof_token_w}+${_proof_token_b}+${MARGIN_ELAPSED}), head cross-check ±${N_HEAD} slots against this spare's own bank (LOCAL_RPC getSlot, commitment=processed)"
    return 0
}

# ── _elapsed_step — the per-cycle evaluation (called from the main loop, spare posture, after the
#    Tier-1 gate; "main loop" stays lowercase HERE: the test harness cuts each daemon at the first
#    line matching the uppercase marker — a premature match would truncate the seam mid-region) ──
_elapsed_step() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    [[ "$_elapsed_registered" == "1" ]] || return 0
    local _es_now _es_since _es_blind _es_start _es_why _es_s _es_rest _es_ident _es_key _es_pay _es_hd _es_cur _es_ref _es_tier _es_hb _es_hrc _es_head _es_lag _es_own _es_e _es_latest _es_lpost _es_rdt _es_rds
    _es_now=$(mono_now)
    if ! _elapsed_incident_active; then
        [[ -n "$_elapsed_verdict" ]] && log_info "[elapsed-provider] episode closed — proven verdict (${_elapsed_verdict%%|observation_id=*}) dropped"
        _elapsed_reset "idle (no incident)"
        _elapsed_rate_for=""; _elapsed_rate_anchor=""   # [elapsed-rate] (6.3.1): the rate anchor belongs to the episode's silence start
        return 0
    fi
    # a minted verdict is DORMANT (zero NETWORK reads) while it stands; WITHDRAWN — never extended — the
    # moment it does not (nothing here can make old evidence younger); its re-check re-reads the token (M1)
    if [[ -n "$_elapsed_verdict" ]]; then
        _es_why=$(_elapsed_verdict_why "$_es_now")
        [[ -z "$_es_why" ]] && return 0
        log_info "[elapsed-provider] proven verdict WITHDRAWN (${_es_why}) — re-evaluating from the seam"
        # R4: a withdrawal for a TOKEN reason (M1) clears the adoption — the next ok classification is a NEW
        # adoption and its silence restarts then. (The gate's reporter runs the same check inside $() and
        # cannot clear anything; the full key below makes whatever it saw count at the next step anyway.)
        case "$_es_why" in
            "token no longer classifies ok"*|"the stored token"*|"the pairing token is a symlink"*|"the pairing token's directory"*|"the re-derived elapsed_floor"*) _elapsed_tok_key="" ;;
        esac
        _elapsed_reset "withdrawn: ${_es_why}"
        return 0
    fi
    # [elapsed-token] re-classify at the ONE derivation site at every evaluation: a token that rotted on
    # disk (or a daemon re-configured under it) since registration proves nothing from here on
    _derive_proof_floors || {
        _elapsed_tok_key=""   # N4: the next ok classification is a NEW adoption — its silence restarts then
        _elapsed_answer="cannot"; _elapsed_reason="token no longer classifies ok at the derivation site: ${_proof_floor_why}"
        return 0
    }
    # [elapsed-token] (N4 — keyed on the FULL token since fix round 2, R4) the token NOW in force: a
    # provider-local mono stamp the first time this provider sees THIS token — its exact classified line
    # AND the stored file's identity, so a same-gen re-pair, another host's token and a rewrite that no
    # step saw are all new adoptions — never count silence from before it
    if ! _es_ident=$(_elapsed_tok_ident); then
        _elapsed_tok_key=""
        _elapsed_answer="cannot"
        _elapsed_reason=$(_elapsed_tok_symlink_why) || _elapsed_reason="the stored token file identity is unreadable (stat) — a rewrite since its adoption cannot be excluded, so no silence counts under it"
        return 0
    fi
    _es_key="${_proof_token_line} @ ${_es_ident}"
    if [[ "$_es_key" != "$_elapsed_tok_key" ]]; then
        _elapsed_tok_key="$_es_key"; _elapsed_tok_gen="$_proof_token_gen"; _elapsed_tok_since=$_es_now
        log_info "[elapsed-provider] token gen=${_proof_token_gen} adopted at mono ${_es_now} (watchdog=${_proof_token_w}s, relinquish_bound=${_proof_token_b}s → floor ${elapsed_floor}s; keyed on the full token line and its stored file — any change or rewrite is a new adoption) — silence observed before its adoption does not count"
    fi
    _es_since="${_liveness_obs_since:-0}"; _es_blind="${_last_blind_end:-0}"; _es_own="${_own_bank_active_time:-0}"
    case "$_es_since" in ''|*[!0-9]*) _es_since=0 ;; esac
    case "$_es_blind" in ''|*[!0-9]*) _es_blind=0 ;; esac
    case "$_es_own" in ''|*[!0-9]*) _es_own=0 ;; esac
    # the silence start a verdict would rest on = max(observed_since, blind_until, the token's adoption, the
    # last own-bank "holder voting" observation — [elapsed-own], 6.3.1 D2)
    _es_start=$_es_since; [[ $_es_blind -gt $_es_start ]] && _es_start=$_es_blind; [[ $_elapsed_tok_since -gt $_es_start ]] && _es_start=$_elapsed_tok_since; [[ $_es_own -gt $_es_start ]] && _es_start=$_es_own
    # [elapsed-rate] bookkeeping (6.3.1, D4 e) — on EVERY step, before any floor answer: the rate anchor is the
    # FIRST [own-view] own-head sample whose PRE stamp is at or after THIS silence start. The [own-view] ring
    # keeps only OWN_HEAD_H seconds, so the anchor is captured here, one step after a start moves (a start only
    # ever moves to a recent stamp); no such sample yet → it stays pending (the rate layer answers blind).
    if [[ "$_elapsed_rate_for" != "$_es_start" ]]; then
        _elapsed_rate_anchor=""
        for _es_e in ${_own_head_ring:-}; do
            if [[ ${_es_e%%:*} -ge $_es_start ]]; then _elapsed_rate_anchor="$_es_e"; break; fi
        done
        [[ -n "$_elapsed_rate_anchor" ]] && _elapsed_rate_for=$_es_start
    fi
    # [elapsed-blind] (1) no observed span this episode (blind, or not sampled yet): the silence clock
    # has not started — nothing has been OBSERVED to be silent
    if [[ $_es_since -le 0 ]]; then
        _elapsed_answer="blind"; _elapsed_reason="no continuous observation of the holder this episode (observed_since=0: blind, or not yet sampled) — the silence clock has not started"
        return 0
    fi
    # [elapsed-blind] (2) the clock restarts at the END of blindness — on its OWN line, so a seam whose
    # observed span did not restart at a stamped blindness still cannot run the clock through it
    if [[ $_es_blind -gt 0 && $(( _es_now - _es_blind )) -lt ${elapsed_floor:-0} ]]; then
        _elapsed_answer="blind"; _elapsed_reason="blindness ended $(( _es_now - _es_blind ))s ago (blind_until=${_es_blind}); REQUIRED: >= ${elapsed_floor}s of silence observed AFTER it — the clock never runs through a STAMPED blindness"
        return 0
    fi
    # [elapsed-floor] a valid derived floor, then the observed silence against it (zero network reads below it)
    case "${elapsed_floor:-}" in ''|*[!0-9]*)
        _elapsed_answer="cannot"; _elapsed_reason="no usable derived elapsed_floor ('${elapsed_floor:-unset}')"
        return 0
    ;; esac
    if [[ $(( _es_now - _es_since )) -lt $elapsed_floor ]]; then
        _elapsed_answer="no"; _elapsed_reason="observed silence $(( _es_now - _es_since ))s < elapsed_floor ${elapsed_floor}s (W+B+MARGIN_ELAPSED; observed_since=${_es_since})"
        return 0
    fi
    # [elapsed-token] (N4) the same floor, measured from the adoption of the token now in force
    if [[ $(( _es_now - _elapsed_tok_since )) -lt $elapsed_floor ]]; then
        _elapsed_answer="no"; _elapsed_reason="the token now in force (gen ${_elapsed_tok_gen}) was adopted $(( _es_now - _elapsed_tok_since ))s ago (mono ${_elapsed_tok_since}) < elapsed_floor ${elapsed_floor}s — silence observed before its adoption does not count"
        return 0
    fi
    # [elapsed-own] (6.3.1, D2) the same floor, measured from the last own-bank "holder voting" observation
    if [[ $_es_own -gt 0 && $(( _es_now - _es_own )) -lt $elapsed_floor ]]; then
        _elapsed_answer="no"; _elapsed_reason="the own bank showed the holder VOTING $(( _es_now - _es_own ))s ago (mono ${_es_own}) < elapsed_floor ${elapsed_floor}s — no silence counts across an own-bank voting observation (D2)"
        return 0
    fi
    # pace guard (the 0-sentinel idiom: the FIRST evaluation never waits; only repeats are paced)
    if [[ ${_elapsed_last_read_ts:-0} -gt 0 ]]; then
        [[ $(( _es_now - _elapsed_last_read_ts )) -lt $_ELAPSED_READ_PACE_SECS ]] && return 0
    fi
    _elapsed_last_read_ts=$_es_now
    # the FRESH read the verdict rests on, through the ONE liveness sampler (T2→T3; it pets per op). The
    # silence is measured to _es_now (the evaluation start, before this read): conservative — and the
    # verdict's observed_at IS _es_now (fix round 2, R1: never claimed fresher than the evaluation that
    # produced it; see the tail census at the mint site).
    # fix round 2 (S2 — N-is-all over a take cycle's external reads; armed, this evaluation runs in the cycle's
    # spare posture before the take path): with two DISTINCT tiers the read runs one tier at a time — TIER2 alone,
    # and only if it yields nothing an [own-view] own-head sample and then TIER3 alone: the fence's split, the same
    # reads, order and labels as one two-tier call (the sample can only give the veto a baseline, and this
    # region's rate layer one more sample of the SAME head).
    if [[ -n "$TIER2_RPC" && -n "$TIER3_RPC" && "$TIER2_RPC" != "$TIER3_RPC" ]]; then
        _es_s=$(TIER3_RPC="" get_staked_liveness_sample) || { _own_head_sample; _es_s=$(TIER2_RPC="" get_staked_liveness_sample) || _es_s=""; }
    else
        _es_s=$(get_staked_liveness_sample) || _es_s=""
    fi
    _es_pay=$(mono_now)   # [elapsed-gap] near end: the payload read's op completed (the sampler returns after its post-op pet)
    _es_cur="${_es_s%% *}"; _es_rest="${_es_s#* }"; _es_ref="${_es_rest%% *}"
    _es_tier=""; [[ "$_es_rest" == *" "* ]] && _es_tier="${_es_rest##* }"
    if [[ -z "$_es_s" ]] || ! _canon_uint "$_es_cur" || ! _canon_uint "$_es_ref"; then   # M4: the ONE validator (the sampler already applies it)
        _elapsed_answer="blind"; _elapsed_reason="this evaluation's liveness read yielded no usable sample (both tiers failed/invalid) — proves nothing (not stamped into the seam: see the region comment)"
        return 0
    fi
    # the episode's provider pin: a silence claim is valid only same-vantage (the Block-3 A2 rule)
    if [[ -z "$_es_tier" || "$_es_tier" != "${_liveness_first_provider:-}" ]]; then
        _elapsed_answer="cannot"; _elapsed_reason="the fresh liveness payload came from vantage '${_es_tier:-none}' but the episode is pinned to '${_liveness_first_provider:-none}' — not same-vantage comparable"
        return 0
    fi
    if ! _canon_uint "${_liveness_first_vote:-}"; then
        _elapsed_answer="cannot"; _elapsed_reason="no episode baseline pinned ('${_liveness_first_vote:-}') — nothing to measure the silence against"
        return 0
    fi
    if [[ $(( _es_cur - _liveness_first_vote )) -gt ${VOTE_LIVENESS_EPSILON:-0} ]]; then
        _elapsed_answer="no"; _elapsed_reason="LIFE: the holder's staked lastVote is ${_es_cur}, $(( _es_cur - _liveness_first_vote )) slots past the episode baseline ${_liveness_first_vote} at this read — the silence is broken (the vote-liveness gate re-anchors on it; this provider never re-bases the seam)"
        return 0
    fi
    if [[ $_es_cur -lt $_liveness_first_vote ]]; then
        _elapsed_answer="cannot"; _elapsed_reason="the holder's staked lastVote went BACKWARDS (${_es_cur} < episode baseline ${_liveness_first_vote}) — inconsistent view"
        return 0
    fi
    # [elapsed-head] the INDEPENDENT head — AFTER the payload (see the region comment for what the gap does)
    _es_hb=$(curl -s -m 5 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"processed"}]}' 2>/dev/null)
    _es_hrc=$?
    _watchdog_pet   # §5 per-op pet: bounded op completed (rc captured above); no-op outside the armed unit
    _es_hd=$(mono_now)   # [elapsed-gap] far end: the head read's op completed (its post-op pet included)
    _es_head=""; [[ $_es_hrc -eq 0 ]] && _es_head=$(printf '%s' "$_es_hb" | jq -r '.result // empty' 2>/dev/null)
    if ! _canon_uint "$_es_head"; then   # M4: the ONE validator — "0009999" / 2^64+N is no head, never a wrapped one
        _elapsed_answer="cannot"; _elapsed_reason="no usable independent head from this spare's own bank (LOCAL_RPC getSlot processed, curl rc=${_es_hrc}: '${_es_head}') — the payload's freshness cannot be checked"
        return 0
    fi
    # [elapsed-gap] (fix round 2, R3 — FX-2): the two reads are compared as if simultaneous, but the bank
    # moves while the gap between them runs — past ELAPSED_HEAD_GAP_MAX (op to op) the compare is not
    # meaningful: blind, never a mint (the region comment says what this bounds and what it cannot see)
    case "${ELAPSED_HEAD_GAP_MAX:-}" in ''|*[!0-9]*)
        _elapsed_answer="cannot"; _elapsed_reason="no usable derived ELAPSED_HEAD_GAP_MAX ('${ELAPSED_HEAD_GAP_MAX:-unset}')"
        return 0
    ;; esac
    if [[ $(( _es_hd - _es_pay )) -gt $ELAPSED_HEAD_GAP_MAX ]]; then
        _elapsed_answer="blind"; _elapsed_reason="HEAD GAP: the head read landed $(( _es_hd - _es_pay ))s after the payload read — too far apart to compare (the bank moves while the gap runs, shifting the two-sided compare by the slot rate x the gap); REQUIRED: <= ELAPSED_HEAD_GAP_MAX=${ELAPSED_HEAD_GAP_MAX}s — blind (wait), never a mint"
        return 0
    fi
    _es_lag=$(( _es_head - _es_ref ))
    if [[ $_es_lag -gt $N_HEAD ]]; then
        _elapsed_answer="blind"; _elapsed_reason="LAGGED VIEW: the liveness payload's cluster-max lastVote ${_es_ref} is ${_es_lag} slots behind this spare's own head ${_es_head}; REQUIRED: <= N_HEAD=${N_HEAD} — a lagged-but-answering fleet reads blind (wait), never frozen"
        return 0
    fi
    if [[ $(( 0 - _es_lag )) -gt $N_HEAD ]]; then
        _elapsed_answer="blind"; _elapsed_reason="STALE REFERENCE: this spare's own head ${_es_head} is $(( 0 - _es_lag )) slots behind the live payload's cluster-max ${_es_ref}; REQUIRED: <= N_HEAD=${N_HEAD} — a lagging or cut-off bank cannot certify a view's freshness (blind, wait)"
        return 0
    fi
    # [elapsed-rate] (6.3.1, D4 e) — the rate of ONE head at two TIMES: this spare's own confirmed head, from
    # the anchor sample (its PRE stamp at/after the silence start) to the newest sample (its POST stamp,
    # this cycle's), must PROVE >= the assumed 2.5 slots/s — the abstaining bound 2·Δslot >= 5·(Δt + 1)
    # (mono_now truncates: the true time between the two snapshots is < Δt + 1) over at least
    # ELAPSED_RATE_MIN_SPAN (derived at the ONE derivation site). N_HEAD is a count of SLOTS; below the
    # assumed rate those slots are more seconds than MARGIN_ELAPSED − 1 allows. Anything unprovable → BLIND.
    # What this bounds is the span AVERAGE of the own head, nothing more (6.3.1 fix round 1): a slowdown late
    # in the span, a shrinking own lag and a hold at the anchor sample all pass it — the slow-cluster residual,
    # named in the N_HEAD derivation and docs/SAFETY.md ('Slot time').
    _es_latest=""; for _es_e in ${_own_head_ring:-}; do _es_latest="$_es_e"; done
    if [[ -z "$_elapsed_rate_anchor" || "$_elapsed_rate_for" != "$_es_start" || -z "$_es_latest" ]]; then
        _elapsed_answer="blind"; _elapsed_reason="RATE UNPROVEN: no own-head sample of this spare's confirmed head at or after the silence start (mono ${_es_start}) to measure the rate from (anchor '${_elapsed_rate_anchor}', newest '${_es_latest}') — blind (wait), never a mint"
        return 0
    fi
    _es_lpost="${_es_latest#*:}"; _es_lpost="${_es_lpost%%:*}"
    if [[ $(( _es_now - _es_lpost )) -gt $OWN_HEAD_H ]]; then
        _elapsed_answer="blind"; _elapsed_reason="RATE UNPROVEN: the newest own-head sample is $(( _es_now - _es_lpost ))s old (> OWN_HEAD_H=${OWN_HEAD_H}) — the rate cannot be measured up to now"
        return 0
    fi
    case "${ELAPSED_RATE_MIN_SPAN:-}" in ''|*[!0-9]*)
        _elapsed_answer="cannot"; _elapsed_reason="no usable derived ELAPSED_RATE_MIN_SPAN ('${ELAPSED_RATE_MIN_SPAN:-unset}')"
        return 0
    ;; esac
    _es_rdt=$(( _es_lpost - ${_elapsed_rate_anchor%%:*} )); _es_rds=$(( ${_es_latest##*:} - ${_elapsed_rate_anchor##*:} ))
    if [[ $_es_rdt -lt $ELAPSED_RATE_MIN_SPAN ]]; then
        _elapsed_answer="blind"; _elapsed_reason="RATE SPAN SHORT: the own-head samples span ${_es_rdt}s (< ELAPSED_RATE_MIN_SPAN=${ELAPSED_RATE_MIN_SPAN}s) — too short to separate the rate from quantization and confirmation jitter; blind (wait)"
        return 0
    fi
    if [[ $(( 2 * _es_rds )) -lt $(( 5 * (_es_rdt + 1) )) ]]; then
        _elapsed_answer="blind"; _elapsed_reason="SLOW OWN HEAD: this spare's confirmed head advanced ${_es_rds} slots in ${_es_rdt}s — NOT provably >= 2.5 slots/s over the span (REQUIRED: 2·Δslot >= 5·(Δt+1), i.e. >= $(( (5 * (_es_rdt + 1) + 1) / 2 )) slots) — the span average is below the assumed rate; blind (wait), never a mint"
        return 0
    fi
    # ── the verdict-minting site (every layer passed) ──
    # COMPOSITION (the D4-arithmetic class, stated where the verdict is born): this read cannot see a
    # vote cast AFTER it — the mutation-edge recheck's staked-vote pin owns that direction (6.4), and
    # _proof_age_edge_check bounds this verdict's staleness there.
    # observed_at = _es_now, the EVALUATION START (6.3 fix round 2, R1 — REG-A): the verdict is never
    # claimed fresher than the evaluation that produced it, and its age at every serve and at 6.4's
    # edge check counts from there, as before fix round 1. Fix round 1 (M3) had stamped the answering
    # read's own pre-read stamp instead — up to one T2 timeout (curl -m 10) LATER on a T2 failure — and
    # that widened the acceptance window: a strict loosening (measured under the 6.4-placement
    # emulation: degraded tiers — T2 down, T3 answering 5 s late — took at t441 where the evaluation-start
    # stamp never takes). Reverted, with the sampler's per-tier stamp that fed it.
    # TAIL from observed_at to this mint = the whole minting evaluation, at the house bound-counting
    # (a pet = 7 s): the sampler (T2 curl -m 10 + pet 7, then — 6.3.1 fix round 2, S2 — the own-head sample
    # curl -m 2 + pet 7, then T3 curl -m 10 + pet 7 = 43 s) + the head read and its pet inside [elapsed-gap]'s
    # bound (<= ELAPSED_HEAD_GAP_MAX = 1 s measured) = 44 s (35 s before the split-read sample), MEASURED on
    # a file clock (test_elapsed_provider (12c-tail)); in the field add the sampler's parse (~0.11 s
    # measured per sample, mac test box, a 2,001-account payload) and string glue. The 55 s worst
    # evaluation (46 s before the sample; the census above; the head read at its full curl -m 5 + a 7 s
    # pet) no longer mints — a 12 s gap: HEAD GAP, BLIND (MEASURED, (12c-tail)). Healthy path ~1 s (one fast T2 answer,
    # a local head, pets are datagrams). PROOF_MAX_AGE (50 s, derived at 6.1 from verdict ACCEPTANCE to
    # set-identity: R_worst 36 + acceptance slack 3 + margin 11) does NOT cover this provider's worst
    # case for 6.4: at the edge the age is this tail + the verdict's age at acceptance (served dormant
    # for up to PROOF_MAX_AGE, and the same cycle's own-bank + take-path reads run between this step and
    # the gate) + 3 + R_worst 36 — MEASURED 83 s at the edge for the worst minting evaluation accepted
    # at its mint ((12c-tail): refused; 74 s before the split-read sample). THE ELAPSED PROVIDER'S WORST EVALUATION DOES NOT CONVERGE UNDER
    # PROOF_MAX_AGE; 6.4 decides (re-derive PROOF_MAX_AGE over this provider's worst evaluation, or
    # accept the non-convergence as availability — the edge refuses, never a take; the derivation site
    # at _proof_age_edge_check points here). Healthy path ≈ 1 + ~3 + 3 + ~1 ≈ 8 s ≪ 50. PROOF_MAX_AGE
    # is NOT changed here; the placement/re-derivation is 6.4's.
    # SHARED INPUT, stated here too (docs/SAFETY.md): this verdict's silence and the take path's vote-
    # FROZEN observation are the SAME TIER2/TIER3 stream on every config — one intermediary that
    # freezes the staked lastVote while proxying the tip supplies both; composing them adds nothing
    # against it. What does add an independent input is this spare's OWN bank — the own-view veto at the
    # take and the own-bank silence restart ([own-view], [elapsed-own]; docs/SAFETY.md) — not this provider.
    _elapsed_since=$_es_start; _elapsed_obs_ts=$_es_now; _elapsed_mint_silence=$(( _es_now - _es_start )); _elapsed_mint_key="$_elapsed_tok_key"
    _elapsed_triple="${_liveness_first_provider:-}/${_liveness_obs_since:-0}/${_last_blind_end:-0}"
    _elapsed_verdict="proven=yes|provider=watchdog-elapsed|observation_id=elapsed:gen=${_proof_token_gen}:since=${_es_start}:floor=${elapsed_floor}|vantage=${_liveness_first_provider:-}|obs_since=${_liveness_obs_since:-0}|blind_until=${_last_blind_end:-0}|observed_at=${_es_now}"
    _elapsed_answer="yes"; _elapsed_reason="proven: $(( _es_now - _es_start ))s of observed silence >= ${elapsed_floor}s; head within ±${N_HEAD} (view ${_es_lag} slots behind this spare's bank; head read $(( _es_hd - _es_pay ))s after the payload); own head ${_es_rds} slots in ${_es_rdt}s (span average >= 2.5 slots/s)"
    log_warn "[elapsed-provider] watchdog-elapsed PROVEN (token gen=${_proof_token_gen}): $(( _es_now - _es_start ))s of observed silence on vantage ${_liveness_first_provider:-} since ${_es_start} >= floor ${elapsed_floor}s (W+B+MARGIN_ELAPSED), the holder's staked lastVote still ${_es_cur} (episode baseline ${_liveness_first_vote}) at this read, the payload's cluster-max ${_es_lag} slots behind this spare's own head (|lag| <= N_HEAD=${N_HEAD}; the head read landed $(( _es_hd - _es_pay ))s after the payload, <= ELAPSED_HEAD_GAP_MAX=${ELAPSED_HEAD_GAP_MAX}s), this spare's own confirmed head ${_es_rds} slots in ${_es_rdt}s (its span AVERAGE provably >= 2.5 slots/s — not the rate at the span's end) — attested TIME, not an observation of the relinquish (observed_at=${_es_now}; the gate is not wired into any take path in this build)"
    return 0
}

# ── _elapsed_provider — the registered provider fn (consumed by require_relinquish_proof) ────────
# The gate runs providers in a $() SUBSHELL, so this is a pure STATE REPORTER: zero network, zero
# writes that outlive it, one structured verdict line. proven=yes is served ONLY from the minted
# record, and only while _elapsed_verdict_why says it still stands (token re-read included — M1);
# every other state answers its measured class and reason — never a boolean, never a default-yes.
_elapsed_provider() {
    _watchdog_active || return 0
    _proof_role_is_spare || return 0
    [[ "$_elapsed_registered" == "1" ]] || return 0
    local _ep_why
    if [[ -n "$_elapsed_verdict" ]]; then
        _ep_why=$(_elapsed_verdict_why "$(mono_now)")
        if [[ -z "$_ep_why" ]]; then
            printf '%s\n' "$_elapsed_verdict"
            return 0
        fi
        printf 'proven=no|provider=watchdog-elapsed|observation_id=|vantage=%s|obs_since=%s|blind_until=%s|observed_at=0|elapsed_reason=%s\n' "${_liveness_first_provider:-}" "${_liveness_obs_since:-0}" "${_last_blind_end:-0}" "withdrawn: ${_ep_why}"
        return 0
    fi
    printf 'proven=%s|provider=watchdog-elapsed|observation_id=|vantage=%s|obs_since=%s|blind_until=%s|observed_at=0|elapsed_reason=%s\n' "$_elapsed_answer" "${_liveness_first_provider:-}" "${_liveness_obs_since:-0}" "${_last_blind_end:-0}" "$_elapsed_reason"
    return 0
}
# ── [elapsed-provider] end shared block ──

# ── [fence-rot] holder-side fence re-verification + FENCE_ROT_GRACE escalation — BYTE-IDENTICAL in both daemons (test_fence_rot) ──
# v0.7 (Block 5.4, §2.1-rev2.1 №2): the pairing token attests the holder's fence AT PAIRING
# TIME only — the spare cannot see post-pairing rot (unit masked, a drop-in re-adding
# Restart=, disarm); there is no channel, by design (DESIGN-v0.7-ADDENDUM §2.1). The load is
# holder-side: while ARMED, this block re-verifies OUR OWN effective fence properties once per
# FENCE_ROT_CHECK_SECS and treats armed+staked+fence-broken as fence-worthy — behind an
# ESCALATION WINDOW, never an instant action: one systemd typo must not take down a healthy
# production validator faster than a human can read a page.
# STRUCTURALLY INERT outside the armed unit: every entrypoint no-ops unless _watchdog_active()
# — on today's hosts and in every harness that is zero systemctl calls, zero pages, zero state
# (asserted by event log in test_fence_rot (1)/(14), not by this prose).
# Every systemd fact used below is container-VERIFIED on systemd 249 (the fleet floor) AND 255
# — design record verify-rot-properties.md (private tree); rows cited inline. claim=check: a
# property read must SUCCEED and show a state whose fence-kill is verified before anything arms
# the demote clock — cannot-verify is NOT rot (the CLI is not the enforcement plane: PID 1
# enforces WatchdogSec/OnFailure regardless of whether systemctl answers us).
FENCE_ROT_CHECK_SECS="${FENCE_ROT_CHECK_SECS:-60}"   # armed sweep cadence (validated >= 10; raising it is drift-announced — rot is seen later)
FENCE_ROT_GRACE="${FENCE_ROT_GRACE:-1800}"           # verified-rot window before the graceful self-demote (validated >= max(600, ALERT_THROTTLE) — see validate_numeric_config)
ROT_MONITOR_UNIT="solana-failover-monitor.service"   # the armed monitor unit — MUST match failover-arm.sh MONITOR_UNIT_NAME (the ceremony's only monitor name); plain constant like FENCE_UNIT_REAL: no env channel, no drift vector

_rot_intent=""               # fence intent captured at startup under the armed unit ("" = never captured)
# PER-SIGNAL escalation anchors (panel fix round, ROT-DEMOTE-1 BLOCKER) — mono stamps,
# 0-sentinels: each is the FIRST verified detection of ITS OWN signal's current contiguous rot
# episode. WHY per-SIGNAL, not one shared anchor (the shipped v1 hole) and not per-read-GROUP:
# a shared anchor conflates "when THIS rot began" with "when ANY rot was last seen" — a fence
# that GENUINELY healed (LoadState read succeeded, answered loaded) under a blind sibling
# monitor read kept the ancient anchor alive, so a FRESH masked read 50 min later demoted with
# 0 s of the 1800 s grace (executed on both daemons: demotes=[3000] where [4800] is correct —
# the ratified "never an instant action" contract broken). Group-level anchors reopen the same
# hole one level down: file-GONE @t0 (S1), file restored @t0+60 (S1 positively clean) while the
# LoadState read is blind, fresh MASKED @t0+3000 (S2) — a shared F-group anchor would still be
# t0 → instant demote; S2's OWN anchor is fresh → full grace. Deliberately NOT persisted: a
# daemon restart re-opens FRESH windows, which can only DELAY the demote, never fabricate one
# (the H3 fresh-timer rule).
_rot_s1_since=0              # S1 file-classification (which fence unit files exist vs the captured intent)
_rot_s2_since=0              # S2 fence LoadState (masked / not-found / bad-setting)
_rot_s3_since=0              # S3 monitor Restart (≠ no)
_rot_s4_since=0              # S4 monitor OnFailure (no longer naming the armed fence)
_last_rot_page=0             # demote-class CRITICAL re-page throttle stamp (repeats only)
_last_rot_sweep=0            # sweep cadence stamp (repeats only — the first armed sweep is immediate)
_rot_pageclass_paged=0       # a page-class drift page went out this drift episode (drives the one resolution info)
_last_rot_pageclass_page=0   # page-class re-page throttle stamp
_rot_cv_streak=0             # consecutive sweeps with >= 1 failed/unparseable systemctl read
_last_rot_cv_page=0          # cannot-verify blind-page throttle stamp (the alpenglow blind-streak pattern)
_rot_unstaked_noted=0        # expiry-while-unstaked info sent once per episode
_last_rot_demote_try=0       # expiry demote-ATTEMPT throttle stamp (ROT-INT-2), 0-sentinel — see the expiry branch

# Startup anchor: WHICH fence the arm ceremony installed is this run's INTENT — captured once,
# from startup_checks, under the armed unit. Capturing lazily at the first sweep instead would
# bless a deletion that happened between startup and that sweep as "intent"; the lazy call in
# the sweep below is a fallback for partial harness drives only. real→none / real→page-only AT
# RUNTIME then classify as "the fence is GONE". Armed with intent `none` is rot-from-startup:
# the ceremony never installs the monitor unit without a fence, so an armed monitor with no
# fence unit means the fence was removed while this daemon was down (the missing-unit dispatch
# death is verify-onfailure-missing-unit.md — enqueue ignored, fence never runs).
_rot_capture_intent() {
    _watchdog_active || return 0
    _rot_intent=$(_fence_unit_state)
    log_info "[fence-rot] armed — fence intent at startup: ${_rot_intent} (sweep every ${FENCE_ROT_CHECK_SECS}s, escalation grace ${FENCE_ROT_GRACE}s)"
    return 0
}

# The ONE bounded systemctl read funnel — every sweep read goes through here, so every read is
# timeout-bounded AND petted structurally (a future read added through the funnel cannot forget
# its pet). Pet-gap worst case, derived (the A3 style): a full sweep is 3 reads × (5 s + 2 s
# kill-grace) = 21 s of BOUND plus the expiry identity read (8 s, its own timeout) ≈ 29 s of
# bound — but the pet fires after EACH op completes, so the largest unpetted span the sweep can
# add is ONE op's bound + glue ≈ 7–8 s, far under WatchdogSec 30 and under the daemon-wide
# ≈ 22 s A3 worst case (the single longest admin op), which therefore still governs. The pet
# runs inside the $()-capture subshell: WATCHDOG=1 datagrams are fire-and-forget and $$ still
# expands to the daemon's own PID there (the [watchdog] MAINPID note), so attribution holds.
_rot_sysread() {
    local _rs_out _rs_rc
    _rs_out=$(timeout -k 2 5 systemctl "$@" 2>/dev/null); _rs_rc=$?
    _watchdog_pet   # §5 per-op pet (Block 5.4): bounded systemctl read completed — a timeout return IS completion (`timeout` returned; the monitor is alive) — no-op outside the armed unit
    printf '%s' "$_rs_out"
    return $_rs_rc
}

# Oldest (smallest) NONZERO mono stamp among the args — 0 when none is set. Serves the rot
# page's "persisting Xs" (oldest anchor among currently-FIRING signals — exactly "≥ 1 firing
# signal whose OWN window is that old") and the resolution's "resolved after Xs" (oldest anchor
# open before the healing sweep). Plain positional args, no arrays (bash 3.2); pure — safe
# under $() capture.
_rot_oldest() {
    local _ro_min=0 _ro_v
    for _ro_v in "$@"; do
        [[ "${_ro_v:-0}" -gt 0 ]] || continue
        if [[ $_ro_min -eq 0 || "$_ro_v" -lt $_ro_min ]]; then _ro_min=$_ro_v; fi
    done
    printf '%s' "$_ro_min"
    return 0
}

# The sweep. Classification (claim=check — never demote on a guess):
#   demote-class = a read SUCCEEDED and shows a state whose fence-kill is container-VERIFIED
#                  (record rows: file gone / masked / bad-setting → OnFailure enqueue refused;
#                  Restart≠no → on systemd 249, the fleet floor, the fence NEVER dispatches —
#                  watchdog-kill cycling included; OnFailure not naming the fence → only listed
#                  units are ever enqueued) → opens/extends the escalation window.
#   page-class   = verified drift that does NOT kill the fence now (WatchdogSec config drift —
#                  the RUNNING watchdog is reload-immune, record §2; StartLimitIntervalUSec≠0
#                  with Restart=no — single failure still reaches terminal failed + dispatch;
#                  both-units XOR; monitor unit not loadable — its other keys are STUBS, record
#                  §1, and must never be classified) → CRITICAL page, NO demote clock.
#   cannot-verify = systemctl timed out/errored or a requested key was silently dropped (rc 0!
#                  — record §1): NOT rot; page only after a 4-sweep streak; reads that DID
#                  succeed in the same sweep still classify normally; a blind sweep neither
#                  heals nor extends an open window (blindness must not close what it cannot see).
# Every demote-class signal is tracked per-sweep as one of THREE states feeding its own anchor
# (the uniform rule at the anchor-update section below): FIRING (verified rot), POSITIVELY
# CLEAN (a read SUCCEEDED and showed the healthy value), or BLIND (failed/absent/stub read —
# neither of the others). Signals: S1 = the file classification vs intent; S2 = fence
# LoadState; S3/S4 = monitor Restart / OnFailure (both from the one monitor-show read, but
# anchored separately — see the per-SIGNAL rationale at the anchor declarations).
_fence_rot_check() {
    _watchdog_active || return 0
    local _rot_now _fus_now _rot_read_unit _rot_expect_unit _rot_ls _rot_rc _rot_out _rot_line
    local _rot_found="" _rot_drift="" _rot_cv=0 _rot_lethal=0
    local _rot_s1_rot=0 _rot_s1_clean=0 _rot_s2_rot=0 _rot_s2_clean=0
    local _rot_s3_rot=0 _rot_s3_clean=0 _rot_s4_rot=0 _rot_s4_clean=0
    local _rot_prev_open=0 _rot_prev_oldest=0 _rot_open_since _rot_a1 _rot_a2 _rot_a3 _rot_a4
    local _rot_mon_ls="" _rot_mon_restart="" _rot_mon_onfail="" _rot_mon_sli="" _rot_seen_onfail=0
    local _rot_wd_cfg _rot_wd_env _rot_val _rot_id _rot_page_due _rot_remaining
    _rot_now=$(mono_now)   # mono clock only — the daemons are the monotonic-clock domain (CI pins the wall-clock site count)
    if [[ ${_last_rot_sweep:-0} -gt 0 ]]; then
        [[ $(( _rot_now - _last_rot_sweep )) -lt ${FENCE_ROT_CHECK_SECS:-60} ]] && return 0
    fi
    _last_rot_sweep=$_rot_now
    [[ -z "$_rot_intent" ]] && _rot_capture_intent
    [[ "$_rot_intent" == "real" || "$_rot_intent" == "none" ]] && _rot_lethal=1   # page-only intent has no REAL fence to lose — its drifts are page-class
    case "$_rot_intent" in
        real)      _rot_expect_unit="${FENCE_UNIT_REAL##*/}" ;;
        page-only) _rot_expect_unit="${FENCE_UNIT_PAGE_ONLY##*/}" ;;
        *)         _rot_expect_unit="" ;;
    esac
    # pre-sweep episode snapshot: drives the ONE-resolution-per-episode rule and the resolved-
    # after text (the anchors themselves may be reset by this sweep's positive cleans below)
    _rot_prev_oldest=$(_rot_oldest "${_rot_s1_since:-0}" "${_rot_s2_since:-0}" "${_rot_s3_since:-0}" "${_rot_s4_since:-0}")
    [[ ${_rot_prev_oldest:-0} -gt 0 ]] && _rot_prev_open=1

    # (1) which fence unit files exist NOW — the pure-file classifier re-run (always
    # verifiable, so S1 is never blind under a lethal intent: it FIRES on the demote-class
    # mismatches below and is POSITIVELY CLEAN when the classification matches the intent).
    _fus_now=$(_fence_unit_state)
    case "$_rot_intent" in
        real)
            if [[ "$_fus_now" == "none" ]]; then
                _rot_s1_rot=1
                _rot_found="${_rot_found}; REAL fence unit file GONE (${FENCE_UNIT_REAL}) — fix: re-run 'failover arm'"
            elif [[ "$_fus_now" == "page-only" ]]; then
                _rot_s1_rot=1
                _rot_found="${_rot_found}; REAL fence unit replaced by page-only at runtime (the mutating fence is gone) — fix: re-run 'failover arm'"
            else
                _rot_s1_clean=1   # classification real matches intent real — the stale XOR sibling below is page-class drift, not an S1 demote signal
                if [[ -e "$FENCE_UNIT_PAGE_ONLY" ]]; then
                    _rot_drift="${_rot_drift}; BOTH fence unit files present (XOR violation — an arm-ceremony bug state; real dominates dispatch) — fix: re-run 'failover arm' to remove the stale sibling"
                fi
            fi
            ;;
        none)
            # rot-from-startup: NO positive clean exists by construction — a fence unit file
            # re-created at runtime does not re-decide the startup intent, so S1's anchor
            # persists and the demote lands at t(armed-start)+grace (lens-B-verified; the page
            # says so explicitly below).
            _rot_s1_rot=1
            _rot_found="${_rot_found}; armed monitor with NO fence unit installed (intent at startup: none — the fence was removed while the daemon was down) — fix: re-run 'failover arm', then restart the monitor unit (a fence unit file re-created WITHOUT re-running 'failover arm' + restarting the monitor will NOT clear this escalation — intent was captured none at startup)"
            ;;
        *)
            if [[ "$_fus_now" == "none" ]]; then
                _rot_drift="${_rot_drift}; page-only fence unit file GONE (${FENCE_UNIT_PAGE_ONLY}) — fix: re-run 'failover arm'"
            elif [[ "$_fus_now" == "real" ]]; then
                _rot_drift="${_rot_drift}; REAL fence unit appeared under a run armed page-only (the №1 deadly combination arising at RUNTIME — the startup check saw page-only) — fix: re-run 'failover arm', or restart this daemon so the №1 startup refusal re-decides"
            else
                _rot_s1_clean=1   # page-only present under page-only intent (no lethal fence to lose — S1 cannot fire here; the clean keeps the uniform rule total)
            fi
            ;;
    esac

    # (2) the installed fence unit's LoadState — the read that sees what the file test cannot:
    # the real mask shape is the /etc unit file REPLACED by a /dev/null symlink (plain
    # `systemctl mask` refuses on /etc-resident units and mask --runtime is precedence-shadowed
    # — record §4), and `test -e` on that symlink is TRUE. Detection is by VALUE, not rc
    # (missing unit: LoadState=not-found with rc 0 — record §1).
    # S2 is BLIND when there is no file to read (_fus_now=none — S1 carries that state) and
    # when the read fails/answers empty; ONLY a succeeded read answering `loaded` is the
    # positive clean that closes S2's window (a verified error/merged state is page-class
    # drift, not clean: it did not show the healthy value).
    if [[ "$_fus_now" != "none" ]]; then
        if [[ "$_fus_now" == "real" ]]; then _rot_read_unit="${FENCE_UNIT_REAL##*/}"; else _rot_read_unit="${FENCE_UNIT_PAGE_ONLY##*/}"; fi
        _rot_ls=$(_rot_sysread show "$_rot_read_unit" -p LoadState --value); _rot_rc=$?
        if [[ $_rot_rc -ne 0 || -z "$_rot_ls" ]]; then
            _rot_cv=1
        else
            case "$_rot_ls" in
                loaded) _rot_s2_clean=1 ;;
                masked)
                    if [[ $_rot_lethal -eq 1 ]]; then
                        _rot_s2_rot=1
                        _rot_found="${_rot_found}; fence unit ${_rot_read_unit} LoadState=masked (the unit file is a /dev/null mask; OnFailure enqueue is refused — dispatch dead) — fix: systemctl unmask ${_rot_read_unit} && re-run 'failover arm'"
                    else
                        _rot_drift="${_rot_drift}; page-only fence unit LoadState=masked — fix: systemctl unmask ${_rot_read_unit} && re-run 'failover arm'"
                    fi
                    ;;
                not-found|bad-setting)
                    if [[ $_rot_lethal -eq 1 ]]; then
                        _rot_s2_rot=1
                        _rot_found="${_rot_found}; fence unit ${_rot_read_unit} LoadState=${_rot_ls} (unloadable — OnFailure enqueue is refused, dispatch dead) — fix: repair the unit file and systemctl daemon-reload, or re-run 'failover arm'"
                    else
                        _rot_drift="${_rot_drift}; page-only fence unit LoadState=${_rot_ls} — fix: repair the unit file and systemctl daemon-reload, or re-run 'failover arm'"
                    fi
                    ;;
                *)
                    # error/merged/stub: verified drift, kill-NOW unproven in the container —
                    # the claim=check split says page, never demote (record §3, last row)
                    _rot_drift="${_rot_drift}; fence unit ${_rot_read_unit} LoadState=${_rot_ls} (non-loaded state whose dispatch-kill is UNVERIFIED) — fix: systemctl daemon-reload + inspect, or re-run 'failover arm'"
                    ;;
            esac
        fi
    fi

    # (3) the monitor unit's dispatch contract: Restart must be `no`, OnFailure must name the
    # armed fence, the R8 pair's StartLimitIntervalUSec must be 0. Parsed k=v and
    # order-independent — property order AND the OnFailure list order are UNSTABLE across
    # identical reads (record §1), so the fence check is word-CONTAINMENT, never equality.
    _rot_out=$(_rot_sysread show "$ROT_MONITOR_UNIT" -p LoadState,Restart,OnFailure,StartLimitIntervalUSec); _rot_rc=$?
    if [[ $_rot_rc -ne 0 || -z "$_rot_out" ]]; then
        _rot_cv=1   # whole-read failure: S3 and S4 both BLIND — their anchors are left untouched
    else
        while IFS= read -r _rot_line; do
            case "$_rot_line" in
                (LoadState=*) _rot_mon_ls="${_rot_line#LoadState=}" ;;
                (Restart=*) _rot_mon_restart="${_rot_line#Restart=}" ;;
                (OnFailure=*) _rot_mon_onfail="${_rot_line#OnFailure=}"; _rot_seen_onfail=1 ;;
                (StartLimitIntervalUSec=*) _rot_mon_sli="${_rot_line#StartLimitIntervalUSec=}" ;;
            esac
        done <<< "$_rot_out"
        if [[ -z "$_rot_mon_ls" || -z "$_rot_mon_restart" || $_rot_seen_onfail -eq 0 || -z "$_rot_mon_sli" ]]; then
            # a requested key ABSENT from the output: systemctl silently drops unknown/renamed
            # property names with rc 0 (record §1) — that is cannot-verify, never "OK": S3/S4
            # BLIND (this exact shape once blocked every heal forever — the ROT-DEMOTE-1 red)
            _rot_cv=1
        elif [[ "$_rot_mon_ls" != "loaded" ]]; then
            # THE STUB TRAP (record §1): a not-loaded unit answers Restart=no + OnFailure= —
            # healthy-looking AND rot-looking stubs at once; classifying them would be acting
            # on fabricated values. Verified drift (the monitor unit itself is not loadable —
            # next start impossible/altered), kill-NOW unverified → page-class, and the
            # sibling keys are dropped unclassified: S3/S4 go BLIND here, not clean, not rot —
            # a stub Restart=no must never close S3's open window.
            _rot_drift="${_rot_drift}; monitor unit ${ROT_MONITOR_UNIT} LoadState=${_rot_mon_ls} (unit not loadable — its other properties are stubs; next start impossible from this state; current-run dispatch unverified) — fix: re-run 'failover arm'"
        else
            if [[ "$_rot_mon_restart" != "no" ]]; then
                if [[ $_rot_lethal -eq 1 ]]; then
                    _rot_s3_rot=1
                    _rot_found="${_rot_found}; monitor Restart=${_rot_mon_restart} (must be no: with our StartLimitIntervalSec=0 the unit NEVER reaches terminal failed on systemd 249 — watchdog kills included — so the fence NEVER dispatches; on 255 it re-dispatches per restart iteration, outside the verified one-hop contract) — fix: remove the drop-in re-adding Restart= (systemctl cat ${ROT_MONITOR_UNIT} shows its path) and systemctl daemon-reload, or re-run 'failover arm'"
                else
                    _rot_drift="${_rot_drift}; monitor Restart=${_rot_mon_restart} (must be no — the R8 pair) — fix: remove the drop-in and systemctl daemon-reload"
                fi
            else
                _rot_s3_clean=1   # read succeeded, monitor loaded (stubs excluded above), Restart=no — the positive clean
            fi
            if [[ -n "$_rot_expect_unit" ]]; then
                case " $_rot_mon_onfail " in
                    (*" $_rot_expect_unit "*) _rot_s4_clean=1 ;;   # containment on a loaded monitor's real value — the positive clean
                    (*)
                        if [[ $_rot_lethal -eq 1 ]]; then
                            _rot_s4_rot=1
                            _rot_found="${_rot_found}; monitor OnFailure no longer names ${_rot_expect_unit} (now: '${_rot_mon_onfail}') — only listed units are ever enqueued, so the fence NEVER dispatches — fix: re-run 'failover arm'"
                        else
                            _rot_drift="${_rot_drift}; monitor OnFailure no longer names ${_rot_expect_unit} (now: '${_rot_mon_onfail}') — fix: re-run 'failover arm'"
                        fi
                        ;;
                esac
            fi
            if [[ "$_rot_mon_sli" != "0" ]]; then
                _rot_drift="${_rot_drift}; monitor StartLimitIntervalUSec=${_rot_mon_sli} (the R8 pair wants 0; with Restart=no a single failure still reaches terminal failed + dispatch — record §3 — but repeated fence-driven restarts can now hit the start limit) — fix: remove the drop-in and systemctl daemon-reload, or re-run 'failover arm'"
            fi
            # (4) WatchdogSec CONFIG for the NEXT start vs what THIS run was armed with. The
            # show-side WatchdogUSec property is RUNTIME-ONLY (infinity while stopped, frozen
            # at the started value while running — record §2), so comparing it to our env would
            # be vacuous; the config truth is `systemctl cat` (unit file + drop-ins, file-fresh
            # even before daemon-reload), last WatchdogSec= line governing. The arm renders
            # integer seconds — any other spelling is itself post-arm editing. The RUNNING
            # watchdog is reload-immune (record §2), so this drift is next-start attestation
            # rot: page-class, never a demote clock.
            _rot_out=$(_rot_sysread cat "$ROT_MONITOR_UNIT"); _rot_rc=$?
            if [[ $_rot_rc -ne 0 ]]; then
                _rot_cv=1
            else
                _rot_wd_cfg=$(printf '%s\n' "$_rot_out" | grep '^WatchdogSec=' | tail -1 | cut -d= -f2)
                case "${WATCHDOG_USEC:-}" in
                    (''|*[!0-9]*) _rot_drift="${_rot_drift}; WATCHDOG_USEC env is non-numeric ('${WATCHDOG_USEC:-}') — cannot attest the armed watchdog value" ;;
                    (*)
                        _rot_wd_env=$(( WATCHDOG_USEC / 1000000 ))
                        _rot_val="${_rot_wd_cfg%s}"
                        if [[ -z "$_rot_wd_cfg" ]]; then
                            _rot_drift="${_rot_drift}; WatchdogSec absent from the monitor unit config (the NEXT start would run UNWATCHDOGGED — the fence would never fire on that tenure) — fix: re-run 'failover arm'"
                        elif [[ "$_rot_val" =~ ^[0-9]+$ ]] && [[ $(( WATCHDOG_USEC % 1000000 )) -eq 0 && $((10#$_rot_val)) -eq $_rot_wd_env ]]; then
                            :
                        else
                            _rot_drift="${_rot_drift}; monitor WatchdogSec config is now '${_rot_wd_cfg}' but this run was armed with ${_rot_wd_env}s (WATCHDOG_USEC=${WATCHDOG_USEC}) — next-start attestation drift; the pairing token attested the armed value — fix: re-run 'failover arm' (re-render + re-pair)"
                        fi
                        ;;
                esac
            fi
        fi
    fi

    # cannot-verify streak — the alpenglow blind-streak pattern: WARN every blind sweep, page
    # only once the streak says it is not a blip (4 sweeps), throttled, first page immediate at
    # the threshold; NEVER a demote clock.
    if [[ $_rot_cv -eq 1 ]]; then
        _rot_cv_streak=$(( ${_rot_cv_streak:-0} + 1 ))
        log_warn "[fence-rot] systemctl read failed/unparseable this sweep (streak ${_rot_cv_streak}) — cannot-verify is NOT rot; reads that succeeded still classified"
        if [[ ${_rot_cv_streak} -ge 4 ]]; then
            if [[ ${_last_rot_cv_page:-0} -eq 0 || $(( _rot_now - _last_rot_cv_page )) -ge ${ALERT_THROTTLE:-600} ]]; then
                _last_rot_cv_page=$_rot_now
                alert_warn "⚠️ FENCE-ROT SWEEP BLIND: ${_rot_cv_streak} consecutive sweeps could not verify the fence properties (systemctl failing/timing out). NOT rot — no demote clock (PID 1 enforces the fence regardless of the CLI) — but the armed holder is flying without its rot re-verification. Check systemd/D-Bus health."
            fi
        fi
    else
        _rot_cv_streak=0
    fi

    # ── per-signal anchor update — the UNIFORM rule (ROT-DEMOTE-1): a signal FIRING this sweep
    # sets its OWN anchor iff 0; a signal POSITIVELY CLEAN this sweep resets its anchor to 0; a
    # BLIND signal leaves its anchor untouched (blindness must not close what it cannot see).
    # The preserved 9d semantics falls out: a continuously-rotted signal across blind sweeps
    # still demotes at the FIRST verified rot past grace, because no positive clean ever
    # intervened — while a signal that WAS positively seen healthy gets a fresh window for any
    # later re-rot, regardless of what its siblings' reads were doing (the panel's executed
    # instant-demote hole). Four plain variables, no arrays — bash 3.2.
    if [[ $_rot_s1_rot -eq 1 ]]; then
        [[ ${_rot_s1_since:-0} -eq 0 ]] && _rot_s1_since=$_rot_now
    elif [[ $_rot_s1_clean -eq 1 ]]; then
        _rot_s1_since=0   # S1 positive-clean reset: the file classification matches the intent again
    fi
    if [[ $_rot_s2_rot -eq 1 ]]; then
        [[ ${_rot_s2_since:-0} -eq 0 ]] && _rot_s2_since=$_rot_now
    elif [[ $_rot_s2_clean -eq 1 ]]; then
        _rot_s2_since=0   # S2 positive-clean reset: the LoadState read SUCCEEDED and answered loaded — this line closing S2's window on POSITIVE evidence (never on blindness) is what test_fence_rot (6)/(17) measure; neutering it is the stale-anchor control
    fi
    if [[ $_rot_s3_rot -eq 1 ]]; then
        [[ ${_rot_s3_since:-0} -eq 0 ]] && _rot_s3_since=$_rot_now
    elif [[ $_rot_s3_clean -eq 1 ]]; then
        _rot_s3_since=0   # S3 positive-clean reset: loaded monitor answered Restart=no
    fi
    if [[ $_rot_s4_rot -eq 1 ]]; then
        [[ ${_rot_s4_since:-0} -eq 0 ]] && _rot_s4_since=$_rot_now
    elif [[ $_rot_s4_clean -eq 1 ]]; then
        _rot_s4_since=0   # S4 positive-clean reset: loaded monitor's OnFailure names the armed fence
    fi

    if [[ -n "$_rot_found" ]]; then
        _rot_found="${_rot_found#; }"
        if [[ $_rot_prev_open -eq 0 ]]; then
            log_warn "[fence-rot] VERIFIED fence-kill drift — escalation window OPENED (grace ${FENCE_ROT_GRACE}s): ${_rot_found}"
        fi
        # the page's "persisting Xs / demote in Ys" and the expiry test key on the OLDEST
        # anchor among signals FIRING THIS SWEEP — i.e. "≥ 1 currently-verified rot whose OWN
        # window is ≥ grace old"; a signal merely blind right now contributes nothing.
        _rot_a1=0; [[ $_rot_s1_rot -eq 1 ]] && _rot_a1=${_rot_s1_since:-0}
        _rot_a2=0; [[ $_rot_s2_rot -eq 1 ]] && _rot_a2=${_rot_s2_since:-0}
        _rot_a3=0; [[ $_rot_s3_rot -eq 1 ]] && _rot_a3=${_rot_s3_since:-0}
        _rot_a4=0; [[ $_rot_s4_rot -eq 1 ]] && _rot_a4=${_rot_s4_since:-0}
        _rot_open_since=$(_rot_oldest "$_rot_a1" "$_rot_a2" "$_rot_a3" "$_rot_a4")
        [[ ${_rot_open_since:-0} -eq 0 ]] && _rot_open_since=$_rot_now   # unreachable (a firing signal always has its anchor set above) — belt: an empty read here must fail toward a FULL fresh window, never toward instant
        _rot_remaining=$(( FENCE_ROT_GRACE - (_rot_now - _rot_open_since) ))
        [[ $_rot_remaining -lt 0 ]] && _rot_remaining=0
        _rot_page_due=1
        [[ ${_last_rot_page:-0} -gt 0 && $(( _rot_now - _last_rot_page )) -lt ${ALERT_THROTTLE:-600} ]] && _rot_page_due=0   # rot re-page throttle (repeats only — the 0-sentinel first page is IMMEDIATE: on a young-uptime host an unguarded now-minus-0 gate would silently delay it)
        if [[ $_rot_page_due -eq 1 ]]; then
            _last_rot_page=$_rot_now
            alert "FENCE ROT (verified): ${_rot_found}. Persisting $(( _rot_now - _rot_open_since ))s; graceful self-demote in ${_rot_remaining}s unless fixed (escalation window — never instant)." "${STAKED_PUBKEY:-unknown}" "FENCE ROT — ARMED HOLDER 🚨"
        fi
        # §2.1-rev2.1 №2 / D3 — WHY THIS WINDOW DOES NOT REOPEN DOUBLE-SIGN (the reasoning lives
        # AT the check, not in docs only): during the grace the holder is VOTING and PAGING —
        # the spare's silence-based path cannot fire against a voting holder (watchdog-elapsed,
        # a take's condition once 6.4 wires the gate; in this release the spare's vote-liveness
        # check sees the holder voting), so the window adds no double-sign exposure; if the grace
        # expires, the demote below is the GRACEFUL path the spare consumes (via verified-demote
        # proof, once the gate is wired) — an automatic failover to the healthy side.
        if [[ $(( _rot_now - _rot_open_since )) -ge $FENCE_ROT_GRACE ]]; then
            # ROT-INT-2 demote-attempt throttle, AT the rot call site (the adapters are not
            # reworked): the FIRST attempt at expiry is immediate; while an attempt leaves this
            # node staked (adapter blocked/DRY_RUN/wedged), re-attempts fire once per
            # ALERT_THROTTLE — the adapters page internally per attempt, and per-sweep retries
            # were 60 CRITICALs/hour during an incident already ≥ 30 min old and continuously
            # paged (the throttle doctrine). The verified-STAKED identity gate below runs per
            # ATTEMPT, unchanged — a throttled sweep attempts nothing, so it reads nothing.
            if [[ ${_last_rot_demote_try:-0} -gt 0 && $(( _rot_now - _last_rot_demote_try )) -lt ${ALERT_THROTTLE:-600} ]]; then
                log_warn "[fence-rot] demote retry throttled — last attempt $(( _rot_now - _last_rot_demote_try ))s ago, next at ${ALERT_THROTTLE:-600}s (rot pages continue; the identity re-verify runs per attempt)"
            else
                _rot_id=$(get_local_identity 2>/dev/null) || true
                _watchdog_pet   # §5 per-op pet (Block 5.4): bounded identity read completed (8 s own timeout) — no-op outside the armed unit
                if [[ -n "$STAKED_PUBKEY" && "$_rot_id" == "$STAKED_PUBKEY" ]]; then
                    # act-then-alert: the demote path performs the safety action FIRST and carries
                    # its own alerting; the reason below IS the demote page's text.
                    _last_rot_demote_try=$_rot_now
                    _rot_graceful_demote "Fence rot persisted ${FENCE_ROT_GRACE}s while ARMED+STAKED: ${_rot_found}. Graceful demote — this node no longer holds the staked identity; in Alpenglow mode no spare takes it by itself unless it is armed (AG_ARMED_TAKE=true), otherwise an operator moves it (warm swap, docs/SAFETY.md)."
                elif [[ -n "$UNSTAKED_PUBKEY" && "$_rot_id" == "$UNSTAKED_PUBKEY" ]]; then
                    if [[ ${_rot_unstaked_noted:-0} -eq 0 ]]; then
                        _rot_unstaked_noted=1
                        alert_info "ℹ️ fence-rot grace expired but this node is already unstaked — nothing to protect, NO demote; fix the fence (pages continue per throttle)"
                    fi
                else
                    # unreadable/unclassifiable identity: demoting on that would be a GUESS — keep
                    # paging, re-check next sweep (the demote needs a VERIFIED staked read; a
                    # no-attempt sweep does not arm the retry throttle — the demote lands on the
                    # next READABLE staked sweep, not one throttle later)
                    log_warn "[fence-rot] grace expired but the local identity is unreadable/unclassifiable ('${_rot_id:-}') — NOT demoting on a guess; paging continues, re-checking next sweep"
                fi
            fi
        fi
    elif [[ ${_rot_s1_since:-0} -eq 0 && ${_rot_s2_since:-0} -eq 0 && ${_rot_s3_since:-0} -eq 0 && ${_rot_s4_since:-0} -eq 0 ]]; then
        # nothing firing AND no window still open: every previously-open window was closed by
        # a POSITIVE clean read on its own signal (an anchor a blind signal holds keeps this
        # arm unreached — no resolution during blindness, exactly the 9d contract)
        if [[ $_rot_prev_open -eq 1 ]]; then
            alert_info "✅ fence rot resolved after $(( _rot_now - _rot_prev_oldest ))s — every open demote-class window closed by a positive clean read on its own signal; escalation window closed"
            _last_rot_page=0; _rot_unstaked_noted=0; _last_rot_demote_try=0   # rot heal: the episode ENDS here — EPISODIC (the anchor-trap class): stale state would let a later re-rot demote at grace-minus-history or swallow its first page; test_fence_rot (6) measures the fresh window, its control the stale-anchor early fire
        fi
    fi

    if [[ -n "$_rot_drift" ]]; then
        _rot_drift="${_rot_drift#; }"
        _rot_page_due=1
        [[ ${_last_rot_pageclass_page:-0} -gt 0 && $(( _rot_now - _last_rot_pageclass_page )) -lt ${ALERT_THROTTLE:-600} ]] && _rot_page_due=0   # page-class re-page throttle (repeats only)
        if [[ $_rot_page_due -eq 1 ]]; then
            _last_rot_pageclass_page=$_rot_now
            _rot_pageclass_paged=1
            alert "FENCE CONFIG DRIFT (verified; does NOT kill the fence now — no demote clock): ${_rot_drift}" "${STAKED_PUBKEY:-unknown}" "FENCE CONFIG DRIFT (armed) 🚨"
        fi
    elif [[ $_rot_cv -eq 0 && ${_rot_pageclass_paged:-0} -eq 1 ]]; then
        _rot_pageclass_paged=0; _last_rot_pageclass_page=0
        alert_info "✅ fence config drift cleared — page-class properties back at the armed baseline"
    fi
    return 0
}
# ── [fence-rot] end shared block ──

# v0.7 (Block 5.4): the [fence-rot] escalation's demote — deliberately OUTSIDE the
# byte-identical block: each daemon reuses its OWN existing set-identity-to-unstaked path (no
# new mutation site — the spare consumes the resulting flip/proof exactly as it consumes any
# graceful demote). The reused function carries the standard DRY_RUN mutation guard, the
# keypair check and the wedge/hard-stop escalation — the rot path adds NO second mutation
# surface (defense in depth: armed-real + DRY_RUN=true is already refused at startup by
# _enforce_one_arm_state; test_fence_rot (10) baits both layers).
_rot_graceful_demote() { give_back_identity "$1"; }

# v0.6.9 (H1, B1+S4 port incl. the H2 re-verify; v0.7 rc1 F18 dropped the H2 mask): the give-back admin-socket call wedged and
# the identity did not flip — the self-fence's contract is that the staked identity STOPS voting even
# when set-identity cannot run, so escalate to a HARD STOP of the validator (the safe direction: a
# dead validator cannot double-sign). Gated by SELF_FENCE_HARD_STOP. Never reached in DRY_RUN
# (give_back_identity returns before the real path). Returns 0 ONLY when the validator is confirmed
# DOWN (immediate verify + H2 delayed re-verify); 1 otherwise (caller keeps retrying/paging).
_selffence_hard_stop() {
    local why="$1"
    if [[ "${SELF_FENCE_HARD_STOP:-true}" != "true" ]]; then
        log_error "[self-fence] demote wedged ($why); SELF_FENCE_HARD_STOP!=true — NOT stopping the validator; the STAKED identity may STILL BE VOTING"
        alert "Give-back wedged ($why); hard-stop disabled — the staked identity may still be voting. INTERVENE NOW (stop the validator)." "$STAKED_PUBKEY" "STANDBY SELF-FENCE WEDGED — NO HARD STOP 🚨"
        return 1
    fi
    log_error "[self-fence] demote wedged ($why) — HARD-STOPPING the validator so the staked identity stops voting"
    local sc_out sc_rc pid_found="" pid _hs_kp _hs_w _hs_i
    sc_out=$(timeout -k 5 15 systemctl stop "${VALIDATOR_SERVICE:-solana}" 2>&1); sc_rc=$?
    [[ -n "$sc_out" ]] && log_info "systemctl stop: $sc_out"
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    # v0.6.9 (H2) masked the unit here when the stop had failed; v0.7 (rc1 F18) does not: a runtime mask is shadowed by a unit file under
    # /etc/systemd/system and protected nothing. The blocking stop above is the REQUESTED STOP Restart= respects (its timeout leaves the stop job
    # queued); the re-verify below is the catch.
    # Fallback (non-systemd / stuck unit): SIGTERM the validator PID, then SIGKILL if it ignores it.
    pid=$(_validator_pid)
    if [[ -n "$pid" ]]; then
        pid_found=1; kill "$pid" 2>/dev/null || true; log_warn "[self-fence] sent SIGTERM to validator pid $pid"
        sleep 2; pid=$(_validator_pid)
    fi
    if [[ -n "$pid" ]]; then
        kill -9 "$pid" 2>/dev/null || true; log_warn "[self-fence] SIGTERM ignored — sent SIGKILL to validator pid $pid"
        # v0.7 (rc1 F19): wait for the process to be GONE - poll once per second, up to HARD_STOP_EXIT_WAIT_SECS (floor 1); FAILED below only if it is still there at the bound.
        # _watchdog_sleep: one plain `sleep 1` outside the armed unit, a pet per completed second inside it.
        _hs_kp=$pid; _hs_w="${HARD_STOP_EXIT_WAIT_SECS:-15}"; case "$_hs_w" in ''|*[!0-9]*) _hs_w=15 ;; *) _hs_w=$((10#$_hs_w)) ;; esac
        _hs_i=0
        while :; do
            _watchdog_sleep 1; _hs_i=$((_hs_i + 1)); pid=$(_validator_pid)
            [[ -z "$pid" || $_hs_i -ge $_hs_w ]] && break
        done
        [[ -z "$pid" ]] && log_info "[self-fence] validator pid $_hs_kp gone ${_hs_i}s after SIGKILL"
    fi
    # VERIFY (S4 port): only report success if the validator is provably down.
    if [[ -n "$pid" ]]; then
        log_error "[self-fence] HARD STOP FAILED — validator pid $pid still running ${_hs_i:-0}s after SIGKILL (systemctl stop + SIGKILL); keeping the fence armed to retry"
        alert "Hard-stop FAILED ($why) — validator still running (pid $pid) ${_hs_i:-0}s after SIGKILL (systemctl stop + SIGKILL); the staked identity may still vote. INTERVENE NOW." "$STAKED_PUBKEY" "STANDBY SELF-FENCE — HARD STOP FAILED 🚨"
        return 1
    fi
    if [[ $sc_rc -ne 0 && -z "$pid_found" ]]; then
        log_error "[self-fence] HARD STOP UNCONFIRMED — systemctl stop failed (rc $sc_rc) and no known validator process found; cannot confirm voting stopped"
        alert "Hard-stop UNCONFIRMED ($why) — systemctl stop failed and no agave-validator/fdctl/solana-validator process found; cannot confirm the staked identity stopped voting. INTERVENE NOW." "$STAKED_PUBKEY" "STANDBY SELF-FENCE — HARD STOP UNCONFIRMED 🚨"
        return 1
    fi
    # v0.6.9 (H2): RE-verify after a Restart=always-scale delay — a directly-killed process can pass
    # the immediate check and resurrect VOTING STAKED after RestartSec. FAILURE DIRECTION: toward
    # reporting failure / paging; the wait only delays the success page, never the stop.
    _watchdog_sleep "${HARD_STOP_REVERIFY_SECS:-15}"   # v0.7 (Block 5.2): chunked under the armed unit — an env-raised re-verify window must not starve WatchdogSec (plain sleep otherwise)
    pid=$(_validator_pid)
    if [[ -n "$pid" ]]; then
        log_error "[self-fence] HARD STOP FAILED — validator RESURRECTED (pid $pid) within ${HARD_STOP_REVERIFY_SECS:-15}s (Restart=always); keeping the fence armed to retry"
        alert "Hard-stop FAILED ($why) — the validator was stopped but RESURRECTED (pid $pid, Restart=always) within ${HARD_STOP_REVERIFY_SECS:-15}s; it may be voting staked again. INTERVENE NOW (systemctl stop ${VALIDATOR_SERVICE:-solana})." "$STAKED_PUBKEY" "STANDBY SELF-FENCE — HARD STOP FAILED 🚨"
        return 1
    fi
    # v0.7 (rc1 F18): one ✅ page. The unit was stopped by a requested stop, so Restart= does not apply; the recovery is a start (on the unstaked identity).
    alert "Give-back wedged ($why); HARD-STOPPED the validator — confirmed DOWN (re-verified after ${HARD_STOP_REVERIFY_SECS:-15}s). The unit is stopped by a requested stop (Restart= does not apply): recover with 'systemctl start ${VALIDATOR_SERVICE:-solana}' on the UNSTAKED identity (confirm a remaining spare took over)." "$STAKED_PUBKEY" "STANDBY SELF-FENCE — HARD STOP ✅"
    return 0
}

# Re-arm the self-fence tracker (after any demote / identity change / startup). Same fields as the
# primary, incl. the v0.6.9 (H3) pending-restore flags (a post-demote tenure must not inherit
# pre-restart clocks).
_selffence_reset() { _last_confirmed_slot=""; _last_confirmed_advance_ts=$(mono_now); _selffence_noanswer_since=0; _selffence_votelag_since=0; _selffence_votelag_baseline=""; _selffence_votelag_healthy=0; _selffence_restore_pending=0; _selffence_restore_ref_ts=0; _selffence_noanswer_restore_pending=0; _selffence_votelag_restore_pending=0; _collision_strikes=0; _last_collision_check=0; }   # v0.6.9 (B1/S-6): also clear the collision-detector flap streak so each staked tenure debounces fresh

# v0.6.9 (H1.3): the ONE demote path for every standby self-fence signal. Order per N2: safety action
# FIRST (give_back_identity — which itself pages GAVE BACK ✅ / FAILED / escalates via the hard stop),
# the self-fence page AFTER. On a CONFIRMED demote (incl. DRY_RUN's logged success, so DRY_RUN does
# not re-fire every cycle):
#   - re-arm the self-fence trackers (N9: ONLY on success — a FAILED demote keeps the timers armed so
#     the next cycle retries; never one-and-done);
#   - arm the RE-TAKE LOCKOUT (SELF_FENCE_DEMOTE_TIME) and PERSIST it — after this demote our own
#     vote account WILL look delinquent (that is exactly why we fenced), so the normal
#     delinquency→takeover path must not take the identity right back;
#   - reset the takeover EPISODE state (window, N3 anchors, fast-path episode, liveness samples) so
#     the eventual post-cooldown evaluation starts from scratch with fresh gates;
#   - page 🚨 STANDBY SELF-FENCE — SWITCHED TO UNSTAKED with the reason.
# FAILURE DIRECTION: holder demote fails toward unstaked/hard-stop/page; the lockout fails toward
# NOT re-taking.
_selffence_demote() {
    local reason="$1"
    if give_back_identity "$reason"; then
        _selffence_reset
        SELF_FENCE_DEMOTE_TIME=$(mono_now)
        window_reset            # fresh takeover episode: window + N3 anchors + fast-path + liveness samples + confirm throttle
        _takeover_alert_sent=""
        save_state              # persist the lockout — a Restart=always monitor restart must not clear it
        alert "$reason — self-fenced: switched to our own unstaked identity; re-take locked out for ${SELF_FENCE_RETAKE_COOLDOWN}s (the staked vote account will look delinquent because WE stopped voting it)" "$UNSTAKED_PUBKEY" "STANDBY SELF-FENCE — SWITCHED TO UNSTAKED 🚨"
        return 0
    fi
    log_warn "[self-fence] demote (give-back) FAILED — keeping the timer armed to retry next cycle"
    return 1
}

# The re-take lockout ends with its window. SELF_FENCE_DEMOTE_TIME is a mono_now stamp of ONE boot, and load_state, which cannot tell
# how old a stamp of another boot is, re-holds it IN FULL (fail toward HELD). A mark left in the state file therefore started the whole
# lockout again at every later reboot, however long ago the self-fence was (measured: after a reboot a spare took the identity 446 s
# after the holder died instead of 70). So once the window has passed within this boot, the mark is cleared and saved. A lockout still
# running keeps its mark, and a reboot during it still re-holds it in full.
_selffence_lockout_expire() {
    [[ ${SELF_FENCE_DEMOTE_TIME:-0} -gt 0 ]] || return 0
    [[ $(( $(mono_now) - SELF_FENCE_DEMOTE_TIME )) -ge ${SELF_FENCE_RETAKE_COOLDOWN:-600} ]] || return 0   # [lockout: over]
    SELF_FENCE_DEMOTE_TIME=0
    save_state                                                                      # [lockout: saved]
    log_info "Re-take lockout over: ${SELF_FENCE_RETAKE_COOLDOWN:-600}s have passed since the self-fence demote; its mark is cleared, so a reboot does not start it again"
}

# v0.6.9 (H1): the PRIMARY's check_self_fence_isolation, ported body-for-body; the demote action is
# _selffence_demote (give-back + lockout) instead of switch_to_unstaked. Signals and their arming
# rules are byte-equivalent — see the primary for the full per-signal rationale (F1 no-answer,
# N6/N8 own-vote-lag, B2 hysteresis).
check_self_fence_isolation() {
    local now slot frozen health_result behind silent own_sample own_lv cluster_max vlag vlsust _sf_hc
    now=$(mono_now)   # v0.7 (Block 3): SAFETY clock — a backward wall step must not disarm the fence timers

    # (1) LOCAL confirmed-slot advancement — the authoritative isolation signal.
    slot=$(curl -s -m 5 "$LOCAL_RPC" -X POST \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"confirmed"}]}' 2>/dev/null \
        | jq -r '.result // empty' 2>/dev/null)
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit

    # v0.7 (Block 6.3 fix round 2, R6 — REG-D): an EMPTY answer is a no-answer (this branch, as ever); a
    # PRESENT but non-canonical slot (the ONE validator: leading zeros, a JSON string, >= 2^63, a float,
    # a sign) comes from the HOLDER's own node — garbage there fails toward "nobody holds the stake":
    # it counts as NOT ADVANCING (the frozen clock below runs), never as healthy and never as a
    # no-answer (which SELF_FENCE_NOANSWER_SECS=0 disables). Never a compare/arithmetic operand.
    # v0.7 (Block 6.3 fix round 3, S1 — H-R6-SILENCE): nor is garbage a CANONICAL answer — it keeps (or
    # starts, or backdates from the persisted start) the no-answer clock exactly as a silent read does
    # and fences when that clock is due, but never takes the no-answer path's returns, so its frozen
    # clock still runs below (NOANSWER=0 still fences through it). Only a canonical answer clears the
    # no-answer clock and its restored backdate — round 2 let garbage clear both: garbage followed by
    # silence fenced up to 25 s later than f22d492 in the loop, and a restart dropped the persisted silence.
    local _sf_garbage=0 _sf_quiet="silent"
    if [[ -n "$slot" ]] && ! _canon_uint "$slot"; then
        _sf_garbage=1; _sf_quiet="silent or non-canonical"
        log_warn "[self-fence] LOCAL getSlot(confirmed) answered a NON-CANONICAL slot ('${slot:0:40}') — garbage from our own node counts as NOT advancing (the frozen clock runs) and as no canonical answer (the no-answer clock keeps running), never as healthy"
    fi
    if [[ -z "$slot" || $_sf_garbage -eq 1 ]]; then
        # A BRIEF LOCAL no-answer is the validator-unreachable pause path, NOT isolation. A CONTINUOUS
        # silence while we hold staked (admin RPC up, so the loop stays in the STAKED branch) IS an
        # isolation signal (v0.6.5 F1) — time it and demote once it persists; never on a fresh start
        # (no baseline yet).
        if [[ "${SELF_FENCE_NOANSWER_SECS:-0}" =~ ^[0-9]+$ && $SELF_FENCE_NOANSWER_SECS -gt 0 && -n "$_last_confirmed_slot" ]]; then
            # v0.6.9 (H3): restart continuity — still silent across the monitor restart → inherit the
            # persisted silence clock (positive evidence only; a canonical answer drops the flag below).
            if [[ ${_selffence_noanswer_restore_pending:-0} -eq 1 ]]; then
                _selffence_noanswer_restore_pending=0
                _selffence_noanswer_since=$_selffence_restored_noanswer_since
                log_warn "[self-fence] LOCAL RPC still ${_sf_quiet} across the monitor restart — no-answer timer backdated to the persisted start ($(( now - _selffence_noanswer_since ))s ago) (v0.6.9 H3)"
            fi
            [[ $_selffence_noanswer_since -eq 0 ]] && _selffence_noanswer_since=$now   # first silent cycle
            silent=$(( now - _selffence_noanswer_since ))
            if [[ $silent -ge $SELF_FENCE_NOANSWER_SECS ]]; then
                log_warn "[self-fence] LOCAL getSlot(confirmed) ${_sf_quiet} ${silent}s (>= ${SELF_FENCE_NOANSWER_SECS}s) while staked — isolated → give back to unstaked"
                # v0.6.6 (N2) ordering: the demote never waits on notifier I/O (_selffence_demote pages
                # AFTER give_back_identity). v0.6.8 (B1)/N9: re-arm ONLY on a confirmed demote.
                _selffence_demote "self-fence: LOCAL RPC ${_sf_quiet} ${silent}s while staked — isolated"
                return 0
            fi
            if [[ $_sf_garbage -eq 0 ]]; then
                log_info "[self-fence] LOCAL getSlot(confirmed) no answer (${silent}s/${SELF_FENCE_NOANSWER_SECS}s) while staked — counting toward no-answer isolation"
                return 1
            fi
            log_info "[self-fence] LOCAL getSlot(confirmed) no CANONICAL answer (${silent}s/${SELF_FENCE_NOANSWER_SECS}s) while staked — counting toward no-answer isolation; the frozen clock runs too"
        elif [[ $_sf_garbage -eq 0 ]]; then
            log_warn "[self-fence] LOCAL getSlot(confirmed) no answer — treating as validator-unreachable, NOT isolation"
            return 1
        fi
    else
        # Got a CANONICAL answer — it clears the no-answer isolation timer (v0.6.5 F1) and drops the
        # pending backdate (v0.6.9 H3: the RPC answered → the persisted silence is NOT continuous).
        _selffence_noanswer_since=0
        _selffence_noanswer_restore_pending=0
    fi

    # v0.6.9 (H3): restart continuity for the frozen-slot signal — first successful read after a
    # restore: slot still not past the persisted baseline → the stall is CONTINUOUS → backdate the
    # advance clock (fence can fire immediately); a resumed validator clears instantly instead. A
    # garbage slot is not past it (R6).
    # v0.7 (Block 6.3 fix round 3, S2 — the slot member): pending 2 = the persisted baseline slot was
    # NON-CANONICAL (load_state restored it as 0: a baseline existed, its value is unknown), so the first
    # canonical answer is only the REFERENCE (it becomes the baseline below) and the backdate stays
    # pending for the next answer — advanced past the reference → healthy, dropped; not past it (or
    # garbage) → the persisted stall is continuous → applied.
    # v0.7 (Block 6.3 fix round 4, W2 — H4-RP2-HEALTHY-PAUSE): "not past it" needs LIVE evidence — while
    # the slot has not advanced past the reference and the reference is younger than
    # SELFFENCE_RESTORE_CONFIRM_SECS (derived at its one site) the pending is KEPT; an advance past it drops
    # the pending; a non-canonical answer applies it (the rp=1 rule); a silent read never reaches here.
    # Round 3 decided at the next answer, 3-5 s after the reference, and fenced a HEALTHY holder whose
    # confirmed slot paused one cycle (backdated to the persisted stall). What is applied: the persisted
    # stall stamp, or — over a YOUNG stall stamp (load_state) — the restore instant, never earlier. The
    # plain frozen clock keeps running from the reference meanwhile (an ISOLATION below the floor fires
    # first). So a still-frozen holder fences at the first read AT OR AFTER: over a stall stamp a window
    # old, reference + min(the floor, SELF_FENCE_ISOLATION_SECS) — up to one LOOP CYCLE past it (the free-read
    # harness: 45 / 15 s at grace 30 / 0 at CHECK_INTERVAL 1, 3 and 5; 51 / 21 s at 7); over a YOUNG stall stamp,
    # max(reference + the floor, restore + SELF_FENCE_ISOLATION_SECS) — about restore + 30 s at a short
    # grace (6.3 fix round 5 — P5T-FLOOR-EVERY-CADENCE, H5-W2-YOUNG-BOUND-COMMENT: the bound stated here
    # before held only at cadences that divide 15, and only over a stamp a window old). The pending is not
    # persisted: a monitor restart before the decision leaves the fence to the next instance (load_state).
    local _sf_rp_ref="${_selffence_restore_ref_ts:-0}" _sf_rp_keep=0
    if [[ ${_selffence_restore_pending:-0} -eq 1 && $_sf_rp_ref -gt 0 && $_sf_garbage -eq 0 && -n "$_last_confirmed_slot" ]]; then
        [[ $slot -le $_last_confirmed_slot && $(( now - _sf_rp_ref )) -lt $SELFFENCE_RESTORE_CONFIRM_SECS ]] && _sf_rp_keep=1
    fi
    if [[ ${_selffence_restore_pending:-0} -eq 2 && $_sf_garbage -eq 0 ]]; then
        _selffence_restore_pending=1; _selffence_restore_ref_ts=$now
    elif [[ $_sf_rp_keep -eq 1 ]]; then
        log_info "[self-fence] LOCAL confirmed slot not past the post-restart reference read yet (${slot} <= ${_last_confirmed_slot}; the reference is $(( now - _sf_rp_ref ))s old < ${SELFFENCE_RESTORE_CONFIRM_SECS}s) — the restored stall stays pending (W2)"
    elif [[ ${_selffence_restore_pending:-0} -ge 1 ]]; then
        _selffence_restore_pending=0; _selffence_restore_ref_ts=0
        if [[ -n "$_last_confirmed_slot" ]] && { [[ $_sf_garbage -eq 1 ]] || [[ $slot -le $_last_confirmed_slot ]]; }; then
            _last_confirmed_advance_ts=$_selffence_restored_advance_ts
            if [[ $_sf_rp_ref -gt 0 ]]; then
                log_warn "[self-fence] LOCAL confirmed slot not past the post-restart reference read (${slot:0:40} <= $_last_confirmed_slot; the reference is $(( now - _sf_rp_ref ))s old, the persisted baseline slot was non-canonical) — stall treated as continuous; advance clock anchored $(( now - _last_confirmed_advance_ts ))s back (W2)"
            else
                log_warn "[self-fence] LOCAL confirmed slot still not past the persisted baseline (${slot:0:40} <= $_last_confirmed_slot) across the monitor restart — stall treated as continuous; advance clock backdated $(( now - _last_confirmed_advance_ts ))s (v0.6.9 H3)"
            fi
        fi
    fi

    if [[ $_sf_garbage -eq 1 && -z "$_last_confirmed_slot" ]]; then
        # R6: garbage before any baseline — no slot to keep, but the frozen clock runs from the tenure's
        # reset stamp (or from now, when nothing ever stamped it): no advance is being shown
        [[ ${_last_confirmed_advance_ts:-0} -gt 0 ]] || _last_confirmed_advance_ts="$now"
    fi
    if [[ $_sf_garbage -eq 0 && -z "$_last_confirmed_slot" ]]; then
        _last_confirmed_slot="$slot"; _last_confirmed_advance_ts="$now"
        log_info "[self-fence] tracking LOCAL confirmed slot from $slot"
    elif [[ $_sf_garbage -eq 0 && $slot -gt $_last_confirmed_slot ]]; then
        _last_confirmed_slot="$slot"; _last_confirmed_advance_ts="$now"   # advancing → healthy
    else
        frozen=$(( now - _last_confirmed_advance_ts ))
        if [[ $frozen -ge $SELF_FENCE_ISOLATION_SECS ]]; then
            log_warn "[self-fence] LOCAL confirmed slot frozen at ${slot:0:40} for ${frozen}s (>= ${SELF_FENCE_ISOLATION_SECS}s) — ISOLATED from supermajority → give back to unstaked"
            _selffence_demote "self-fence: local confirmed slot frozen ${frozen}s — isolated from supermajority"
            return 0
        fi
        log_info "[self-fence] LOCAL confirmed slot not advancing (${frozen}s/${SELF_FENCE_ISOLATION_SECS}s) at ${slot:0:40}"
    fi

    # (2) Optional: LOCAL getHealth "behind by >N". LOCAL only; a non-answer is ignored, never isolation.
    if [[ "${SELF_FENCE_MAX_BEHIND:-0}" =~ ^[0-9]+$ && $SELF_FENCE_MAX_BEHIND -gt 0 ]]; then
        health_result=$(curl -s -m 5 "$LOCAL_RPC" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getHealth"}' 2>/dev/null)
        _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
        if [[ -n "$health_result" ]]; then
            _sf_hc=$(_health_class "$health_result")   # v0.7 (AG-1.5): names the answer; LOGGED when it changes, it decides nothing in this check
            if [[ "$_sf_hc" != "${_health_class_seen:-}" ]]; then
                _health_class_seen="$_sf_hc"
                if [[ "$_sf_hc" == "unknown" ]]; then
                    log_warn "[self-fence] LOCAL getHealth now reads UNKNOWN (Alpenglow: votor has seen no finalized slot yet) — this check does not act on it: it demotes only on a canonical numSlotsBehind above SELF_FENCE_MAX_BEHIND (${SELF_FENCE_MAX_BEHIND}) or on a garbage count"
                else
                    log_info "[self-fence] LOCAL getHealth now reads ${_sf_hc}"
                fi
            fi
            behind=$(echo "$health_result" | jq -r '.error.data.numSlotsBehind // empty' 2>/dev/null)
            # R6 (fix round 2): an EMPTY count is no count (ignored, as ever — a healthy "ok" has none); a
            # PRESENT but non-canonical count from our own node counts as BEHIND (fail toward the fence),
            # never as a usable number and never as healthy
            local _sf_behind=0
            if [[ -n "$behind" ]] && ! _canon_uint "$behind"; then
                _sf_behind=1
                log_warn "[self-fence] LOCAL getHealth answered a NON-CANONICAL numSlotsBehind ('${behind:0:40}') — garbage from our own node counts as BEHIND (fail toward the fence)"
            elif _canon_uint "$behind" && [[ $behind -gt $SELF_FENCE_MAX_BEHIND ]]; then   # M4: canonical or no count — never arithmetic on garbage
                _sf_behind=1
            fi
            if [[ $_sf_behind -eq 1 ]]; then
                log_warn "[self-fence] LOCAL getHealth behind by ${behind:0:40} slots (> ${SELF_FENCE_MAX_BEHIND}) — partial partition → give back to unstaked"
                _selffence_demote "self-fence: local getHealth behind ${behind:0:40} slots (> ${SELF_FENCE_MAX_BEHIND}) — isolated from supermajority"
                return 0
            fi
        fi
    fi

    # (3) N6 own-vote-lag — "can I BE HEARD?" (egress-only partition). ONE LOCAL getVoteAccounts at
    #     commitment=processed (N8: own lastVote AND cluster-max from the SAME payload — no cross-call
    #     skew). LOCAL only — NEVER T2/T3 (the egress is exactly what's broken). VOTE_PUBKEY is
    #     mandatory on the standby, so this sub-check is armed whenever the SLOTS/SECS knobs are > 0.
    #     "Cannot determine" (own/cluster lastVote unreadable) = no-signal: HOLD the timer as-is —
    #     a blip must not cancel a real growing lag, and cannot fire on its own (demote only on a
    #     readable over-threshold lag = positive local evidence).
    if [[ -n "$VOTE_PUBKEY" \
          && "${SELF_FENCE_VOTE_LAG_SLOTS:-0}" =~ ^[0-9]+$ && $SELF_FENCE_VOTE_LAG_SLOTS -gt 0 \
          && "${SELF_FENCE_VOTE_LAG_SECS:-0}" =~ ^[0-9]+$ && $SELF_FENCE_VOTE_LAG_SECS -gt 0 ]]; then
        own_sample=$(curl -s -m 5 "$LOCAL_RPC" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getVoteAccounts","params":[{"commitment":"processed"}]}' 2>/dev/null)
        _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
        own_lv=$(echo "$own_sample" | jq -r --arg vote "$VOTE_PUBKEY" '(.result.current + .result.delinquent)[]? | select(.votePubkey == $vote) | .lastVote // empty' 2>/dev/null | head -1)
        cluster_max=$(echo "$own_sample" | jq -r '[(.result.current + .result.delinquent)[]? | .lastVote] | map(numbers) | max // empty' 2>/dev/null)
        # R6 (fix round 2): both EMPTY-or-canonical as before (an empty one = cannot determine, HOLD the
        # timer as-is); a PRESENT but non-canonical own or cluster lastVote from our own node counts as
        # LAGGING (over the threshold — the sustain timer below runs; fail toward the fence), never the
        # vlag arithmetic and never "cannot determine"
        local _sf_vgarb=0
        if { [[ -n "$own_lv" ]] && ! _canon_uint "$own_lv"; } || { [[ -n "$cluster_max" ]] && ! _canon_uint "$cluster_max"; }; then
            _sf_vgarb=1
            log_warn "[self-fence] LOCAL getVoteAccounts answered a NON-CANONICAL lastVote (own '${own_lv:0:40}', cluster-max '${cluster_max:0:40}') — garbage from our own node counts as LAGGING (fail toward the fence)"
        fi
        if [[ $_sf_vgarb -eq 1 ]] || { _canon_uint "$own_lv" && _canon_uint "$cluster_max"; }; then   # M4: canonical, or garbage routed to lagging — never arithmetic on garbage
            local _sf_vshow
            if [[ $_sf_vgarb -eq 1 ]]; then vlag=$(( SELF_FENCE_VOTE_LAG_SLOTS + 1 )); _sf_vshow="a NON-CANONICAL lastVote"; else vlag=$(( cluster_max - own_lv )); [[ $vlag -lt 0 ]] && vlag=0; _sf_vshow="${vlag} slots"; fi
            # v0.6.9 (H3): restart continuity for N6 — still over threshold on the first read after a
            # restore (with the restored healthy baseline) → inherit the persisted sustain clock.
            # v0.7 (Block 6.3 fix round 4, W1 — H4-R6-VOTELAG): a GARBAGE-SLOT cycle ADDS N6 evidence and
            # never REMOVES it: its lagging (or garbage) vote reading consumes and applies the pending as
            # ever; its HEALTHY vote reading leaves the pending to a canonical cycle and does not count
            # toward the B2 reset below. (R6's fall-through let a node answering garbage on its slot reset
            # the sustain timer and drop the restored backdate — fencing later than de21927/f22d492, without
            # bound under an alternating pattern.)
            if [[ ${_selffence_votelag_restore_pending:-0} -eq 1 ]] && { [[ $_sf_garbage -eq 0 ]] || [[ $vlag -gt $SELF_FENCE_VOTE_LAG_SLOTS ]]; }; then
                _selffence_votelag_restore_pending=0
                if [[ $vlag -gt $SELF_FENCE_VOTE_LAG_SLOTS && -n "$_selffence_votelag_baseline" ]]; then
                    _selffence_votelag_since=$_selffence_restored_votelag_since
                    log_warn "[self-fence] own-vote lag still over threshold (${_sf_vshow}) across the monitor restart — sustain timer backdated $(( now - _selffence_votelag_since ))s (v0.6.9 H3)"
                fi
            fi
            if [[ $vlag -le $SELF_FENCE_VOTE_LAG_SLOTS ]]; then
                # Voting normally → healthy baseline; B2 hysteresis: clear the sustain timer only after
                # SELF_FENCE_VOTE_LAG_RESET_CYCLES CONSECUTIVE healthy cycles (a flapping egress must
                # not zero an accumulating timer with a single burst dip).
                _selffence_votelag_baseline=1
                if [[ $_sf_garbage -eq 0 ]]; then   # W1: a garbage-slot cycle's healthy vote reading is not a healthy CYCLE
                    [[ $_selffence_votelag_healthy -lt $SELF_FENCE_VOTE_LAG_RESET_CYCLES ]] && _selffence_votelag_healthy=$(( _selffence_votelag_healthy + 1 ))
                    [[ $_selffence_votelag_healthy -ge $SELF_FENCE_VOTE_LAG_RESET_CYCLES ]] && _selffence_votelag_since=0
                fi
            elif [[ -n "$_selffence_votelag_baseline" ]]; then
                # Over threshold AND a healthy baseline exists (not fresh-start/catch-up) → time it.
                _selffence_votelag_healthy=0
                [[ $_selffence_votelag_since -eq 0 ]] && _selffence_votelag_since=$now
                vlsust=$(( now - _selffence_votelag_since ))
                if [[ $vlsust -ge $SELF_FENCE_VOTE_LAG_SECS ]]; then
                    # v0.7 (AG-1.4): a VOTE-BASED trigger does not demote a node whose vote account is positively not in the epoch's vote set (its votes cannot count: a demote would not help) - one page instead
                    if _vat_hold "own-vote lag ${_sf_vshow} for ${vlsust}s"; then return 1; fi
                    log_warn "[self-fence] OWN vote lagging cluster-max by ${_sf_vshow} (> ${SELF_FENCE_VOTE_LAG_SLOTS}) for ${vlsust}s (>= ${SELF_FENCE_VOTE_LAG_SECS}s) while staked — votes not landing (egress isolation) → give back to unstaked"
                    _selffence_demote "self-fence: own votes not landing (lag ${_sf_vshow}, ${vlsust}s) — egress isolation"
                    return 0
                fi
                log_info "[self-fence] OWN vote lag ${_sf_vshow} (> ${SELF_FENCE_VOTE_LAG_SLOTS}) sustained ${vlsust}s/${SELF_FENCE_VOTE_LAG_SECS}s — counting toward egress-isolation self-fence"
            fi
            # else: over threshold but NO healthy baseline yet (fresh start / catching up) → do not arm.
        fi
        # own/cluster lastVote unreadable → cannot compute lag this cycle; HOLD the timer as-is
        # (fail toward staying staked — positive evidence only; see the header rules).
    fi

    return 1
}

# ========================= COLLISION DETECTOR (v0.6.9 M5) ======================
# DETECTION-ONLY: once two nodes hold the staked identity, none of the existing gates can see it —
# the holder reads "not delinquent" (the other node's votes land on the SAME vote account), N6 sees a
# fresh own lastVote (same account again), and the spare holds by design. This check pages the human;
# it must NEVER demote:
#   - Deciding the LOSER under a real collision is v0.7 (lease/witness) territory — an auto-demote
#     keyed on gossip would be a false-positive availability hazard, and a WRONG loser choice on both
#     nodes simultaneously is worse than the collision (both demote = full outage, or both re-take).
#   - Staked CRDS entries linger ~48h and flap under a genuine two-publisher fight, so the check
#     compares ENDPOINTS (full ip:port; presence alone means nothing) and requires 2 CONSECUTIVE
#     strikes before paging (gossip flap tolerance).
# FAILURE DIRECTION: ambiguity (any unreadable input) counts neither way — no page on garbage, no
# clearing of real evidence; a wrong page costs one 🚨 message, never an identity change.
check_identity_collision() {
    # Only while STAKED (caller gates too — belt and suspenders; a non-holder cannot collide).
    [[ -n "$STAKED_PUBKEY" && "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]] || return 0
    local now; now=$(date +%s)
    [[ $(( now - _last_collision_check )) -ge ${COLLISION_CHECK_INTERVAL:-60} ]] || return 0
    _last_collision_check=$now

    # Our OWN gossip endpoint — the LOCAL view of our own (staked) entry. LOCAL is authoritative for
    # self (the node keeps re-publishing its own ContactInfo).
    local own_ep
    own_ep=$(curl -s -m 5 "$LOCAL_RPC" -X POST \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null \
        | jq -r --arg pk "$STAKED_PUBKEY" '.result[]? | select(.pubkey == $pk) | .gossip // empty' 2>/dev/null | head -1)
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    if [[ -z "$own_ep" ]]; then
        log_info "[collision] cannot read our own gossip endpoint (LOCAL) — cannot compare this cycle (strikes held at ${_collision_strikes})"
        return 0
    fi

    # External vantages (T2 → T3): where does the cluster say the staked pubkey lives?
    local rpc cluster_info ext_ep mismatch_ep="" saw_self="" _cic_rc
    for rpc in "$TIER2_RPC" "$TIER3_RPC"; do
        [[ -z "$rpc" ]] && continue
        cluster_info=$(curl -s -m 10 "$rpc" -X POST \
            -H "Content-Type: application/json" \
            -d '{"jsonrpc":"2.0","id":1,"method":"getClusterNodes"}' 2>/dev/null)
        _cic_rc=$?
        _watchdog_pet   # §5 per-op pet (Block 5.2/FF-B1 N-audit): bounded op completed (rc captured above) — post-op placement covers EVERY exit (mismatch break-out, parse-continue, final loop exit); no-op outside the armed unit
        [[ $_cic_rc -eq 0 ]] || continue
        echo "$cluster_info" | jq -e '.result' &>/dev/null || continue
        ext_ep=$(echo "$cluster_info" | jq -r --arg pk "$STAKED_PUBKEY" '.result[]? | select(.pubkey == $pk) | .gossip // empty' 2>/dev/null | head -1)
        [[ -z "$ext_ep" ]] && continue
        if [[ "$ext_ep" != "$own_ep" ]]; then mismatch_ep="$ext_ep"; else saw_self=1; fi
    done

    if [[ -n "$mismatch_ep" ]]; then
        _collision_strikes=$(( _collision_strikes + 1 ))
        log_warn "[collision] staked identity advertised at NON-SELF endpoint ${mismatch_ep} (we are ${own_ep}) — strike ${_collision_strikes}/2"
        if [[ $_collision_strikes -ge 2 ]]; then
            _collision_strikes=2   # cap; keeps re-paging through the throttle while the condition persists
            if [[ $(( now - _last_collision_alert )) -ge $ALERT_THROTTLE ]]; then
                alert "Staked identity is advertised in gossip at ${mismatch_ep} while THIS node (${own_ep}) also holds it — two holders may be voting the same identity. NO automatic action taken (resolution is human — see the manual's 'Emergency: Split-Brain'). Verify which node should hold staked and demote the other NOW." "$STAKED_PUBKEY" "STAKED IDENTITY SEEN ELSEWHERE (possible collision) 🚨"
                _last_collision_alert=$now
            fi
        fi
    elif [[ -n "$saw_self" ]]; then
        # Positive self-match on an external vantage → genuinely clear; reset the strike streak.
        [[ $_collision_strikes -gt 0 ]] && log_info "[collision] external gossip shows our own endpoint again — strikes cleared"
        _collision_strikes=0
    else
        log_info "[collision] no external vantage answered with a staked entry — cannot compare this cycle (strikes held at ${_collision_strikes})"
    fi
    return 0
}

# ========================= AUTO-DETECT ========================================

# Full, untruncated validator argv. `systemctl status | grep` truncates long lines
# (validator command lines are huge) and misses flags hidden inside a wrapper ExecStart.
# Primary source: the live process cmdline via /proc (NUL-delimited, never truncated).
_validator_args_cache=""
get_validator_args() {
    [[ -n "$_validator_args_cache" ]] && { printf '%s' "$_validator_args_cache"; return; }
    local args="" pid=""
    pid=$(pgrep -x agave-validator 2>/dev/null | head -1)
    [[ -z "$pid" && "$VALIDATOR_TYPE" == "frankendancer" ]] && pid=$(pgrep -x fdctl 2>/dev/null | head -1)
    [[ -z "$pid" ]] && pid=$(pgrep -x solana-validator 2>/dev/null | head -1)
    if [[ -n "$pid" && -r "/proc/$pid/cmdline" ]]; then
        args=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
    fi
    # Fallback: systemd unit ExecStart (full, but misses flags set inside a wrapper script).
    # v0.7 (Block 5.4, reviewer GO condition): BOUNDED with the _rot_sysread idiom. Pre-Block-5
    # an unbounded read here was harmless (daemon hangs, Restart=always, nobody dies); under the
    # ARMED Type=notify unit it is the P1-capability trap from the other side — a wedged
    # systemctl HERE blocks startup pre-READY → TimeoutStartSec expires → `failed` → OnFailure →
    # the REAL fence fires on a HEALTHY validator. One doctrine, both call sites: the CLI is not
    # the enforcement plane and gets no clock — bounded, the empty-args path below already
    # handles the miss (explicit "set X in failover.env" refusals, not a hang). test_fence_rot
    # (19) pins the bound behaviorally; the (13) allowlist census pins the spelling.
    [[ -z "$args" ]] && args=$(timeout -k 2 5 systemctl show "${VALIDATOR_SERVICE:-solana}" -p ExecStart --value 2>/dev/null)
    _validator_args_cache="$args"
    printf '%s' "$args"
}

# Extract a flag value (handles "--flag val" and "--flag=val") from the validator argv.
_extract_arg() { sed -nE "s/.*$1[[:space:]=]+([^[:space:]]+).*/\1/p" <<<"$2" | head -1; }

detect_ledger_path() {
    [[ -n "$LEDGER_PATH" ]] && return
    LEDGER_PATH=$(_extract_arg '--ledger' "$(get_validator_args)")
    [[ -z "$LEDGER_PATH" ]] && { log_error "Cannot auto-detect ledger — set LEDGER_PATH in failover-standby.env"; exit 1; }
    log_info "Ledger: $LEDGER_PATH (auto-detected)"
}

# ========================= NUMERIC CONFIG VALIDATION (v0.6.5 F4) ===============
# Bash arithmetic treats a non-numeric value (e.g. "abc", "10s") as 0, which would silently collapse
# a delay/interval/threshold. Validate every numeric knob at startup: require ^[0-9]+$, normalize via
# 10# (so a leading-zero value isn't parsed as octal), and enforce a sane minimum — fail loudly
# otherwise. $1=var name, $2=min. Writes the normalized decimal back into the named variable.
_validate_numeric() {
    local name="$1" min="$2" val="${!1}"
    [[ "$val" =~ ^[0-9]+$ ]] || { log_error "Bad ${name}: require a non-negative integer (got '${val}')"; exit 1; }
    val=$((10#$val))
    [[ $val -ge $min ]] || { log_error "Bad ${name}: require an integer >= ${min} (got ${val})"; exit 1; }
    printf -v "$name" '%s' "$val"
}

# Validate the timing/threshold knobs not already covered by the window / vote-liveness relationship
# checks, then assert TAKEOVER_DELAY >= VOTE_LIVENESS_MIN_INTERVAL (with vote-liveness on) so the
# second lastVote sample is reachable within the delay. Assumes VOTE_LIVENESS_MIN_INTERVAL is already
# normalized (the vote-liveness block runs first).
validate_numeric_config() {
    _validate_numeric CHECK_INTERVAL 1
    _validate_numeric TURBO_INTERVAL 1
    _validate_numeric CONNECTIVITY_TIMEOUT 1
    _validate_numeric DELINQUENCY_RETRIES 1
    _validate_numeric TAKEOVER_DELAY 0
    _validate_numeric TAKEOVER_COOLDOWN 0
    _validate_numeric TAKEOVER_STARVATION_ALERT_SECS 0     # v0.7 (B3 s4 rework): starvation-page threshold (0 = off, drift-announced)
    _validate_numeric EXTERNAL_CONFIRM_THROTTLE 0
    _validate_numeric MAX_DELINQUENT_SLOTS 0
    _validate_numeric AG_TAKE_MARGIN_SLOTS 150               # v0.7 (AG-3.2): the armed take's readiness margin; below 150 slots (< the 34 s partition worst case at 5 slots/s) refuses to start
    _validate_numeric LOCAL_HEALTH_MAX_BEHIND 0
    _validate_numeric EXPECTED_PRIMARY_SELF_FENCE_SECS 0   # v0.6.6 (N1): cross-node timing safety
    _validate_numeric SELF_FENCE_MARGIN_SECS 0             # v0.6.6 (N1): cross-node timing safety
    _validate_numeric EXPECTED_PRIMARY_VOTE_LAG_SLOTS 0    # v0.6.8 (B2): reference for the EPSILON<<band assert
    _validate_numeric FASTPATH_CONFIRM_SAMPLES 1           # v0.6.8 (Option A): consecutive corroborated cycles
    _validate_numeric FASTPATH_STAGGER_SECS 0              # v0.6.8 (Option A): per-node stagger floor
    _validate_numeric VOTE_LIVENESS_MIN_SPAN 0             # v0.7 (B3 s4, ratified): episodic observation-span floor behind a FROZEN take (0 = disabled, drift-announced)
    _validate_numeric ALPENGLOW_GATE_CHECK_HOURS 0         # v0.7 (pre-Block-4, №9): tripwire probe cadence in hours (0 = off, drift-announced)
    _validate_numeric RPC_WATCH_SECS 0                     # v0.8: how often the RPC providers are checked, in seconds (0 = off; monitor only)
    _validate_semver MIN_VALIDATOR_VERSION                 # v0.7 (AG-1.5): the AG readiness minimum must be a semantic version
    _validate_numeric FENCE_ROT_CHECK_SECS 10                  # v0.7 (Block 5.4): armed fence-rot sweep cadence (floor 10; drift-announced)
    _validate_numeric FENCE_ROT_GRACE 0                         # v0.7 (Block 5.4): numeric shape first; the REAL floor is dynamic, just below
    # v0.7 (Block 5.4): FENCE_ROT_GRACE floor = max(600, ALERT_THROTTLE) — two reasons, both
    # load-bearing: a human must be able to read a page before an armed+staked holder
    # self-demotes over a systemd typo, and at least one CRITICAL re-page must land INSIDE the
    # grace (a grace shorter than the throttle would page once, then act in silence).
    local _rot_floor=600
    if [[ "${ALERT_THROTTLE:-600}" =~ ^[0-9]+$ && $((10#${ALERT_THROTTLE:-600})) -gt $_rot_floor ]]; then _rot_floor=$((10#${ALERT_THROTTLE:-600})); fi
    if [[ $FENCE_ROT_GRACE -lt $_rot_floor ]]; then
        log_error "Bad FENCE_ROT_GRACE: require an integer >= ${_rot_floor} (= max(600, ALERT_THROTTLE=${ALERT_THROTTLE:-600})) (got ${FENCE_ROT_GRACE}) — a human must be able to read a page before an armed+staked holder self-demotes, and at least one CRITICAL re-page must land inside the grace"
        exit 1
    fi
    _validate_numeric HEARTBEAT_INTERVAL 1
    _validate_numeric HEARTBEAT_PING_INTERVAL 1
    _validate_numeric LOG_MAX_SIZE 1
    if [[ "$VOTE_LIVENESS_VERIFY" == "true" && $TAKEOVER_DELAY -lt $VOTE_LIVENESS_MIN_INTERVAL ]]; then
        log_error "TAKEOVER_DELAY ($TAKEOVER_DELAY) must be >= VOTE_LIVENESS_MIN_INTERVAL ($VOTE_LIVENESS_MIN_INTERVAL) so the liveness 2nd sample is reachable within the takeover delay"
        exit 1
    fi
    # v0.6.8 (B2): EPSILON << PRIMARY self-fence band. The liveness "voting" threshold (EPSILON slots) must
    # sit far below the PRIMARY's SELF_FENCE_VOTE_LAG_SLOTS band, so a holder still landing votes inside its
    # own self-fence band is reliably seen here as "voting" → BLOCK (the coupling that keeps the
    # wedged-but-alive case safe — Audit-1 B7). Require EPSILON <= band/4. Skip when the reference is 0.
    if [[ "$VOTE_LIVENESS_VERIFY" == "true" && $EXPECTED_PRIMARY_VOTE_LAG_SLOTS -gt 0 && $(( VOTE_LIVENESS_EPSILON * 4 )) -gt $EXPECTED_PRIMARY_VOTE_LAG_SLOTS ]]; then
        log_error "VOTE_LIVENESS_EPSILON ($VOTE_LIVENESS_EPSILON) must be << the PRIMARY self-fence band EXPECTED_PRIMARY_VOTE_LAG_SLOTS ($EXPECTED_PRIMARY_VOTE_LAG_SLOTS) — require EPSILON <= band/4 so a still-voting holder reads as VOTING (anti wedged-but-alive). Lower EPSILON or raise the band."
        exit 1
    fi
    # v0.6.9 (H4/H1): the take/give-back admin-socket timeout is used even with the self-fence off, so
    # validate it unconditionally (>= the read path's 8s — same rule as the primary's B1).
    [[ "$SETIDENTITY_TIMEOUT" =~ ^[0-9]+$ && $((10#$SETIDENTITY_TIMEOUT)) -ge 8 ]] \
      || { log_error "Bad SETIDENTITY_TIMEOUT: require an integer >= 8 seconds (got ${SETIDENTITY_TIMEOUT})"; exit 1; }
    SETIDENTITY_TIMEOUT=$((10#$SETIDENTITY_TIMEOUT))
    _validate_numeric HARD_STOP_REVERIFY_SECS 0                # v0.6.9 (H2): hard-stop re-verify delay (0 = immediate re-check only)
    _validate_numeric HARD_STOP_EXIT_WAIT_SECS 1               # v0.7 (rc1 F19): how long the hard stop waits for the killed process to be gone (floor 1: at least one poll)
    _validate_numeric SELF_FENCE_RETAKE_COOLDOWN 0             # v0.6.9 (H1.3): 0 = no re-take lockout (NOT recommended)
    _validate_numeric COLLISION_CHECK_INTERVAL 1               # v0.6.9 (M5): collision-detector cadence
    _validate_numeric STATE_MAX_AGE_SECS 0                     # v0.6.9 (H3): baseline-restore freshness gate (0 = never restore)
    _validate_numeric STARTUP_STAKED_UNREACHABLE_ALERT_SECS 1  # v0.6.9 (H3): startup staked-unreachable page threshold
    # v0.6.9 (H1): promoted-holder self-fence knobs (ported from the primary's startup validation;
    # placed here so the startup-seam extraction used by the test-suite stays minimal). Only checked
    # with the fence armed; a bad value must not boot half-fenced.
    if [[ "$STANDBY_SELF_FENCE" == "true" ]]; then
        [[ "$SELF_FENCE_ISOLATION_SECS" =~ ^[0-9]+$ && $((10#$SELF_FENCE_ISOLATION_SECS)) -ge 5 ]] \
          || { log_error "Bad SELF_FENCE_ISOLATION_SECS: require an integer >= 5 (got ${SELF_FENCE_ISOLATION_SECS})"; exit 1; }
        SELF_FENCE_ISOLATION_SECS=$((10#$SELF_FENCE_ISOLATION_SECS))
        _validate_numeric SELF_FENCE_MAX_BEHIND 0              # 0 = getHealth demote off
        _validate_numeric SELF_FENCE_NOANSWER_SECS 0           # 0 = no-answer sub-check off
        _validate_numeric SELF_FENCE_VOTE_LAG_SLOTS 0          # 0 = N6 off
        _validate_numeric SELF_FENCE_VOTE_LAG_SECS 0           # 0 = N6 off
        [[ "$SELF_FENCE_VOTE_LAG_RESET_CYCLES" =~ ^[0-9]+$ && $((10#$SELF_FENCE_VOTE_LAG_RESET_CYCLES)) -ge 2 ]] \
          || { log_error "Bad SELF_FENCE_VOTE_LAG_RESET_CYCLES: require an integer >= 2 (1/0 disable the flap hysteresis) (got ${SELF_FENCE_VOTE_LAG_RESET_CYCLES})"; exit 1; }
        SELF_FENCE_VOTE_LAG_RESET_CYCLES=$((10#$SELF_FENCE_VOTE_LAG_RESET_CYCLES))
    fi
}

# v0.6.9 (M8): normalize an RPC URL for the vantage-independence comparison (trim trailing slashes).
_norm_rpc_url() { local u="$1"; while [[ "$u" == */ ]]; do u="${u%/}"; done; printf '%s' "$u"; }

# ========================= SAFETY-CONFIG DRIFT ANNOUNCEMENT (v0.7 Block 3, slice 3.5) ==========
# "We shipped ε=0" and "the fleet runs ε=0" are DIFFERENT claims: an env written by an older
# installer (installers ≤ v0.6.10 wrote VOTE_LIVENESS_EPSILON=2) silently overrides a newer
# daemon's stricter default after an in-place upgrade — the same class as the Unknown-identity and
# sticky-default incidents: config silently diverging from THIS version's intent. The fix is
# VISIBILITY, not force: at every startup, compare the critical safety knobs' EFFECTIVE values
# against THIS version's shipped defaults and, when the env overrides one in the LESS STRICT
# direction, say so — one log_warn per drifted knob, naming the knob, the env value, this
# version's default, and how to align. NEVER fatal, NEVER silently overriding, just never
# invisible. Equal-to-default or STRICTER: silent. Unset: silent (after sourcing, "env set the
# default" and "env didn't set it" are indistinguishable — by design that doesn't matter here:
# equal is silent either way, and silence is the healthy state — no drift, no startup noise).
# INVARIANT(announce-only): this section may ONLY log_warn — it must never mutate a knob, never
# exit, and never gate a code path (forcing would silently break rollback and operator intent).
# EXCLUDED (already fatal-or-page elsewhere — do NOT duplicate): PRIMARY_SELF_FENCE /
# STANDBY_SELF_FENCE=false (loud unfenced warnings + banner) and VOTE_LIVENESS_VERIFY=false
# (refuses to start unless ALLOW_UNFENCED_TAKEOVER=true explicitly accepts it).
#
# One knob: $1=name, $2=THIS version's shipped default, $3=strictness direction, $4=one-line
# consequence of running laxer. Directions (bash-3.2-safe: NO associative arrays — a flat
# per-daemon call table below drives this): low = lower-is-stricter (laxer when value > default);
# high = higher-is-stricter (laxer when value < default); low0 = lower-is-stricter BUT 0 disables
# the sub-check entirely, so 0 is the LAXEST value (distinct wording); bool = true-is-stricter
# (laxer when set non-empty and not "true" — the runtime gates read ${KNOB:-true}, so an EMPTY
# value behaves as true = strict = silent); boolf = false-is-stricter (laxer ONLY when
# explicitly "true" — the runtime gates read ${KNOB:-false}, so empty/absent is strict/silent;
# v0.7 Block 5.2 №8). Numeric-safe: a non-numeric value is SKIPPED here
# (startup validation elsewhere owns rejection — this must never add a second failure mode), and
# compared via 10# so a leading-zero value can't read as octal.
_drift_check() {
    local name="$1" def="$2" dir="$3" why="$4" val="${!1}" lax=0
    if [[ "$dir" == "bool" ]]; then
        [[ -n "$val" && "$val" != "true" ]] && lax=1
    elif [[ "$dir" == "semver" ]]; then
        # v0.7 (AG-1.5): a MINIMUM version is laxer the LOWER it is (a value that is no version is the validator's to refuse at startup)
        [[ "$(_semver_cmp "$val" "$def" 2>/dev/null)" == "-1" ]] && lax=1
    elif [[ "$dir" == "boolf" ]]; then
        # v0.7 (Block 5.2, №8): false-is-stricter twin of bool — laxer ONLY when explicitly
        # "true" (the runtime gates read ${KNOB:-false}, so empty/absent behaves as false =
        # strict = silent).
        [[ "$val" == "true" ]] && lax=1
    else
        [[ "$val" =~ ^[0-9]+$ ]] || return 0
        val=$((10#$val))
        case "$dir" in
            low)  [[ $val -gt $((10#$def)) ]] && lax=1 ;;
            high) [[ $val -lt $((10#$def)) ]] && lax=1 ;;
            low0) if [[ $val -eq 0 ]]; then lax=2; elif [[ $val -gt $((10#$def)) ]]; then lax=1; fi ;;
            high0) if [[ $val -eq 0 ]]; then lax=2; elif [[ $val -lt $((10#$def)) ]]; then lax=1; fi ;;
        esac
    fi
    if [[ $lax -eq 2 ]]; then
        log_warn "[config-drift] ${name}=0 DISABLES this sub-check entirely — the LAXEST possible setting (this version's default: ${def}) — ${why}; align: set ${name}=${def} in ${CONFIG_FILE} (or delete the line) and restart"
    elif [[ $lax -eq 1 ]]; then
        log_warn "[config-drift] ${name}=${val} is laxer than this version's default ${def} — ${why}; align: set ${name}=${def} in ${CONFIG_FILE} (or delete the line) and restart"
    fi
    return 0
}

# Called ONCE from startup_checks — AFTER the env is sourced and the numeric validation/
# normalization passes ran (a knob those passes reject never reaches here) and BEFORE any later
# startup gate can exit (e.g. the STANDBY's M9 cross-node timing enforcement): a laxer knob is
# announced even on a boot that then refuses, so the operator sees the drift next to the refusal.
announce_config_drift() {
    # ── [config-drift] shared safety-knob table — BYTE-IDENTICAL in both daemons (test_config_drift) ──
    _drift_check VOTE_LIVENESS_EPSILON 0 low "a still-voting holder advancing 1..ε slots reads FROZEN → a spare can take under a LIVE holder (double-sign)"
    _drift_check VOTE_LIVENESS_MIN_INTERVAL 10 high "a shorter sample pair gives a slow voter less time to show life → false FROZEN reads"
    _drift_check VOTE_LIVENESS_MIN_SPAN 40 high0 "a FROZEN-based take can rest on a shorter observed span this episode — a late-observed episode can take on ~one sample interval of observed silence"
    _drift_check SELF_FENCE_ISOLATION_SECS 30 low "an isolated holder keeps voting longer before self-fencing → erodes the relinquish-before-takeover margin"
    _drift_check SELF_FENCE_NOANSWER_SECS 30 low0 "a silent LOCAL RPC leaves the staked identity voting longer before the demote"
    _drift_check SELF_FENCE_VOTE_LAG_SLOTS 32 low0 "an egress-partitioned holder demotes later and can lose the relinquish-first race against a spare's takeover"
    _drift_check SELF_FENCE_VOTE_LAG_SECS 20 low0 "an egress-partitioned holder demotes later and can lose the relinquish-first race against a spare's takeover"
    _drift_check SELF_FENCE_MAX_BEHIND 150 low0 "a far-behind holder keeps its staked identity longer before the getHealth demote fires"
    _drift_check SELF_FENCE_HARD_STOP true bool "a wedged demote becomes alert-only — the staked identity can keep voting through it (the exact double-sign gap the hard-stop closes)"
    _drift_check ALPENGLOW_GATE_CHECK_HOURS 6 low0 "the Alpenglow tripwire reports less often — or never — whether the configured RPC serves the cluster this node validates (it is a report only: AG mode does not depend on it, so a quiet tripwire hides an RPC that answers for the wrong cluster)"
    _drift_check MIN_VALIDATOR_VERSION 4.4.0 semver "the AG page calls an older validator ready - one that may not carry the Alpenglow vote-history handling a warm swap relies on"
    _drift_check FENCE_ROT_CHECK_SECS 60 low "fence rot on an armed holder is detected later — the sweep re-verifies the effective fence properties on this cadence (§2.1-rev2.1 №2)"
    _drift_check FENCE_ROT_GRACE 1800 low "an armed+staked holder with a verifiably broken fence keeps voting longer before the graceful self-demote — the spare's watchdog-elapsed soundness rests on this holder-side self-enforcement (§2.1)"
    # ── [config-drift] end shared table ──
    # ── [config-drift] role-specific safety knobs ──
    _drift_check SELF_FENCE_RETAKE_COOLDOWN 600 high0 "after a self-fence demote this node can re-take the identity it JUST dropped sooner (that account WILL look delinquent+frozen — every normal gate would pass)"
    _drift_check EXPECTED_PRIMARY_SELF_FENCE_SECS 30 high "understates the PRIMARY's relinquish worst case → the cross-node takeover-delay floor computes too low"
    _drift_check SELF_FENCE_MARGIN_SECS 30 high "shrinks the cross-node safety margin → the takeover-delay floor computes too low"
    _drift_check TAKEOVER_STARVATION_ALERT_SECS 300 low0 "a silently-held takeover episode (blindness/flip/floor holds) would page later — or never"
    _drift_check PREWARM_VOTER_ADD false boolf "the pre-warm lever is LIVE-TEST-GATED (addendum §3/№8): do not enable before the testnet on-chain observation window"
    # (v0.7 Block 6.3.1 D5: the 6.3 M9 LOCAL_HEALTH_MAX_BEHIND announce that stood here BECAME THE
    # CLAMP — _clamp_local_health_max_behind, called from startup_checks right after
    # validate_numeric_config. It mutates the knob, so by INVARIANT(announce-only) it cannot live in
    # this section.)
}

# v0.7 (Block 6.3.1 D5 — the 6.3 M9 announce BECAME the clamp; fix round 1, R7 — the panel's L3; fix round 2, S5):
# LOCAL_HEALTH_MAX_BEHIND enters no decision — Tier-1 is ready iff getHealth answers ok, within THIS node's own
# --health-check-slot-distance; a configured value above that distance is clamped to it (below it: no effect, an
# info line). agave's getHealth reports a node "behind" only when it is MORE than that distance behind (agave 4.2.1 rpc/src/rpc_health.rs
# check(): Behind iff my slot < cluster slot − distance; the default distance is DELINQUENT_VALIDATOR_SLOT_DISTANCE
# = 128 — validator/src/commands/run/args/json_rpc_config.rs), so no "behind" report is ever within the effective
# value: Tier-1 is ready iff getHealth answers ok (tier1_check_local_health refuses every report); a smaller value
# cannot tighten that — getHealth reports no lag inside the distance (to narrow it, lower the node's own distance). History: the
# 6.3 build let a value above the distance ADMIT a spare that far behind (MEASURED at 200: a spare 150 slots
# behind took over 35 s into the holder's renewed voting — test_elapsed_provider (11m), flipped); 6.3.1 as first
# shipped capped it at 128 — still above a SMALLER non-default distance (the panel's L3: a spare 110 slots behind
# a distance-64 node took over 40 s into the holder's voting; v0.7 before 6.3.1 held with its default 100).
# The distance is read ONCE here from the validator's command line (get_validator_args — the live /proc argv,
# else the unit's ExecStart) for the log and the display; unreadable (no process, a wrapper hiding the flag,
# Frankendancer's config file) changes nothing in the decision — the report bounds the distance by itself.
# Announce (the cap = the readable distance, else agave's default 128): configured above the cap → ONE loud WARN
# naming the value and the cap (it cannot take effect; align the env) and the knob is set to the cap; below the
# cap → ONE info line (it behaves as the distance: every report exceeds it); equal → silent. Non-numeric:
# skipped (startup validation owns rejection; tier1_check_local_health refuses every report anyway).
# Mechanism twice, text once: tier1_check_local_health refuses at the comparison as well.
_lhmb_configured=""     # the value the env set, for the startup display (set by the clamp; empty = not run / non-numeric)
_lhmb_node_distance=""  # this node's --health-check-slot-distance as its command line shows it ("" = not readable there)
_clamp_local_health_max_behind() {
    local _d _v _cap _src
    _d=$(_extract_arg '--health-check-slot-distance' "$(get_validator_args)")
    _canon_uint "$_d" && _lhmb_node_distance=$_d
    [[ "${LOCAL_HEALTH_MAX_BEHIND:-}" =~ ^[0-9]+$ ]] || return 0
    _v=$((10#$LOCAL_HEALTH_MAX_BEHIND))
    _lhmb_configured=$_v
    if [[ -n "$_lhmb_node_distance" ]]; then
        _cap=$_lhmb_node_distance; _src="this node's own --health-check-slot-distance (${_lhmb_node_distance}, from its command line)"
    else
        _cap=128; _src="agave's default health-check distance (128 — this node's --health-check-slot-distance is not on its command line)"
    fi
    if [[ $_v -gt $_cap ]]; then
        log_warn "[config-clamp] LOCAL_HEALTH_MAX_BEHIND=${_v} CLAMPED to ${_cap} — above ${_src} it cannot take effect: agave reports 'behind' only beyond the node's distance and Tier-1 refuses every such report (the 6.3 build let a larger value ADMIT a spare that far behind as ready to take over; 6.3.1 as first shipped, up to 128); align: set LOCAL_HEALTH_MAX_BEHIND=${_cap} in ${CONFIG_FILE} (or delete the line) and restart"
        LOCAL_HEALTH_MAX_BEHIND=$_cap
    elif [[ $_v -lt $_cap ]]; then
        log_info "[config] LOCAL_HEALTH_MAX_BEHIND=${_v} behaves as the node's own health-check distance — ${_src}: getHealth reports 'behind' only beyond that distance, so every such report fails Tier-1 and a spare within it reads ok — the effective threshold is the node's own distance, whatever this value says"
    fi
    return 0
}

# v0.6.6 (N1): cross-node fail-over timing safety. The PRIMARY must self-fence (relinquish the staked
# identity) BEFORE any spare can take it; otherwise both hold staked across a partition heal →
# double-sign. This script cannot read the PRIMARY's config, so this is SEMI-enforcement: warn loudly
# (never fatal — refusing to start would leave the node unmonitored, the F2 philosophy) when this
# node's TAKEOVER_DELAY is not at least the PRIMARY self-fence worst case + the cross-node margin.
# Assumes the three knobs are already normalized to base-10 ints (validate_numeric_config ran first).
# Returns 0 if safe, 1 if unsafe (after emitting the warning + alert_warn).
check_crossnode_timing_safety() {
    # v0.6.9 (B2): ROLE-AWARE floor. A STANDBY (the FIRST spare) need only outwait the PRIMARY's
    # self-fence worst case (EXPECTED_PRIMARY_SELF_FENCE_SECS + margin). A BACKUP (a LATER spare) must
    # ALSO outwait the STANDBY's take becoming externally VISIBLE on T2/T3 — otherwise, when the STANDBY
    # takes at its own (smaller) delay, the BACKUP can confirm the SAME delinquency and TAKE before the
    # STANDBY's votes surface externally → two spares holding staked → DOUBLE-SIGN. A BACKUP must clear
    # ALL THREE floors (Phase-B2 F1): BACKUP floor = max(EXPECTED_PRIMARY_SELF_FENCE_SECS + margin,
    # Rule-2 120, STANDBY_TAKEOVER_DELAY + VOTE_LIVENESS_MIN_INTERVAL + SELF_FENCE_MARGIN_SECS). A BACKUP
    # with no positive STANDBY_TAKEOVER_DELAY REFUSES to start (Phase-B2 S-2) — the visibility term is
    # uncomputable, so fail closed rather than boot with a guessed 0 that could understate the floor.
    # Role comes from FAILOVER_ROLE (wizard-written, STANDBY|BACKUP); a legacy env WITHOUT it is DERIVED
    # as BACKUP iff STANDBY_TAKEOVER_DELAY is a smaller positive number than our own TAKEOVER_DELAY (a
    # first spare never outwaits a smaller peer). FAILURE DIRECTION: role AMBIGUITY → the less-strict
    # STANDBY floor, so a legitimate first spare is never falsely refused (fail toward availability); the
    # BACKUP branch itself fails toward the STRICTER floor (fail toward BLOCKING an early take).
    # v0.6.9 (Phase-B2 F2): normalize FAILOVER_ROLE (trim + uppercase) with a PORTABLE tr — a typo'd
    # 'backup' / ' BACKUP ' is honored as the explicit role, not silently derived. NO ${var^^} (bash 3.2
    # cannot parse it). An EMPTY role still falls to derivation (load-bearing: the role-less prod STANDBY
    # must keep booting).
    local _fr; _fr=$(printf '%s' "$FAILOVER_ROLE" | tr -d '[:space:]' | tr 'a-z' 'A-Z')
    _xnode_role="STANDBY"
    if [[ "$_fr" == "BACKUP" ]]; then
        _xnode_role="BACKUP"
    elif [[ "$_fr" != "STANDBY" ]]; then
        local _s=0 _t=0
        [[ "$STANDBY_TAKEOVER_DELAY" =~ ^[0-9]+$ ]] && _s=$((10#$STANDBY_TAKEOVER_DELAY))
        [[ "$TAKEOVER_DELAY" =~ ^[0-9]+$ ]] && _t=$((10#$TAKEOVER_DELAY))
        [[ $_s -gt 0 && $_s -lt $_t ]] && _xnode_role="BACKUP"
    fi
    if [[ "$_xnode_role" == "BACKUP" ]]; then
        # v0.6.9 (Phase-B2 S-2): a BACKUP CANNOT compute its take-visibility floor without the STANDBY's
        # delay. Fail CLOSED — refuse to start rather than boot with a guessed 0 (which would understate
        # the floor and could let the BACKUP take before the STANDBY's votes surface → two-spare
        # double-take). Routes through the same return-1 path enforce_ makes fatal (unless ALLOW_UNSAFE_TIMING).
        if [[ ! "$STANDBY_TAKEOVER_DELAY" =~ ^[0-9]+$ ]] || [[ $((10#$STANDBY_TAKEOVER_DELAY)) -le 0 ]]; then
            _xnode_need=$(( EXPECTED_PRIMARY_SELF_FENCE_SECS + SELF_FENCE_MARGIN_SECS )); [[ 120 -gt $_xnode_need ]] && _xnode_need=120
            _xnode_reason="BACKUP requires STANDBY_TAKEOVER_DELAY set to the STANDBY's TAKEOVER_DELAY — cannot compute the take-visibility floor without it. Set STANDBY_TAKEOVER_DELAY (or re-run the installer)."
            log_warn "⚠️  ⚠️  ⚠️  UNSAFE cross-node timing [BACKUP]: ${_xnode_reason}  ⚠️  ⚠️  ⚠️"
            alert_warn "⚠️ UNSAFE failover timing [BACKUP]: ${_xnode_reason}"
            return 1
        fi
        # v0.6.9 (Phase-B2 F1): a BACKUP must clear ALL THREE floors, not just STANDBY-visibility. The
        # PRIMARY-self-fence term (EXPECTED + margin) was dropped in B2 — a BACKUP that took before the
        # PRIMARY relinquished would double-sign with the PRIMARY. Floor = max(EXPECTED+margin, 120, vis).
        local _std=$((10#$STANDBY_TAKEOVER_DELAY))
        local _vis=$(( _std + VOTE_LIVENESS_MIN_INTERVAL + SELF_FENCE_MARGIN_SECS ))
        _xnode_need=$(( EXPECTED_PRIMARY_SELF_FENCE_SECS + SELF_FENCE_MARGIN_SECS ))
        [[ 120 -gt $_xnode_need ]] && _xnode_need=120
        [[ $_vis -gt $_xnode_need ]] && _xnode_need=$_vis
        _xnode_reason="BACKUP: max(PRIMARY self-fence ${EXPECTED_PRIMARY_SELF_FENCE_SECS}s + margin ${SELF_FENCE_MARGIN_SECS}s, Rule-2 120s, STANDBY take-visibility [STANDBY_TAKEOVER_DELAY ${_std}s + liveness ${VOTE_LIVENESS_MIN_INTERVAL}s + margin ${SELF_FENCE_MARGIN_SECS}s])"
    else
        _xnode_need=$(( EXPECTED_PRIMARY_SELF_FENCE_SECS + SELF_FENCE_MARGIN_SECS ))
        _xnode_reason="STANDBY: PRIMARY self-fence ${EXPECTED_PRIMARY_SELF_FENCE_SECS}s + margin ${SELF_FENCE_MARGIN_SECS}s"
    fi
    if [[ $TAKEOVER_DELAY -lt $_xnode_need ]]; then
        log_warn "⚠️  ⚠️  ⚠️  UNSAFE cross-node timing [${_xnode_role}]: TAKEOVER_DELAY=${TAKEOVER_DELAY}s < ${_xnode_need}s (${_xnode_reason}). A spare taking before the current holder's identity is externally relinquished → DOUBLE-SIGN on partition heal. Raise TAKEOVER_DELAY to >= ${_xnode_need}s.  ⚠️  ⚠️  ⚠️"
        alert_warn "⚠️ UNSAFE failover timing [${_xnode_role}]: TAKEOVER_DELAY=${TAKEOVER_DELAY}s < ${_xnode_need}s (${_xnode_reason}). Double-sign risk on heal — raise TAKEOVER_DELAY."
        return 1
    fi
    log_info "[cross-node] ${_xnode_role}: TAKEOVER_DELAY=${TAKEOVER_DELAY}s >= ${_xnode_need}s (${_xnode_reason}) — holder relinquishes before this node takes (safe)"
    return 0
}

# v0.6.9 (M9 + B2): cross-node timing violations are FATAL (opt-out). EXPECTED_PRIMARY_SELF_FENCE_SECS
# is an operator-typed claim with no runtime verification — this one guard is the only thing that can
# bite a hand-edited TAKEOVER_DELAY, so a violation now refuses to start, mirroring the ALLOW_UNFENCED
# double-opt-in pattern. The floor is ROLE-AWARE (B2): a BACKUP must outwait the STANDBY's take becoming
# externally visible, not just the PRIMARY's self-fence (see check_crossnode_timing_safety). The message
# text uses the floor/reason that check_ actually computed for THIS role. ALLOW_UNSAFE_TIMING=true
# (lab/testing ONLY) restores the old warn-and-continue.
# FAILURE DIRECTION: refuse-to-start — a spare that would take before the holder relinquishes is more
# dangerous than an unmonitored spare (the take is the dangerous direction; monitoring gaps only cost
# availability). The installers clamp to the safe floor, so wizard-generated configs never hit this.
enforce_crossnode_timing_safety() {
    if check_crossnode_timing_safety; then
        return 0
    fi
    if [[ "${ALLOW_UNSAFE_TIMING:-false}" == "true" ]]; then
        log_warn "⚠️ ALLOW_UNSAFE_TIMING=true — continuing DESPITE the unsafe cross-node timing above (lab/testing only; double-sign risk on heal)"
        alert_warn "⚠️ UNSAFE cross-node timing ACCEPTED via ALLOW_UNSAFE_TIMING=true [${_xnode_role}]: TAKEOVER_DELAY=${TAKEOVER_DELAY}s < ${_xnode_need}s. Lab/testing only."
        return 0
    fi
    log_error "UNSAFE cross-node timing is FATAL (v0.6.9 M9/B2) [${_xnode_role}]: TAKEOVER_DELAY=${TAKEOVER_DELAY}s < ${_xnode_need}s (${_xnode_reason}). Raise TAKEOVER_DELAY, or set ALLOW_UNSAFE_TIMING=true (lab/testing ONLY)."
    alert "TAKEOVER_DELAY=${TAKEOVER_DELAY}s < ${_xnode_need}s (${_xnode_reason}) — refusing to start (double-sign risk on heal). Raise TAKEOVER_DELAY or set ALLOW_UNSAFE_TIMING=true (lab only)." "$STAKED_PUBKEY" "UNSAFE CROSS-NODE TIMING — REFUSING TO START 🚨"
    exit 1
}

# _delinq_drift_note - AG-1 review round (Q4): an existing config keeps its MAX_DELINQUENT_SLOTS - the wizard preset moved 15 -> 24 and nothing rewrites a config.
# A value in 1..23 sits inside the tail of the measured healthy vote lag (p50 2, p90 8, max 9 slots), so a short lag spike reads as a delinquent holder. LOG ONLY, once per start, no
# page, no refusal to start: the knob feeds the holder-delinquency verdict, and the take that verdict leads to is withheld in Alpenglow mode. The 24 is the wizard's
# MAX_DELINQ_PRESET (test_ag_texts pins the two equal); the seconds are slots / _AG_SLOTS_PER_S_FAST in tenths (the shortest time a spike of that many slots can last, 5 slots/s).
# Standby only: the knob exists in this daemon alone. Called by startup_checks after validate_numeric_config has normalized the value to a plain base-10 integer.
_delinq_drift_note() {
    local _preset=24 _t10
    [[ $MAX_DELINQUENT_SLOTS -ge 1 && $MAX_DELINQUENT_SLOTS -lt $_preset ]] || return 0
    _ag_mode || return 0
    _t10=$(( MAX_DELINQUENT_SLOTS * 10 / _AG_SLOTS_PER_S_FAST ))
    log_warn "⚠️ MAX_DELINQUENT_SLOTS=${MAX_DELINQUENT_SLOTS} is below the Alpenglow preset ${_preset} — a lag spike of ≥ ${MAX_DELINQUENT_SLOTS} slots (≈ $(( _t10 / 10 )).$(( _t10 % 10 )) s) counts as delinquency (the healthy vote lag measured p50 2, p90 8, max 9 slots; docs/SAFETY.md, Slot time under Alpenglow). Log only: nothing is paged for it"
}

# ========================= STARTUP ============================================

# v0.7 (Block 7, B7.2): ONE standby monitor per node. Two copies - the operator's manual start beside the unit is the case - run the same decisions on the same node and each can call
# set-identity; the second one is refused here, before it consumes a fence marker (it would park in HOLD beside the first), before it reads an identity and before it touches the
# state file. flock -n on "$STATE_DIR/.standby.lock", held on descriptor 8 for the life of this process (children inherit it, the unit's cgroup kill ends them with the daemon) and
# released by its exit, however it ends: a lock file left behind by a dead copy is simply unlocked and is acquired. Exit status 77 is flock's own "held by another" (-E), so a flock that
# fails for another reason is told apart from a refusal. The refused copy pages ONCE - alert_warn logs the one line and sends the one page - and exits 3, having changed nothing.
# A GUARD, not a gate: no flock on the box, an unwritable state dir or a flock that fails for another reason is one warning and the daemon starts - a monitor that does not run (the
# holder's self-fence, the spare's take) is the larger loss. The state dir is created 0700 when missing; an existing one keeps its mode.
# Under the armed Type=notify unit (NOTIFY_SOCKET and WATCHDOG_USEC set) the refused copy sends READY=1 after its page and before its exit 3: a Type=notify unit whose main process exits BEFORE READY=1 ends
# `failed` whatever the exit status, and `failed` dispatches OnFailure= - the REAL fence, on a validator that is perfectly healthy (measured on systemd 255: systemd/README.md, "A refused second copy").
# Exit 3 after READY=1 is a clean stop to the monitor skeleton (SuccessExitStatus=3), so losing the race never reaches the fence. Outside the unit (the wizards' legacy units, a copy started by hand) nothing
# is sent; the wizards' units refuse the restart of exit 3 (RestartPreventExitStatus=3).
_single_instance_lock() {
    local _lf="$STATE_DIR/.standby.lock" _um _rc
    ( umask 077; mkdir -p "$STATE_DIR" ) 2>/dev/null
    if ! command -v flock >/dev/null 2>&1; then
        log_warn "[single-instance] flock not found - the single-instance guard is OFF (a second copy of this monitor would not be refused)"
        return 0
    fi
    _um=$(umask); umask 077
    { exec 8>>"$_lf"; } 2>/dev/null; _rc=$?
    umask "$_um"
    if [[ $_rc -ne 0 ]]; then
        log_warn "[single-instance] cannot open $_lf - the single-instance guard is OFF"
        return 0
    fi
    flock -n -E 77 8; _rc=$?
    case $_rc in
        0)  return 0 ;;
        77) alert_warn "🛑 SECOND INSTANCE REFUSED — another monitor of this role already runs on this node and holds ${_lf}; this copy exits 3 and has changed nothing"
            _watchdog_ready_refused
            exit 3 ;;
        *)  log_warn "[single-instance] flock failed (rc ${_rc}) on ${_lf} - the single-instance guard is OFF"
            return 0 ;;
    esac
}

startup_checks() {
    echo "============================================="
    echo " Solana STANDBY Failover v${FO_VERSION} (3-TIER RPC)"
    echo "============================================="

    _single_instance_lock     # v0.7 (Block 7, B7.2): FIRST of all - a second copy of this role exits 3 here, before it can consume a fence marker, read an identity or touch the state
    _consume_fence_markers    # v0.7 (Block 5.2 §2.2 → fix round HOLD-1): SECOND, right after the single-instance lock — before EVERY other fatal startup gate, so a fenced node parks in HOLD instead of looping a fatal exit-1 through OnFailure → fence-breaker → restart (see the function header); same-boot fenced-stopped → HOLD; stale → warn + monitor; fenced-demoted → note + clear on first clean cycle; inert when no marker exists (every host today)

    if [[ "$VALIDATOR_TYPE" == "frankendancer" ]]; then
        command -v fdctl &>/dev/null || { log_error "fdctl not found"; exit 1; }
        [[ -z "$CONFIG_TOML" ]] && { log_error "CONFIG_TOML required"; exit 1; }
    else
        [[ -f "$SOLANA_PATH/agave-validator" ]] || { log_error "agave-validator not found"; exit 1; }
        [[ -f "$SOLANA_PATH/solana-keygen" ]] || { log_error "solana-keygen not found"; exit 1; }
        detect_ledger_path
    fi
    command -v jq &>/dev/null || { log_error "jq required"; exit 1; }

    STAKED_PUBKEY=$(validate_keypair_file "$STAKED_KEYPAIR" "Staked") || exit 1
    UNSTAKED_PUBKEY=$(validate_keypair_file "$UNSTAKED_KEYPAIR" "Unstaked") || exit 1
    [[ -n "$STAKED_PUBKEY_OVERRIDE" ]] && { STAKED_PUBKEY="$STAKED_PUBKEY_OVERRIDE"; log_info "Staked pubkey override: $STAKED_PUBKEY"; }
    [[ "$STAKED_PUBKEY" == "$UNSTAKED_PUBKEY" ]] && { log_error "Same pubkeys!"; exit 1; }
    # v0.7 (pre-Block-4, №3): G2 (addendum §2.4) and the Option-A fast path both read "a live
    # publisher holds this unstaked key on box X" as "box X cannot sign staked votes" — sound only
    # while each unstaked key belongs to ONE host, so a shared key is refused here, same fatal
    # class as the staked==unstaked refusal above. PRIMARY_UNSTAKED_PUBKEY is space-separated →
    # membership, not whole-string equality.
    local _own_pk
    # shellcheck disable=SC2086
    for _own_pk in $PRIMARY_UNSTAKED_PUBKEY; do
        [[ "$UNSTAKED_PUBKEY" == "$_own_pk" ]] && { log_error "FATAL: our own UNSTAKED pubkey (${UNSTAKED_PUBKEY}) is listed in PRIMARY_UNSTAKED_PUBKEY — a shared unstaked pubkey across nodes breaks the relinquish-proof fence; each node needs its OWN unstaked keypair (README already requires it; now enforced)."; exit 1; }
    done
    [[ -z "$VOTE_PUBKEY" ]] && { log_error "VOTE_PUBKEY required"; exit 1; }

    # v0.6.5 (F2): the validator's STARTUP --identity must be the UNSTAKED keypair so a
    # solana.service restart (Restart=always) fails safe to NOT voting. If the running validator was
    # started on the STAKED key, a restart boots it VOTING even while demoted → double-sign-on-restart.
    # Page URGENT but do NOT refuse to start: refusing would leave the node unmonitored; a loud,
    # persistent alert is safer. (agave only — frankendancer takes its identity from CONFIG_TOML.)
    if [[ "$VALIDATOR_TYPE" != "frankendancer" ]]; then
        local startup_id_path startup_id_pub
        startup_id_path=$(_extract_arg '--identity' "$(get_validator_args)")
        if [[ -n "$startup_id_path" && -f "$startup_id_path" ]]; then
            startup_id_pub=$("$SOLANA_PATH/solana-keygen" pubkey "$startup_id_path" 2>/dev/null) || true
            if [[ -n "$startup_id_pub" && "$startup_id_pub" == "$STAKED_PUBKEY" ]]; then
                log_error "Validator startup --identity resolves to the STAKED key — a restart boots this node VOTING (double-sign-on-restart risk)"
                alert "Validator startup --identity is the STAKED key — a solana.service restart boots this node VOTING even while demoted (double-sign-on-restart). Fix it: the validator's startup --identity is this node's own UNSTAKED keypair, never re-pointed: every restart comes up unstaked." "$STAKED_PUBKEY" "STAKED STARTUP IDENTITY 🚨"
            fi
        fi
    fi

    # v0.6.1 (F6): validate sliding-window bounds. THRESHOLD>SIZE makes window_triggered
    # never fire (failover silently disabled); SIZE=0 would trigger on an empty window.
    # Single-line [[ ]] (bash 3.2 rejects backslash continuation inside the brackets); the
    # comparisons use $((10#…)) so a leading-zero value isn't parsed as octal (bash 3.2
    # would throw "value too great for base" on e.g. 08). Regex guards non-numeric first.
    [[ "$DELINQUENCY_WINDOW_SIZE" =~ ^[0-9]+$ && "$DELINQUENCY_WINDOW_THRESHOLD" =~ ^[0-9]+$ && $((10#$DELINQUENCY_WINDOW_THRESHOLD)) -ge 1 && $((10#$DELINQUENCY_WINDOW_SIZE)) -ge $((10#$DELINQUENCY_WINDOW_THRESHOLD)) ]] \
      || { log_error "Bad window config: require 1<=THRESHOLD<=SIZE (got ${DELINQUENCY_WINDOW_THRESHOLD}/${DELINQUENCY_WINDOW_SIZE})"; exit 1; }
    # Normalize to base-10 so later window arithmetic never misreads a leading-zero value.
    DELINQUENCY_WINDOW_SIZE=$((10#$DELINQUENCY_WINDOW_SIZE)); DELINQUENCY_WINDOW_THRESHOLD=$((10#$DELINQUENCY_WINDOW_THRESHOLD))

    # v0.6.2 (C1): validate the vote-liveness knobs — they gate the AUTHORITATIVE anti-double-sign
    # fence, so a typo here must not silently disable it. Octal-safe ($((10#…)), same as F6). Require
    # MIN_INTERVAL > EPSILON so that even at a conservative ~1 slot/s a voting holder advances past
    # EPSILON within the interval (else a live voter could be misread as "frozen" → false ALLOW).
    # MIN_INTERVAL >= 5 gives a sane floor; a huge EPSILON typo forces a huge MIN_INTERVAL, which
    # fails this check at startup rather than disabling the fence.
    [[ "$VOTE_LIVENESS_EPSILON" =~ ^[0-9]+$ && "$VOTE_LIVENESS_MIN_INTERVAL" =~ ^[0-9]+$ && $((10#$VOTE_LIVENESS_MIN_INTERVAL)) -ge 5 && $((10#$VOTE_LIVENESS_MIN_INTERVAL)) -gt $((10#$VOTE_LIVENESS_EPSILON)) ]] \
      || { log_error "Bad vote-liveness config: require EPSILON>=0, MIN_INTERVAL>=5 and MIN_INTERVAL>EPSILON (got eps=${VOTE_LIVENESS_EPSILON} interval=${VOTE_LIVENESS_MIN_INTERVAL})"; exit 1; }
    VOTE_LIVENESS_EPSILON=$((10#$VOTE_LIVENESS_EPSILON)); VOTE_LIVENESS_MIN_INTERVAL=$((10#$VOTE_LIVENESS_MIN_INTERVAL))

    # v0.6.3 (Block 1): vote-liveness is REQUIRED — it is the authoritative split-brain fence.
    # Refuse to start with it disabled unless the operator explicitly accepts an UNFENCED takeover
    # (ALLOW_UNFENCED_TAKEOVER=true). This closes the old "both fences off → silent unfenced
    # takeover with only a warning" hole. Mirrors the F4 auto-reject pattern (fail at startup, loud).
    if [[ "$VOTE_LIVENESS_VERIFY" != "true" ]]; then
        if [[ "${ALLOW_UNFENCED_TAKEOVER:-false}" == "true" ]]; then
            log_warn "⚠️  ⚠️  ⚠️  VOTE_LIVENESS_VERIFY=false AND ALLOW_UNFENCED_TAKEOVER=true — NO split-brain fence; takeover is UNFENCED (double-sign risk; retained path: v0.7 withholds every take)  ⚠️  ⚠️  ⚠️"
        else
            log_error "VOTE_LIVENESS_VERIFY must be true (the authoritative split-brain fence). Refusing to start unfenced — set ALLOW_UNFENCED_TAKEOVER=true ONLY if you accept the double-sign risk (retained path: v0.7 withholds every take either way)."
            exit 1
        fi
    fi

    # v0.6.5 (F3): ALLOW_TAKEOVER_WHEN_EXTERNAL_RPC_DOWN is deprecated and ignored — it could never
    # deliver an emergency takeover (the authoritative vote-liveness fence also needs T2/T3 to sample
    # lastVote, so both-externals-down always blocks). Warn loudly if it is still set true in an env.
    if [[ "${ALLOW_TAKEOVER_WHEN_EXTERNAL_RPC_DOWN:-false}" == "true" ]]; then
        log_warn "⚠️ ALLOW_TAKEOVER_WHEN_EXTERNAL_RPC_DOWN is DEPRECATED and IGNORED (v0.6.5 F3): it cannot force a takeover while the vote-liveness fence needs external RPCs. For a genuine emergency local-only takeover use ALLOW_UNFENCED_TAKEOVER=true + VOTE_LIVENESS_VERIFY=false."
    fi

    # v0.6.9 (M6): GIVE_BACK_MODE=auto was offered by older installers but NEVER implemented — the
    # STAKED branch implements only "manual", so "auto" was a silent no-op the operator believed was
    # armed. Coerce to manual with a loud warning. FAILURE DIRECTION: manual = the holder HOLDS (the
    # documented safe behavior); never an unimplemented silent pathway.
    if [[ "$GIVE_BACK_MODE" == "auto" ]]; then
        log_warn "⚠️ GIVE_BACK_MODE=auto is not implemented — treated as manual (hold after takeover; operator-driven give-back). Fix the env to GIVE_BACK_MODE=\"manual\"."
        alert_warn "⚠️ GIVE_BACK_MODE=auto is not implemented — treated as manual."
        GIVE_BACK_MODE="manual"
    fi

    validate_numeric_config   # v0.6.5 (F4): reject/normalize all remaining numeric knobs + delay assert
    _clamp_local_health_max_behind   # v0.7 (Block 6.3.1 D5; fix round 1, R7; fix round 2, S5): Tier-1 is ready iff getHealth answers ok (within this node's own --health-check-slot-distance) — LOCAL_HEALTH_MAX_BEHIND above that distance (or above 128) → clamped, loud WARN (the 6.3 M9 announce became this clamp); below it → an info line: no effect

    announce_config_drift     # v0.7 (Block 3, slice 3.5): env safety knobs laxer than THIS version's defaults — one line each (visibility, never force; BEFORE the M9 gate so drift is visible next to a timing refusal)

    _enforce_one_arm_state    # v0.7 (Block 5 skeleton, №1): refuse DRY_RUN=true + REAL fence unit — CRITICAL + exit 1; structurally inert while no fence unit exists (every host today). Runs AFTER marker consumption (fix round HOLD-1): on a fenced node this refusal must not preempt HOLD.
    _rot_capture_intent       # v0.7 (Block 5.4): fence-intent anchor for the rot sweep — armed-unit only (structurally inert on every host today); captured HERE, at startup, so runtime real→none / real→page-only is classifiable as "the fence is GONE" (a first-sweep capture would bless an early deletion as intent)
    _proof_startup_check      # v0.7 (Block 6.1, §2.7 [6.0-COND-4]): the LOUD unpaired/bypass state — CRITICAL page at EVERY armed-spare start (no/invalid/page-only pairing token, and the ALLOW_UNFENCED_TAKEOVER every-start scream); armed+spare only — structurally inert on every host today

    enforce_crossnode_timing_safety   # v0.6.9 (M9): FATAL on an unsafe TAKEOVER_DELAY unless ALLOW_UNSAFE_TIMING=true (was warn-only in v0.6.6–v0.6.8)

    # v0.6.8 (Option A): validate the fast-path config. Fail-CLOSED (never fatal — F2: keep monitoring):
    # a misconfigured fast-path simply does not fire and the proven v0.6.7 timer governs. The ONE fatal
    # case is watching the STAKED pubkey (would fast-take on the holder's own staked entry = inversion).
    if [[ "$WITNESS_FASTPATH" == "true" ]]; then
        if [[ -z "$PRIMARY_UNSTAKED_PUBKEY" ]]; then
            log_warn "⚠️ WITNESS_FASTPATH=true but PRIMARY_UNSTAKED_PUBKEY is empty — fast-path DISABLED (fail-closed). Set the holder's unstaked pubkey(s) to enable."
        fi
        local _fp_pk
        # shellcheck disable=SC2086
        for _fp_pk in $PRIMARY_UNSTAKED_PUBKEY; do
            [[ "$_fp_pk" == "$STAKED_PUBKEY" ]] && { log_error "FATAL: PRIMARY_UNSTAKED_PUBKEY contains the STAKED pubkey — the fast-path would fast-take on the holder's own staked gossip entry (inversion). Watch the holder's UNSTAKED identity only."; exit 1; }
            [[ "$_fp_pk" =~ ^[1-9A-HJ-NP-Za-km-z]{32,44}$ ]] || log_warn "⚠️ PRIMARY_UNSTAKED_PUBKEY entry '${_fp_pk}' does not look like a base58 pubkey — fast-path will never match it."
        done
        if [[ "$FASTPATH_PEER_RECOVERY_MANUAL" != "true" ]]; then
            log_warn "⚠️ WITNESS_FASTPATH=true but FASTPATH_PEER_RECOVERY_MANUAL!=true — fast-path DISABLED (fail-closed, A4). Affirm ALL staked-capable peers run RECOVERY_MODE=manual, then set it true."
        fi
        if [[ -z "$TIER2_RPC" || -z "$TIER3_RPC" ]]; then
            log_warn "⚠️ WITNESS_FASTPATH needs TWO external RPC vantage points (TIER2 and TIER3) for anti-co-partition corroboration (A6); with one configured the fast-path will never fire."
        fi
        # v0.6.8 (S1): compute + ENFORCE the inter-spare stagger floor (fail-closed on bad config).
        if _fastpath_compute_stagger; then
            [[ $_fastpath_stagger_floor -gt $FASTPATH_STAGGER_SECS ]] && log_warn "[fast-path] effective stagger floor raised to ${_fastpath_stagger_floor}s (= TAKEOVER_DELAY ${TAKEOVER_DELAY} - STANDBY_TAKEOVER_DELAY ${STANDBY_TAKEOVER_DELAY}); configured FASTPATH_STAGGER_SECS=${FASTPATH_STAGGER_SECS} was below the required floor — a BACKUP cannot fast-take ahead of the STANDBY"
        else
            log_warn "⚠️ ${_fastpath_disabled} — fast-path DISABLED (fail-closed). Set STANDBY_TAKEOVER_DELAY to the STANDBY's TAKEOVER_DELAY on EVERY spare (STANDBY and BACKUP)."
            alert_warn "⚠️ Fast-path disabled: ${_fastpath_disabled}. Set STANDBY_TAKEOVER_DELAY = the STANDBY's TAKEOVER_DELAY on every spare."
        fi
    fi

    # v0.7 (Block 5.2, №8): pre-warm lever — bool-ish validation: ONLY the exact string "true"
    # arms it; anything else (typo, empty, unset) is false. FAILURE DIRECTION: toward OFF
    # (zero admin calls). When armed, the live-test gate is said out loud at every startup.
    if [[ "$PREWARM_VOTER_ADD" != "true" && "$PREWARM_VOTER_ADD" != "false" && -n "$PREWARM_VOTER_ADD" ]]; then
        log_warn "⚠️ PREWARM_VOTER_ADD='${PREWARM_VOTER_ADD}' is not true/false — coerced to false (fail toward OFF)"
        PREWARM_VOTER_ADD=false
    fi
    [[ "$PREWARM_VOTER_ADD" == "true" ]] && _ag_mode && log_warn "⚠️ PREWARM_VOTER_ADD=true is INERT in Alpenglow mode — FO never adds the staked voter, so the lever does nothing (docs/SAFETY.md, Alpenglow)"
    [[ "$PREWARM_VOTER_ADD" == "true" ]] && log_warn "⚠️ PREWARM_VOTER_ADD=true — the pre-warm lever is LIVE-TEST-GATED (addendum §3/№8): do not enable before the testnet on-chain observation window"
    # v0.7 (AG-3.1): the arm switch is exact - only the literal "true" arms the take; anything else (set and non-empty) is coerced to false with ONE warning naming the value (FAILURE DIRECTION: toward NOT armed).
    [[ "$AG_ARMED_TAKE" != "true" && "$AG_ARMED_TAKE" != "false" && -n "$AG_ARMED_TAKE" ]] && { log_warn "⚠️ AG_ARMED_TAKE='${AG_ARMED_TAKE}' is not exactly true or false - this spare is NOT ARMED (only the literal true arms the take)"; AG_ARMED_TAKE=false; }
    # The pairing rule (AG-3.4): this spare's TAKEOVER_DELAY >= the holder's HOLDER_GAP_DEMOTE_SECS + 30. The holder's value is on another host and unreadable here; 60 = its DEFAULT 30 + 30.
    # ARMED with a delay below it REFUSES to start (like the delay below the safe floor; DRY_RUN is no exception: it mirrors the live decision); a spare that is not armed only says so.
    [[ "$AG_ARMED_TAKE" == "true" && "$TAKEOVER_DELAY" -lt 60 ]] && { log_error "AG_ARMED_TAKE=true with TAKEOVER_DELAY=${TAKEOVER_DELAY}s < 60s - refusing to start: the pairing rule wants this spare's TAKEOVER_DELAY >= the holder's HOLDER_GAP_DEMOTE_SECS (default 30) + 30, because a holder whose host froze for longer than this delay could wake after the take and vote before its gap rule demotes it. Raise TAKEOVER_DELAY (shipped 60) or set AG_ARMED_TAKE=false (docs/SAFETY.md, Armed cold take)"; exit 1; }
    [[ "$AG_ARMED_TAKE" == "true" ]] && log_warn "⚠️ AG_ARMED_TAKE=true - this spare WILL take the staked identity by itself (cold take) when every gate says take and the readiness margin (AG_TAKE_MARGIN_SLOTS=${AG_TAKE_MARGIN_SLOTS}) holds (docs/SAFETY.md, Armed cold take)"
    [[ "$AG_ARMED_TAKE" != "true" && "$TAKEOVER_DELAY" -lt 60 ]] && log_warn "⚠️ TAKEOVER_DELAY=${TAKEOVER_DELAY}s < 60s: this spare is not armed, so it only pages - but arming it (AG_ARMED_TAKE=true) would refuse to start until TAKEOVER_DELAY is at least 60 (the pairing rule against the holder's HOLDER_GAP_DEMOTE_SECS: shipped 60 >= 30 + 30; docs/SAFETY.md, Armed cold take)"

    _delinq_drift_note   # AG-1 fix round (Q4): a configured fast-detect below the Alpenglow preset is said once, log only

    # v0.6.9 (M8): TIER2/TIER3 vantage-independence. Identical URLs silently void A6 ("two vantages")
    # and the liveness fence's fallback independence. Warn loudly — NOT fatal (single-provider users
    # keep working, loudly) — and force the fast-path OFF: A6 explicitly requires two DISTINCT
    # vantage points. FAILURE DIRECTION: fast-path fail-closed → the proven timer governs.
    if [[ -n "$TIER2_RPC" && -n "$TIER3_RPC" && "$(_norm_rpc_url "$TIER2_RPC")" == "$(_norm_rpc_url "$TIER3_RPC")" ]]; then
        log_warn "⚠️ TIER2_RPC == TIER3_RPC — single vantage point: A6 corroboration and the liveness fallback are no longer independent. Use two DISTINCT providers."
        alert_warn "⚠️ TIER2_RPC == TIER3_RPC — single vantage point. Configure two distinct RPC providers."
        if [[ "$WITNESS_FASTPATH" == "true" ]]; then
            _fastpath_disabled="TIER2_RPC == TIER3_RPC — single vantage (A6 requires two distinct vantage points)"
            log_warn "⚠️ ${_fastpath_disabled} — fast-path DISABLED (fail-closed)."
        fi
    fi

    load_state   # v0.6.1 (F7): restore persisted takeover-cooldown timer (if any); v0.6.9 (H3/H1.3/M10): + self-fence baseline / re-take lockout / legacy-state migration

    # Test tiers
    log_info "Testing RPC tiers..."
    local slot
    slot=$(curl -s -m 5 "$LOCAL_RPC" -X POST -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null | jq -r '.result // empty' 2>/dev/null)
    [[ -n "$slot" ]] && log_info "Tier 1 (LOCAL): OK (slot $slot)" || log_warn "Tier 1 (LOCAL): not ready"

    slot=$(curl -s -m 10 "$TIER2_RPC" -X POST -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null | jq -r '.result // empty' 2>/dev/null)
    [[ -n "$slot" ]] && log_info "Tier 2 (ALCHEMY): OK (slot $slot)" || log_warn "Tier 2 (ALCHEMY): unreachable"

    slot=$(curl -s -m 10 "$TIER3_RPC" -X POST -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"finalized"}]}' 2>/dev/null | jq -r '.result // empty' 2>/dev/null)
    [[ -n "$slot" ]] && log_info "Tier 3 (PUBLIC): OK (slot $slot)" || log_warn "Tier 3 (PUBLIC): unreachable"

    # Wait for local validator
    log_info "Waiting for local validator..."
    CURRENT_IDENTITY=""
    local wc=0 _wait_start _wait_alerted=0 _wait_start_mono _wait_last_repage _wait_now_mono
    _wait_start=$(date +%s)   # v0.6.9 (H3)
    _wait_start_mono=$(mono_now); _wait_last_repage=$_wait_start_mono   # v0.7 (Block 5.2 fix round, FF-4): armed-only re-page cadence — mono clock (the HOLD re-page idiom; no new wall-clock site)
    while [[ -z "$CURRENT_IDENTITY" && "$_running" == "true" ]]; do
        heartbeat_ping   # v0.6.9 (H3): the dead-man's switch must not go dark while we wait here
        CURRENT_IDENTITY=$(get_local_identity 2>/dev/null) || true
        if [[ -z "$CURRENT_IDENTITY" ]]; then
            wc=$((wc+1)); [[ $((wc%10)) -eq 0 ]] && log_warn "Waiting... ($wc)"
            # v0.6.9 (H3): the persisted state says we were STAKED (promoted holder) and the validator
            # has been unreachable since monitor startup — the daemon cannot self-fence/demote, and a
            # BACKUP may confirm delinquency and take over → page URGENT, once. FAILURE DIRECTION:
            # toward paging the operator (holder path); a false page costs one 🚨.
            if [[ $_wait_alerted -eq 0 && "$_persisted_role" == "staked" \
                  && $(( $(date +%s) - _wait_start )) -ge $STARTUP_STAKED_UNREACHABLE_ALERT_SECS ]]; then
                # v0.7 (Block 5.2 fix round, FF-1): the alert below is a bounded op (Telegram
                # -m 10 + webhook -m 10 = 20 s) — re-send EXTEND immediately BEFORE and AFTER
                # it (extend-after-bounded-op, mirroring per-op pets) so the alert term cannot
                # stretch an EXTEND→EXTEND gap past the 60 s deadline even when the alert
                # iteration immediately follows an evidence-flap iteration (the 72 s panel
                # trace; full arithmetic at _watchdog_extend_startup). Both sends stay
                # evidence-gated; no-ops outside the armed unit.
                _watchdog_extend_if_starting 2>/dev/null
                log_warn "Persisted role STAKED + local validator unreachable ${STARTUP_STAKED_UNREACHABLE_ALERT_SECS}s+ at startup — sending URGENT alert"
                alert "STANDBY was STAKED (promoted holder) at last save + local validator unreachable since monitor startup (>${STARTUP_STAKED_UNREACHABLE_ALERT_SECS}s) — the daemon cannot self-fence/demote; in Alpenglow mode no spare takes the identity by itself unless it is armed (AG_ARMED_TAKE=true), so by default it stays on this node until an operator moves it. Intervene (stop the validator; move the identity only by the warm swap, docs/SAFETY.md)." "$STAKED_PUBKEY" "STANDBY UNREACHABLE WHILE STAKED 🚨"
                _wait_alerted=1
                _watchdog_extend_if_starting 2>/dev/null
            fi
            # v0.7 (Block 5.2 fix round, FF-4): under the ARMED unit an honest
            # eternal-"starting" wait extends indefinitely with only the one-shot H3 page
            # above, while protection is dark (pre-READY; the external heartbeat stays
            # green). Re-page through ALERT_THROTTLE while the wait persists — loud, no
            # behavior change. Armed-only: un-armed hosts keep the v0.6.9 behavior (log
            # lines only) — structural inertness. Placed immediately BEFORE the
            # per-iteration extension gate so an extension lands right after this bounded
            # page (extend-after-bounded-op again).
            if _watchdog_active 2>/dev/null; then   # 2>/dev/null: the P-e bare seam sources this region without the helper — command-not-found must stay silent there (the _watchdog_extend_if_starting idiom)
                _wait_now_mono=$(mono_now)
                if [[ $(( _wait_now_mono - _wait_last_repage )) -ge ${ALERT_THROTTLE:-600} ]]; then
                    _wait_last_repage=$_wait_now_mono
                    alert_warn "⚠️ validator still in startup after $(( _wait_now_mono - _wait_start_mono ))s — monitor pre-READY: failover protection NOT yet active (start extending honestly while startup evidence holds)"
                fi
            fi
            # v0.7 (Block 5.2, B1/§2.2): pre-READY LIVE EXTENSION — replaces any static start-
            # timeout guess (the reboot brick: a replay longer than a guess fences a healthy
            # validator mid-replay). Extend ONLY on POSITIVE evidence that the validator is up
            # and in startup/replay: process alive (_validator_pid) AND the admin socket
            # answering start-progress (_startup_phase_evidence — the FENCE's own probe, twin
            # copy, so daemon and fence share ONE evidence definition). A wedged/GONE validator
            # sends NOTHING → PID 1 times the start out → `failed` → OnFailure → the fence's
            # §2.2 third branch handles it. That is the design, not an oversight.
            #
            # [Block 5.2 part D — the third-branch dispatch loop, ANALYZED] The fence's third
            # branch (identity unreadable + startup evidence) restarts this monitor and exits
            # 0; a wedged-identity node could loop fence→monitor→fence, unbounded in COUNT. The
            # damper is THIS gate, because both ends read the SAME probe (byte-identical twin):
            #   (a) evidence HOLDS steadily (genuine startup/replay): every iteration extends →
            #       the start never times out → NO further fence dispatch at all — the loop's
            #       dispatch count stops at the dispatch that started us.
            #   (b) evidence ABSENT steadily (wedged/gone validator — the part-D scenario): we
            #       stop extending → the start times out within one extension deadline (≤ 60 s
            #       after the LAST EXTEND sent; when NO extend was ever sent this start, the
            #       bound is the unit's TimeoutStartSec instead — pinned 90 s in the monitor
            #       skel, = the systemd default)
            #       → `failed` → OnFailure → the fence probes the SAME evidence, finds none →
            #       its STOP path (fenced-stopped → the next start parks in HOLD). TERMINATES
            #       on the second dispatch — driven as a two-dispatch test case.
            #   (c) evidence FLAPPING across dispatches: each loop iteration costs a full
            #       no-evidence extension deadline (≥ 60 s) plus a fence pass, and pages on
            #       both ends — RATE-BOUNDED and LOUD, never stops the validator by itself,
            #       and settles into (a) or (b) the moment the flap does. Deliberately NO
            #       counter for (c): a counter that force-stops on a flap would stop a
            #       validator on AMBIGUOUS evidence — the wrong direction. Named residual.
            # 2>/dev/null on the call: an older seam (test_baseline_persistence P-e) sources
            # this region bare, where the helper is undefined — command-not-found must stay
            # silent there (the helper's real output goes through log_*, never stderr).
            _watchdog_extend_if_starting 2>/dev/null
            sleep 5
        fi
    done
    [[ "$_running" != "true" ]] && exit 0

    _watchdog_ready   # v0.7 (Block 5.2, B1/§2.2): READY=1 strictly after the FIRST successful identity read — pre-READY the watchdog stays unarmed; no-op outside the unit

    echo ""
    echo "  Node:              $NODE_NAME"
    echo "  Role:              STANDBY (monitoring spare)"
    if [[ "$AG_ARMED_TAKE" == "true" ]]; then
        echo "  Mode:              ALPENGLOW, ARMED — this spare WILL take the staked identity by itself (cold take, ${_AG_COLD_FLAG}) when every gate says take and the readiness margin holds"
    else
        echo "  Mode:              ALPENGLOW — this node NEVER takes the staked identity itself: a take every gate approves is WITHHELD and paged (docs/SAFETY.md, Alpenglow)"
    fi
    echo "  Staked:            $STAKED_PUBKEY"
    echo "  Unstaked:          $UNSTAKED_PUBKEY"
    echo "  Current:           $CURRENT_IDENTITY"
    echo "  Vote pubkey:       $VOTE_PUBKEY"
    echo "  ─── Three-Tier RPC ───"
    echo "  Tier 1 (LOCAL):    $LOCAL_RPC (own health, every ${CHECK_INTERVAL}s / turbo: ${TURBO_INTERVAL}s)"
    echo "  Tier 2 (ALCHEMY):  ${TIER2_RPC:0:55}..."
    echo "  Tier 3 (PUBLIC):   $TIER3_RPC"
    echo "  ─── Thresholds ───"
    echo "  Delinq window:     ${DELINQUENCY_WINDOW_THRESHOLD}/${DELINQUENCY_WINDOW_SIZE} (trigger/window)"
    echo "  Takeover delay:    ${TAKEOVER_DELAY}s (role ${_xnode_role:-STANDBY}; must be >= ${_xnode_need:-$(( EXPECTED_PRIMARY_SELF_FENCE_SECS + SELF_FENCE_MARGIN_SECS ))}s — ${_xnode_reason:-PRIMARY self-fence + margin})"   # v0.6.9 (B2): role-aware floor (set by enforce_crossnode_timing_safety above)
    # v0.7 (Block 6.3.1 D5; fix round 1, R7): the displayed max states the REAL threshold — this node's own
    # health-check distance (getHealth ok within it; every 'behind' report exceeds it and fails Tier-1)
    if [[ -n "$_lhmb_node_distance" ]]; then
        echo "  Health max behind: ${_lhmb_node_distance} slots (this node's own --health-check-slot-distance: getHealth ok within it; every 'behind' report fails — LOCAL_HEALTH_MAX_BEHIND=${_lhmb_configured:-${LOCAL_HEALTH_MAX_BEHIND}} enters no decision)"
    else
        echo "  Health max behind: this node's own health-check distance (not on its command line — agave's default is 128): getHealth ok within it; every 'behind' report fails — LOCAL_HEALTH_MAX_BEHIND=${_lhmb_configured:-${LOCAL_HEALTH_MAX_BEHIND}} enters no decision"
    fi
    echo "  Gossip verify:     $GOSSIP_VERIFY (advisory only — logs/corroborates, never blocks)"
    if [[ "$WITNESS_FASTPATH" == "true" ]]; then
        local _fp_state="ARMED"
        { [[ -z "$PRIMARY_UNSTAKED_PUBKEY" ]] || [[ "$FASTPATH_PEER_RECOVERY_MANUAL" != "true" ]] || [[ -z "$TIER2_RPC" || -z "$TIER3_RPC" ]]; } && _fp_state="config-incomplete → DISABLED (fail-closed)"
        [[ -n "$_fastpath_disabled" ]] && _fp_state="DISABLED (fail-closed): ${_fastpath_disabled}"
        echo "  Fast-path (A):     ON [$_fp_state] watch='${PRIMARY_UNSTAKED_PUBKEY}' confirm=${FASTPATH_CONFIRM_SAMPLES} stagger-floor=${_fastpath_stagger_floor}s (cfg ${FASTPATH_STAGGER_SECS}s, STANDBY_TAKEOVER_DELAY=${STANDBY_TAKEOVER_DELAY:-unset}) first-spare=${WITNESS_FASTPATH_FIRST_SPARE} manual-recovery=${FASTPATH_PEER_RECOVERY_MANUAL} (skips the timer on a positive flip; gates unchanged)"
    else
        echo "  Fast-path (A):     off (pure v0.6.7 timer behavior)"
    fi
    echo "  Vote-liveness:     $VOTE_LIVENESS_VERIFY (AUTHORITATIVE; ε>${VOTE_LIVENESS_EPSILON} slots / ${VOTE_LIVENESS_MIN_INTERVAL}s)"
    [[ "$VOTE_LIVENESS_VERIFY" != "true" ]] && echo "  ⚠️  UNFENCED TAKEOVER (ALLOW_UNFENCED_TAKEOVER=true) — no split-brain fence (retained path: v0.7 withholds every take; the fence still decides whether the page is sent)"
    # v0.6.9 (H1): Self-fence banner line for the PROMOTED holder, mirroring the primary's (signals
    # armed + hard-stop state) so live-test banners can be checked side-by-side.
    if [[ "$STANDBY_SELF_FENCE" == "true" ]]; then
        echo "  Self-fence:        on (isolation ${SELF_FENCE_ISOLATION_SECS}s; no-answer $([ "$SELF_FENCE_NOANSWER_SECS" -gt 0 ] && echo "${SELF_FENCE_NOANSWER_SECS}s" || echo "off"); vote-lag $([ "$SELF_FENCE_VOTE_LAG_SLOTS" -gt 0 ] && [ "$SELF_FENCE_VOTE_LAG_SECS" -gt 0 ] && echo "${SELF_FENCE_VOTE_LAG_SLOTS}sl/${SELF_FENCE_VOTE_LAG_SECS}s" || echo "off"); getHealth behind > $([ "$SELF_FENCE_MAX_BEHIND" -gt 0 ] && echo "${SELF_FENCE_MAX_BEHIND}" || echo "off"); hard-stop ${SELF_FENCE_HARD_STOP}; re-take lockout ${SELF_FENCE_RETAKE_COOLDOWN}s)"
    else
        echo "  Self-fence:        off (promoted holder holds UNFENCED — pre-v0.6.9 behavior)"
    fi
    echo "  Give-back:         $GIVE_BACK_MODE"
    echo "  DRY RUN:           $DRY_RUN"
    echo ""

    [[ "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]] && echo "  ⚠️  WARNING: STANDBY running STAKED! Should be UNSTAKED." && echo ""
    [[ "$DRY_RUN" == "true" ]] && echo "  ⚠️  DRY RUN — no switches" && echo ""

    echo "============================================="

    log_info "STANDBY started. Identity: $CURRENT_IDENTITY"
    if [[ "$DRY_RUN" == "true" ]]; then
        alert_info "🚀 STANDBY v${FO_VERSION} started [DRY_RUN]. <code>${CURRENT_IDENTITY:0:8}...</code>"
    else
        if [[ "$AG_ARMED_TAKE" == "true" ]]; then
            log_warn "⚠️  ⚠️  ⚠️  LIVE MODE — STANDBY will perform a real takeover  ⚠️  ⚠️  ⚠️"
        else
            log_warn "⚠️  ⚠️  ⚠️  LIVE MODE — STANDBY will demote itself if it holds the staked identity; it never takes (not armed)  ⚠️  ⚠️  ⚠️"
        fi
        alert_info "🚀 STANDBY v${FO_VERSION} started [LIVE]. <code>${CURRENT_IDENTITY:0:8}...</code>"
    fi
    [[ $STARTUP_GRACE -gt 0 ]] && { log_info "Grace: ${STARTUP_GRACE}s"; _watchdog_sleep "$STARTUP_GRACE"; }   # v0.7 (Block 5.2): grace chunked under the armed unit (plain sleep otherwise)
}

display_status() {
    [[ ! -t 1 ]] && return
    local l
    [[ "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]] && l="ACTIVE*" || l="STANDBY"
    printf "\r[%s] %s | Chk:%d T1:%d T2:%d T3:%d Takes:%d | %s   " \
        "$l" "${CURRENT_IDENTITY:0:8}..." \
        "$STAT_CHECKS" "$STAT_TIER1_HEALTH" "$STAT_TIER2_CHECKS" "$STAT_TIER3_CHECKS" \
        "$STAT_TAKEOVERS" "$1"
}

# ========================= MAIN LOOP =========================================

startup_checks

# v0.7 (pre-Block-4, №9): tripwire visibility — say at startup whether the gate probe is armed.
if [[ "${ALPENGLOW_GATE_CHECK_HOURS:-0}" =~ ^[0-9]+$ && $((10#$ALPENGLOW_GATE_CHECK_HOURS)) -gt 0 ]]; then
    log_info "[alpenglow] tripwire armed: probing the feature gate every ${ALPENGLOW_GATE_CHECK_HOURS}h"
else
    log_info "[alpenglow] tripwire DISABLED (ALPENGLOW_GATE_CHECK_HOURS=0)"
fi
log_info "[version] minimum validator version ${MIN_VALIDATOR_VERSION} (read from LOCAL_RPC getVersion once the validator answers; the AG page reads it fresh)"
log_info "[vat] vote-set admission of ${VOTE_PUBKEY:-<no VOTE_PUBKEY>} is read from LOCAL_RPC at finalized: on the first cycle after an epoch change, at most every 10 min while not admitted or unknown, and right before a vote-based demote"

while $_running; do
    STAT_CHECKS=$((STAT_CHECKS + 1))
    rotate_log
    heartbeat_ping   # v0.6.4: external watchdog ping — top of loop, before any `continue`
    _rpc_watch_check   # v0.8: do TIER2 and TIER3 still answer? Every RPC_WATCH_SECS while unstaked with no episode open; it only pages; top of loop, NEVER inside a take path
    _alpenglow_gate_check   # v0.7 (pre-Block-4, №9): read-only Alpenglow gate probe — self-gates on cadence; top of loop, NEVER inside a takeover/recovery/verdict path (act-then-alert untouched: this network read is nowhere near a mutation)
    _version_startup_check   # v0.7 (AG-1.5): ONE startup page when the validator is below MIN_VALIDATOR_VERSION or its version stays unreadable; self-gates (60 s retries until decided); top of loop, NEVER inside a take path
    _vat_cycle   # v0.7 (AG-1.4): VAT admission of the vote account, read on its own schedule (epoch change / every 10 min while not admitted) - NOT every cycle; top of loop, NEVER inside a take path
    _fence_rot_check   # v0.7 (Block 5.4, §2.1-rev2.1 №2): armed holder-side fence re-verification — self-gates on _watchdog_active + cadence; bounded property reads + paging only, EXCEPT the grace-expiry graceful demote, which reuses the existing demote path (safety action first — act-then-alert holds inside it)

    CURRENT_IDENTITY=$(get_local_identity 2>/dev/null) || true
    _watchdog_pet   # §5 per-op pet (Block 5.2): bounded op completed — no-op outside the armed unit
    if [[ -z "$CURRENT_IDENTITY" ]]; then
        now_ts=$(date +%s)
        if [[ $(( now_ts - _last_unreachable_alert )) -ge $ALERT_THROTTLE ]]; then
            # v0.6.9 (H1): if the last-known identity was STAKED (we are the promoted holder), the
            # validator is fully wedged (admin RPC down too) so the self-fence demote cannot run — a
            # spare may confirm delinquency + frozen liveness and take over → double-sign on heal.
            # Page URGENT, not warn (ported from the primary's F1 sub-item). FAILURE DIRECTION: page.
            if [[ -n "$STAKED_PUBKEY" && "$_last_known_identity" == "$STAKED_PUBKEY" ]]; then
                log_warn "Local validator unreachable while STAKED (promoted holder) — sending URGENT alert"
                alert "STANDBY holds staked + local validator unreachable — the daemon cannot self-fence/demote; in Alpenglow mode no spare takes the identity by itself unless it is armed (AG_ARMED_TAKE=true), so by default it stays on this node until an operator moves it. Intervene (stop the validator; move the identity only by the warm swap, docs/SAFETY.md)." "$STAKED_PUBKEY" "STANDBY UNREACHABLE WHILE STAKED 🚨"
            else
                log_warn "Local validator unreachable — sending alert"
                alert_warn "⚠️ STANDBY local validator unreachable! Cannot monitor — a failure of the holder will not be seen or paged."
            fi
            _last_unreachable_alert=$now_ts
        else
            log_warn "Local validator unreachable"
        fi
        display_status "NO LOCAL"
        _watchdog_pet   # §5 end-of-cycle pet (Block 5.2): the cycle's last op returned — no-op outside the armed unit
        _watchdog_sleep "$CHECK_INTERVAL"   # FF-B3 (fix round): chunked under the armed unit — ANY legal interval is safe (plain sleep un-armed)
        continue
    fi
    _last_unreachable_alert=0

    # v0.7 (Block 5.2, §2.2): the FIRST CLEAN CYCLE (identity readable again) clears the
    # fence's fenced-demoted marker — this hunk owns only the marker's LIFECYCLE; the
    # demoted-holder monitoring itself is the existing branch logic below, unchanged.
    if [[ ${_fence_demoted_pending:-0} -eq 1 ]]; then
        rm -f "$FENCE_MARKER_DIR/fenced-demoted" 2>/dev/null
        _fence_demoted_pending=0
        log_info "[fence-marker] fenced-demoted cleared on the first clean cycle (§2.2 contract)"
    fi
    _last_known_identity="$CURRENT_IDENTITY"   # v0.6.9 (H1): remembered for the staked-unreachable URGENT page above
    # Staked or not, in quiet cycles too. Here, after the identity read: the save records the role, and a cycle that cannot read it saves nothing.
    _selffence_lockout_expire   # [lockout: every cycle]
    flush_pending_alerts   # v0.6.1 (N3): retry any alert that failed to send earlier

    # Recovery from an UNKNOWN-identity episode (paged below): announce once, re-arm the episode.
    if [[ $_unknown_identity_since -gt 0 && ( "$CURRENT_IDENTITY" == "$UNSTAKED_PUBKEY" || "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ) ]]; then
        alert_info "✅ Identity classified again after $(( $(date +%s) - _unknown_identity_since ))s UNKNOWN — protection active"
        _unknown_identity_since=0; _last_unknown_alert=0
    fi
    if [[ "$CURRENT_IDENTITY" == "$UNSTAKED_PUBKEY" ]]; then
        # ======== UNSTAKED (normal): 3-tier monitoring for takeover ========

        _g2_step   # v0.7 (Block 6.2): the verified-demote (G2) per-cycle state-machine advance — self-gates on armed+spare+registered; at most ONE bounded read-batch, never a wait (the loop keeps its cadence). Inside the UNSTAKED branch by design: a promoted holder must not keep polling a stale episode. Zero events on every un-armed/unconfigured host (census-asserted in test_g2_provider).

        # --- Tier 1: Am I healthy enough to take over? ---
        if ! tier1_check_local_health; then
            # Our node isn't ready — alert with throttle
            now_ts=$(date +%s)
            if [[ $(( now_ts - _last_behind_alert )) -ge $ALERT_THROTTLE ]]; then
                alert_warn "⚠️ STANDBY node too far behind or unhealthy! It is not ready to judge a holder failure (Tier-1 gate) — a failure would not be paged."
                _last_behind_alert=$now_ts
            fi
            display_status "T1:BEHIND"
            _watchdog_pet   # §5 end-of-cycle pet (Block 5.2): the cycle's last op returned — no-op outside the armed unit
            _watchdog_sleep "$CHECK_INTERVAL"   # FF-B3 (fix round): chunked under the armed unit (plain sleep un-armed)
            continue
        fi
        _last_behind_alert=0

        # v0.7 (Block 6.3.1, D4): ONE own-head sample per take-path cycle of an OPEN episode (LOCAL getSlot
        # {confirmed} + its pet — [own-view] _own_head_sample): the baseline the veto's "advancing NOW"
        # check (b) and watchdog-elapsed's rate layer (e) read. Here, after Tier-1 and before _elapsed_step,
        # so the provider sees this cycle's sample. No episode → no read (zero change on a quiet spare).
        [[ ${FIRST_DELINQUENT_TIME:-0} -gt 0 ]] && _own_head_sample

        _elapsed_step   # v0.7 (Block 6.3): the watchdog-elapsed per-cycle evaluation — self-gates on armed+spare+registered+open incident; zero network reads below its floor and while a minted verdict stands, at most one paced evaluation per cycle. AFTER the Tier-1 gate by design: its independent head IS this spare's own bank, and a cycle whose bank failed its own health check has no head to offer (the provider's two-sided head compare still refuses a bank that getHealth passes but that lags a live view — D0 R2). Zero events on every un-armed/unpaired host (census-asserted in test_elapsed_provider).

        # --- LOCAL: Is staked identity delinquent? (FREE, every cycle) ---
        local_check_delinquency
        local_result=$?

        if [[ $local_result -eq 0 ]]; then
            # DELINQUENT detected by LOCAL RPC
            STAT_DELINQUENT_SEEN=$((STAT_DELINQUENT_SEEN + 1))
            window_push 1
            [[ $FIRST_DELINQUENT_TIME -eq 0 ]] && FIRST_DELINQUENT_TIME=$(mono_now)   # v0.7 (Block 3): SAFETY clock (N3 anchor input)
            _own_bank_note "${_lcd_holder_lv:-}"   # v0.7 (Block 6.3.1, D2 iii): the episode's own-bank maximum of the holder's lastVote (the veto compares the confirmed view against it)

            # Enter turbo mode on first delinquent
            if [[ "$_turbo_mode" != "true" ]]; then
                _turbo_mode=true
                _current_interval=$TURBO_INTERVAL
                log_info "⚡ TURBO MODE: check interval ${CHECK_INTERVAL}s → ${TURBO_INTERVAL}s"
            fi

            now=$(mono_now)   # v0.7 (Block 3): display elapsed, but it reads the MONO stamp — same clock or the number is garbage
            elapsed_since_first=$(( now - FIRST_DELINQUENT_TIME ))
            w_count=$(window_count)
            w_total=${#_delinq_window}

            log_warn "LOCAL: Delinquent! (window: ${w_count}/${w_total}, need: ${DELINQUENCY_WINDOW_THRESHOLD}/${DELINQUENCY_WINDOW_SIZE} | ${elapsed_since_first}s/${TAKEOVER_DELAY}s)"

            # When window triggered → attempt takeover (external confirmation + gossip + take)
            if window_triggered; then
                attempt_takeover
            fi

            display_status "DELINQ ${w_count}/${DELINQUENCY_WINDOW_SIZE}"

        elif [[ $local_result -eq 1 ]]; then
            # NOT delinquent
            # v0.7 (Block 6.3.1, D2): inside an OPEN episode a LOCAL not-delinquent answer WITH A POSITIVE BASIS
            # is holder-voting evidence from the one stream no TIER2/TIER3 intermediary can splice — it restarts
            # the takeover countdown (attempt_takeover's fourth anchor input) and watchdog-elapsed's silence
            # ([elapsed-provider]); the stamp is taken after the own-bank read returned. Fix round 1 (R2 — the
            # panel's AV-2): ONLY a positive basis stamps (local_check_delinquency's _lcd_positive: the holder in
            # agave's `current` list at MAX_DELINQUENT_SLOTS=0, or within the threshold of a CANONICAL reference
            # above 0). A return 1 whose latency test was SKIPPED — a failed or non-canonical reference, the
            # holder absent — still pushes 0 into the window (the R2 rule, as on the 6.3 build) but stamps
            # nothing and says so (MEASURED on the 6.3.1 build: one failed reference at t40, MAX_DELINQUENT_SLOTS
            # =15, was stamped as "holder voting" and moved a dead holder's take t80 → t100, silently). A
            # lastVote ADVANCE stamps inside _own_bank_note whatever the verdict (R1). AVAILABILITY COST, named:
            # the sliding window tolerates a FLICKERING own bank; with this stamp every positive not-delinquent
            # answer restarts the countdown, so a real failure behind a bank that flickers more often than once
            # per TAKEOVER_DELAY is never taken over — it starves LOUDLY (the starvation page), measured both
            # presets in test_own_view (2d). Outside an episode it stamps nothing.
            if [[ ${FIRST_DELINQUENT_TIME:-0} -gt 0 ]]; then
                _own_bank_note "${_lcd_holder_lv:-}"
                if [[ -n "${_lcd_positive:-}" ]]; then
                    _own_bank_active_time=$(mono_now)
                    log_warn "[own-bank] the holder reads NOT delinquent in this spare's own bank inside an open episode (lastVote ${_lcd_holder_lv:-unknown}; ${_lcd_positive}) — holder-voting evidence: the takeover countdown and watchdog-elapsed's silence restart here (D2)"
                else
                    log_warn "[own-bank] a not-delinquent own-bank answer with NO positive basis inside an open episode — ${_lcd_noev:-no basis} — NOT holder-voting evidence: no D2 stamp (the window records it as not-delinquent, the R2 rule)"
                fi
            fi
            window_push 0
            if window_mostly_clear; then
                [[ $FIRST_DELINQUENT_TIME -gt 0 ]] && alert_info "✅ STANDBY delinquency cleared (window mostly clear)"
                _starvation_note_close "delinquency cleared"   # v0.7 (B3 s4 rework): BEFORE the inline resets (this branch does not call window_reset)
                FIRST_DELINQUENT_TIME=0; _takeover_alert_sent=""
                LAST_LIVENESS_ACTIVE_TIME=0   # v0.6.7 (N3): reset with FIRST_DELINQUENT_TIME — fresh episode
                _fastpath_absent_seen=0; _fastpath_confirm=0   # v0.6.8 (S2): end the fast-path episode too, so the A2 absent→present transition cannot latch across the organic delinquency-clear into the next episode
                _prewarm_reset   # v0.7 (Block 5.2, №8): episode over without a take — the hygiene half
                _gossip_prefetched=false; _gossip_result=""
                _last_confirm_attempt=0   # v0.6.1 (F2): fresh episode starts un-throttled
                _liveness_first_vote=""; _liveness_first_tip=""; _liveness_first_ts=0; _liveness_first_provider=""   # v0.6.2 (C1) / v0.6.3 (Block 1) / v0.7 (B3 s2): drop stale sample + tip + provider pin
                _last_blind_end=0   # v0.7 (B3 s4): episode over — drop the blind anchor with the episode
                _liveness_obs_since=0; _ep_blind_cycles=0; _ep_provider_flips=0; _ep_floor_holds=0   # v0.7 (B3 s4 rework): observed span + episode diagnostics end with the episode
                _own_view_reset   # v0.7 (Block 6.3.1, D2/D4): this branch closes the episode without window_reset — the own-view state ends here too (N-is-all)
                if [[ "$_turbo_mode" == "true" ]]; then
                    _turbo_mode=false
                    _current_interval=$CHECK_INTERVAL
                    log_info "⚡ TURBO OFF: check interval → ${CHECK_INTERVAL}s"
                fi
            fi
            display_status "OK"

        else
            # LOCAL RPC can't determine — don't push anything, just warn
            log_warn "LOCAL getVoteAccounts unreachable — skipping delinquency check"
            display_status "LOCAL ERR"
        fi

    elif [[ "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]]; then
        # ======== STAKED (took over): self-fence, then hold or give back ========

        # v0.7 (Block 6.2 panel fix round, L3-N1): close any G2 episode the moment this spare sees
        # ITSELF staked — window_reset's episode semantics, mirrored. Pure in-memory reset, zero
        # I/O, so the self-fence below is still the first thing that ACTS. Why, and why the
        # resumed hold was not unsound: [g2-provider] region comment, "EPISODE VS THE SPARE'S OWN
        # STAKED TENURE".
        _g2_reset "spare is STAKED — episode closed (an attempt must never span our own staked tenure)"
        _elapsed_reset "spare is STAKED — episode closed (a silence verdict must never span our own staked tenure)"   # v0.7 (Block 6.3): the same close for the watchdog-elapsed verdict — pure in-memory, zero I/O
        _own_view_reset   # v0.7 (Block 6.3.1, D2/D4): the staked-tenure close for the own-view episode state too — pure in-memory, zero I/O

        # v0.6.9 (H1): PROMOTED-holder self-fence — the primary's isolation checks (frozen confirmed
        # slot / silent LOCAL RPC / N6 own-vote-lag / getHealth), LOCAL signals only, demote =
        # give_back_identity + re-take lockout. Checked FIRST so isolation is acted on promptly; on a
        # fire the loop continues (next cycle takes the UNSTAKED branch — where the lockout gates
        # attempt_takeover).
        if [[ "$STANDBY_SELF_FENCE" == "true" ]]; then
            if check_self_fence_isolation; then
                display_status "SELF-FENCED"
                _watchdog_pet   # §5 end-of-cycle pet (Block 5.2): the cycle's last op returned — no-op outside the armed unit
                _watchdog_sleep "$_current_interval"; continue   # FF-B3 (fix round): chunked under the armed unit (plain sleep un-armed)
            fi
        fi

        # v0.6.9 (M5): collision detector — DETECTION-ONLY page when gossip shows the staked pubkey at
        # a non-self endpoint while we hold it. Never demotes; self-throttled to COLLISION_CHECK_INTERVAL.
        check_identity_collision || true

        if [[ "$GIVE_BACK_MODE" == "manual" ]]; then
            if [[ $(( $(date +%s) - _last_status_log )) -ge 60 ]]; then
                log_info "STAKED (took over). manual mode — hold (self-fence $([[ "$STANDBY_SELF_FENCE" == "true" ]] && echo armed || echo OFF))"
                _last_status_log=$(date +%s)
            fi
        fi
        display_status "ACTIVE"

    else
        # An identity that is neither this node's UNSTAKED key nor the STAKED key means the ENTIRE
        # protection stack is inert — no takeover logic, no self-fence, no collision detector — while
        # the operator most likely believes this spare is armed. Confirmed in production 2026-08-10:
        # a manual failback briefly brought the validator up on a different unstaked key and the
        # mainnet standby sat dark behind a WARN, during the exact operation where it mattered most.
        # This pages like the emergency it is: immediately on entry, re-paged through ALERT_THROTTLE
        # while it persists, with a recovery notice when the identity classifies again (above).
        now_unk=$(date +%s)
        if [[ $_unknown_identity_since -eq 0 ]]; then
            _unknown_identity_since=$now_unk
            _last_unknown_alert=$now_unk
            alert "UNKNOWN IDENTITY — this node's failover protection is INERT (no takeover, no self-fence) until the identity matches its configured keys" "$CURRENT_IDENTITY" "🚨 PROTECTION OFFLINE"
        elif [[ $(( now_unk - _last_unknown_alert )) -ge $ALERT_THROTTLE ]]; then
            _last_unknown_alert=$now_unk
            alert "UNKNOWN IDENTITY persists ($(( (now_unk - _unknown_identity_since) / 60 ))m) — failover protection still INERT" "$CURRENT_IDENTITY" "🚨 PROTECTION OFFLINE"
        else
            log_warn "Unknown identity: $CURRENT_IDENTITY (protection inert — paged)"
        fi
        display_status "UNKNOWN"
    fi

    # --- Heartbeat: periodic status summary ---
    now_hb=$(date +%s)
    if [[ $(( now_hb - _last_heartbeat )) -ge $HEARTBEAT_INTERVAL ]]; then
        id_label="STANDBY"
        [[ "$CURRENT_IDENTITY" == "$STAKED_PUBKEY" ]] && id_label="ACTIVE*"

        log_info "♥ Heartbeat: ${id_label} | Checks: $STAT_CHECKS | LOCAL delinq: $STAT_LOCAL_DELINQ | Delinq seen: $STAT_DELINQUENT_SEEN | Takeovers: $STAT_TAKEOVERS | T2: $STAT_TIER2_CHECKS | T3: $STAT_TIER3_CHECKS | Window: [${_delinq_window:-empty}]"
        _proof_status_line   # v0.7 (Block 6.1, §2.7 (b)): the standing unpaired line — rides the v0.6.4 status-log cadence (this ♥ Heartbeat block, every HEARTBEAT_INTERVAL), same wording every interval; armed+spare+unpaired only — structurally inert on every host today
        _alpenglow_status_line   # v0.7 (AG-1.1): the tripwire's standing status line on the same heartbeat cadence (active since slot N via T2 | AG mode ON)
        _last_heartbeat=$now_hb
    fi

    save_state   # v0.6.9 (H3): persist the self-fence baseline + lockout every cycle (plain overwrite) so a monitor restart mid-stall inherits the clock

    # Adaptive sleep: turbo=1s, normal=CHECK_INTERVAL
    _watchdog_pet   # §5 end-of-cycle pet (Block 5.2): the cycle's last op returned — no-op outside the armed unit
    _watchdog_sleep "$_current_interval"   # FF-B3 (fix round): chunked under the armed unit — ANY legal interval is safe (plain sleep un-armed)
done

# v0.7 (Block 6.3 fix round, M5 — INT-4): an ABORTED main loop must not exit 0. The only shutdown
# path sets _running=false inside cleanup (the SIGTERM/SIGINT/SIGHUP trap), which exits 0 itself —
# so arriving here with _running still true means the loop ended WITHOUT a shutdown request: a bash
# expansion error (an arithmetic error on a non-canonical number is the measured case) discards the
# whole top-level `while`. Exit NON-ZERO so the ARMED unit (Restart=no; OnFailure fires only on
# `failed`) reaches `failed` → OnFailure (the fence on a holder, the page on a spare) instead of
# sitting dead and unfenced as `inactive`; the shipped v0.6.x unit (Restart=always) restarts it
# either way. A SIGTERM shutdown is unchanged: cleanup exits 0 before this line is ever reached.
if [[ "$_running" == "true" ]]; then
    log_error "Main loop ABORTED without a shutdown request (a bash expansion error discards the whole loop) — exiting 1 so the unit reaches 'failed': armed → OnFailure dispatches; v0.6.x (Restart=always) → restarted"
    exit 1
fi
log_info "Main loop exited."
