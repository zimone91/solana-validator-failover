# Safety model

> **v0.7 — Alpenglow mode.** By default FO never takes the staked identity automatically; it detects and pages. A standby takes it only when you arm it (`AG_ARMED_TAKE=true`: [Armed cold take](#armed-cold-take-opt-in-rc1)).
> Read [Alpenglow mode](#alpenglow-mode-v07) first: the take-side sections below describe the *retained* take path and the gates that decide when a page is sent (or, armed, when the take is made).

## Prime directive

**Never let two nodes hold and vote the same staked identity at the same time (double-sign).**

Every decision in this system is designed to fail toward *unstaked / stop / page the operator* rather
than toward two nodes voting. Availability loss (a brief voting gap) is always preferred over a
double-sign.

## Alpenglow mode (v0.7)

**AG mode is always on in v0.7.** By default FO never takes the staked identity automatically: not the standby's take, not the primary's `RECOVERY_MODE=rpc` re-take, and not
the pre-warm that registers the staked voter ahead of a take. The one opt-in is the standby's *armed cold take* (`AG_ARMED_TAKE=true`, [below](#armed-cold-take-opt-in-rc1)); the primary never takes, armed or not.
No environment knob, state file or RPC answer turns AG mode off in a shipped script — `_ag_mode` answers "on" unconditionally; the startup tripwire only *reports* the Alpenglow feature gate — and CI pins that.

**Why.** Alpenglow replaces TowerBFT with votor and a vote-history file. The feature gate (`A1pengvuM6JEcyNuTnMqepBKhwHE3N6PmUrdATGawhJS`) was read active on all
three public clusters on 2026-11-01 (testnet from slot 444,620,256, devnet 504,144,000, mainnet 459,648,000), so the take path described below runs on none of them.
Under Alpenglow, a plain `set-identity` of the staked key on a spare that lacks the old holder's *current* vote-history file is a *cold swap*: votor never votes at or
below its floor — the larger of the history's root and the node's own bank root — and never on a slot already in the loaded history, so a spare with an absent or
stale history conflicts with the old holder's votes whenever the old holder voted on a slot above the spare's bank root at the moment of `set-identity`, or votes again
afterwards. FO cannot see that from outside (the on-chain `lastVote` is written by leaders and is only a lower bound of the real last vote). Whether a cold swap is
acceptable is an operator decision; FO does not make it.

**What FO does.**

- It monitors and detects as before: local delinquency, the external confirmation, the vote-liveness fence and the spare's own view.
- The holder's self-fence is unchanged: a frozen slot, a silent local RPC, its own votes not landing (N6) or a `getHealth` "behind" count over `SELF_FENCE_MAX_BEHIND`
  demote it to its own unstaked identity. A `getHealth` answer of *Unknown* — agave answers Unknown while votor has seen no finalized slot — is named in the log and demotes
  nothing. A *vote-based* demote (N6, the latency and delinquency triggers) first reads whether the vote account is in the epoch's vote set (below) and is withheld, with a
  page, while it is not; the partition triggers never wait for that read's verdict.
- When every gate of a take says "take now", an unarmed spare (the default) sends **one page per episode** — `TAKEOVER WITHHELD — Alpenglow mode 🚨` (an armed spare sends it only while the readiness margin holds the take); the primary's `RECOVERY_MODE=rpc`
  twin is `RECOVERY WITHHELD — Alpenglow mode 🚨` — and repeats it at most once per `ALERT_THROTTLE` while the episode lasts; between pages a decision point is a log line. The page
  carries what the operator needs: the take path's reason; the holder's silence since the episode's first liveness sample (its last vote and the cluster tip at that read, and
  the provider); this node's finalized slot and `getHealth` class; its validator version against the minimum; the VAT admission; the state of the vote-history file; and
  the operator path, the warm swap below. A field that cannot be read says so in its own word and the page still goes out: `unavailable (<why>)` for the finalized slot and the vote account,
  `unreadable (<why>)` for `getHealth`, `not ready (the version is unreadable …)` for the version, `unknown (<why>)` for the VAT admission. A gate that holds
  (a voting veto, an aborting re-check, the delay) sends no Alpenglow page.
- `PREWARM_VOTER_ADD=true` is inert and `RECOVERY_MODE=rpc` cannot re-take; each says so once at startup.

**What FO does not do.** By default it does not take, re-take or pre-warm (armed, the standby takes - cold - and still never re-takes on the primary or pre-warms). It does not delete, move, copy, truncate or rewrite a vote-history file or a tower file — a census of
the shipped scripts by bash's own parse (`tests/test_tower_handling.sh`) pins that — and it names agave's flag that switches the vote-history requirement off in exactly one shipped place, the standby's armed cold take, which CI pins.

The daemons never touch a vote-history file. The one exception in this repository is the optional `systemd/fd-holder-vh-boot` helper for a
Firedancer node ([FD-HOLDER.md](FD-HOLDER.md#two-optional-helpers)): no script installs it, and it renames only the unstaked key's own
history file.

**The retained take path, unreachable in v0.7.** The code that takes the staked identity the TowerBFT way (identity first, then the voter: the standby's `take_staked_identity`, the primary's `switch_to_staked`,
`_prewarm_voter_add`) stays, behind the Alpenglow stop, as the base for a later release; only the tests reach it, by shadowing `_ag_mode` and the standby's `_ag_take_allowed`. What an armed standby runs is not that path but the cold take (voter first, the vote-history requirement switched off), below. The rest of this document —
the cross-node invariant, the spare's own view, verified-demote, the timing tables — describes the gates that decide *when a page is sent* in v0.7, and the take that used to
follow them. Where a figure belongs to the take path it was measured under TowerBFT; *Slot time under Alpenglow* below sorts the figures. The physical model of the spare's own
node in *The spare's own view* — its `processed` bank is the tower's last votable bank, and freezes within about 8 votes on a minority fork — is TowerBFT's as well: under
Alpenglow `processed` is not a tower's vote bank, and that model is not re-derived in this release.

**The vote-history file and the warm swap.** `vote_history-<staked pubkey>.bin`, in the ledger directory, is Alpenglow's record of the slots the identity has voted on. FO classifies it
(absent; present with its mtime, size and sha256; present but older than the episode; unavailable) in the Alpenglow page, and logs its class and sha256 after a confirmed demote. The swap
is the operator's, and it is a *warm swap*:

1. the old holder is demoted to its own unstaked identity first (`authorized-voter remove-all`, then `set-identity` of its unstaked keypair);
2. the vote-history file's sha256 is read twice on the old holder and is equal both times (the file has stopped changing);
3. the file is copied to the new holder's ledger directory and its sha256 is checked there;
4. on the new holder, `authorized-voter add` of the staked keypair, then `set-identity` of the staked keypair — in that order, with no extra flags.

A vote-history file is never deleted. A cold take — without the old holder's current file — is made by an operator who knows the old node is down and will not vote again, following
agave's own documentation; FO makes it only on a standby you armed ([Armed cold take](#armed-cold-take-opt-in-rc1)), when its two conditions hold.

**VAT admission.** Under Alpenglow a vote account counts only if it is in the epoch's validator-admission-ticket (VAT) set: built when the epoch before is entered, from the accounts
with a BLS key, stake at that moment, and a balance of at least rent plus one epoch's VAT (less pending delegator rewards when block revenue sharing is on), cut to the top 2,000 by stake.
`getVoteAccounts` reports membership as `epochVoteAccount`. A staked account outside the set shows `activatedStake > 0` and `epochVoteAccount: false`: its votes are not counted, it looks
like a dead holder — and a demote or a take would change nothing. FO reads the flag from the node's own RPC, with `keepUnstakedDelinquents` (a filtered answer drops zero-stake delinquent
accounts; an absent entry is *unknown*, never "not admitted"), together with the epoch on both sides of the read (a flag read across an epoch boundary stays unknown), on a schedule that
wakes at the earliest moment the epoch can end (5 slots/s, below), and says it in the page; a vote-based demote is withheld, with a page, while the account is not admitted. The page names
the reason class where the node's `getAccountInfo` can show it (the BLS key, pending delegator rewards, the balance); a field the node's answer lacks is stated as a limit, not guessed.

**Named limits of this slice.**

- The VAT read adds up to 3 s (one local `curl -m 3`) before a *vote-based* demote; the N6 holder rows in *The cross-node invariant* moved by it (+3 s and +2 s).
- The "remaining payments" page for a VAT balance running out (the runway) is not implemented: only the lapse itself is read and paged.
- The top-2000 cut is not checked: an account outside the top 2,000 by stake is outside the set whatever its balance, and nothing in the account shows it. The VAT amount the page quotes
  (0.8 SOL per epoch on mainnet's 200 ms row) is a design figure; the row in force is not read.
- The Alpenglow page reads five things from the node's own RPC — the finalized slot, `getHealth`, `getVersion`, the VAT batch and the vote account — each bounded at 3 s (15 s), and hashes
  the vote-history file under `timeout -k 2 10` (12 s more; the hash of a file of a few hundred bytes takes milliseconds, so 12 s is the bound, not the typical time) - so a decision point
  can take up to about 27 s; the page goes out whatever a read answers. The reads run after every gate has said take, and nothing follows them but the page.
- The version minimum is not checked on frankendancer (no comparable field): *not checked (frankendancer)*, no page. The version is what the node's own RPC answers (`getVersion`, `solana-core`),
  never read from the executable.
- A `getHealth` Unknown is named by the holder's self-fence and read as *not ready* by Tier-1, but it does not demote the holder; what stays armed on a holder under Alpenglow is a decision still to be made.
- Under Alpenglow `confirmed` follows the finalized slot (measured on public RPC nodes only), so a cluster-wide finalization stall looks like isolation to the frozen-slot self-fence: every armed
  holder would demote after `SELF_FENCE_ISOLATION_SECS`, and in v0.7 nothing re-takes — the validator stays unstaked until an operator acts.
- The fence script (`failover-fence.sh`) does not report the vote-history class, and has no ledger detection: arm with `LEDGER_PATH` set (the deployment manual, *Arming the fence*).
- The wizard preset for `MAX_DELINQUENT_SLOTS` is 24 from v0.7; an existing env file keeps its value (15 sits close to the tail of Alpenglow's healthy vote lag), and the standby says so once at start - a log line, no page - when the value is 1 to 23.
- Every take-path figure in this document was measured at 2.5 or 3.7 slots/s and is not re-derived for the Alpenglow rate in this release.

### Armed cold take (opt-in, rc1)

**What it is.** `AG_ARMED_TAKE` in the standby's env file defaults to `false`. Only the literal value `true` arms the spare; any other value (`TRUE`, `1`, `yes`, a typo, a trailing space) leaves it unarmed and
the daemon says so once at start. An armed spare takes the staked identity itself - a *cold take*, `set-identity` with an empty vote history - when every gate that sends the `TAKEOVER WITHHELD` page has said "take
now" **and** one more number clears, the readiness margin. The primary never takes, armed or not (`RECOVERY_MODE=rpc` stays withheld); nothing pre-warms; FO never deletes, moves or copies a vote-history file.
Arming is the operator's ceremony: edit the standby's env file, restart, and read the start banner (`Mode: ALPENGLOW, ARMED - this spare WILL take the staked identity by itself ...`) and the
`AG_ARMED_TAKE=true` warning in the log. `DRY_RUN=true` on an armed spare evaluates the margin too and pages `[DRY RUN] WOULD TAKE STAKED (Alpenglow cold take)` instead of taking.

**The two conditions.** A `set-identity` with an empty history starts the new holder's votes at its own root: votor never votes at or below its floor, the larger of the history's root and the node's own bank
root. That conflicts with the old holder only if the old holder voted above that floor at or after the swap. A cold take is therefore safe only when, at the moment of the take, (i) the old holder has
relinquished - it is demoted, or dead and not coming back staked (every restart boots on its unstaked identity) - and (ii) the spare's root is above the old holder's last real vote by a margin. FO measures them:

- **(i)** is what the gate chain already proves for the page: the episode (the sliding window), `TAKEOVER_DELAY`, the external confirmation, the vote-liveness fence (the holder's vote account has not advanced
  across `VOTE_LIVENESS_MIN_SPAN`), the fresh re-check and the spare's own-view veto.
- **(ii)** is one arithmetic gate: `own - holder >= AG_TAKE_MARGIN_SLOTS` (default 200). `own` is the spare's finalized slot - under Alpenglow `finalized` is the root, so one local `getSlot{finalized}` read
  (`curl -m 3`) gives the floor an empty history starts from. `holder` is the last `lastVote` of the holder's vote account that the vote-liveness gate accepted (frozen: a holder that is not voting). A read that
  fails, an answer that is not a canonical integer, a missing baseline or an unusable knob HOLDS the take (fail-closed). A held take sends the usual `TAKEOVER WITHHELD` page, worded `this spare is ARMED, but the
  readiness margin held the take: own finalized <n>, holder lastVote <n>, margin <n> < AG_TAKE_MARGIN_SLOTS=<k>` (or the reason a read failed), and the spare decides again at the next decision point (one per
  `TAKEOVER_COOLDOWN`), when its root has moved on. The polarity is fail-closed by construction: the stop is `if ! _ag_take_allowed`, so a missing definition withholds.

**The margin's derivation.** A partitioned holder keeps casting votes nobody sees until its own self-fence fires: the Internet-lost trigger at about 24 to 34 s since rc2 F22 (an outage that starts just before a check, then five sleeps of the 3 s `CHECK_INTERVAL` and six failed `check_internet` checks of 1.5 to 2.5 s - a FIXED 1.5 s wait for the pings, then a curl fallback of up to 1 s - the sixth demoting before its own sleep: 24 s at the earliest, with a curl that fails at once; 5.5 s a round measured on the testnet pair, so 17 s for the three rounds the default had before F22 and about 33 s for six; not pinned by a test), the frozen-slot
and no-answer triggers at 30 s; add one monitor cycle (3 s) and the demote (1 s): at most 34 s (the Internet-lost demote needs no extra cycle: at its latest it is level with that, within the demote's second, and it is not what the bound rests on: before F22 it sat far below it and the 30 s rungs set it, now it can sit at it and they still do - see *The Internet-lost floor*). At the conservative 5 slots/s that is 170 slots. The on-chain `lastVote` understates the holder's real last vote
by up to about 8 slots, so 170 + 8 = 178, rounded up to **200**. The knob refuses to start below 150.

**The take.** `authorized-voter add` of the staked keypair first - an identity before its voter opens a window in which the node holds the staked identity with no voter (HotSpare / NonVoting; measured on
2026-10-06 and on the testnet pair on 2026-11-02) - then `set-identity` with `--do-not-require-vote-history`. If the voter add fails or times out the take stops there:
`TAKEOVER BLOCKED — authorized-voter add failed`, no `set-identity`, the cooldown stamped; an `already present` answer (the voter is loaded) is accepted. The flag is in agave and Jito-Solana `4.4.0` (`validator/src/commands/set_identity/mod.rs`,
lines 59-64; `set-identity` requires the saved vote history unless it is given, line 27). A vote-history file that IS present gives the same floor as none - agave accepts it silently - so the flag only makes the
cold take explicit. FO reports the file's class (absent; present with its mtime, size and sha256; unavailable) before and after the take and never acts on it. The `TOOK STAKED` page ends `cold take: empty
history, floor = own root <n>; holder lastVote <n>; margin <n> slots; vote history before the take: <class>`.

**The pairing rule and the gap rule.** The gap rule is the holder's half, against the one thing the margin cannot see - a host that was frozen (a VM pause, a live migration, a suspend) and wakes after the spare
took. The monitor stamps the end of every cycle on a monotonic clock; a cycle that starts `HOLDER_GAP_DEMOTE_SECS` (default 30 s; floor 20, or 17 + the longer of `CHECK_INTERVAL` / `TURBO_INTERVAL` when that is more) or more after the last stamp, on a node that holds the staked identity,
demotes it - after the cycle's loop-top reads and the identity read, before `check_internet`, the manual-change detection and the self-fence. A monitor that has just started has no previous cycle and so no gap; an
unstaked node only logs one INFO line; a demote that could not run stays pending and is retried on the next cycle. Failure direction: a false gap (a very long stall of the monitor itself) demotes a healthy
holder - availability, never a second voter. The pairing rule is what makes the two halves meet: the spare's `TAKEOVER_DELAY` must be at least the holder's `HOLDER_GAP_DEMOTE_SECS` + 30 (shipped: 60 >= 30 + 30),
so a freeze shorter than the gap bound ends, and the holder is voting again, well before the spare's earliest take, and a longer one is demoted at the wake. The holder cannot read the spare's env file, so the rule
lives in both env templates and here, and the `facts` job pins the shipped pair; an armed spare REFUSES to start when its `TAKEOVER_DELAY` is below 60 s (the holder's default 30 + 30; `DRY_RUN` is no exception), and a spare that is not armed logs one warning below 60.

**The hung holder's rung (AG-3.8).** A validator that is alive but mute (SIGSTOP, a deadlock) keeps the staked identity, answers nothing and leaves its monitor nothing to demote with: the identity read fails on every
cycle, so the self-fence, which needs that read, never ran. Measured on the testnet pair (S11a, 2026-11-02): the staked validator was stopped with SIGSTOP for 151 s; the daemon logged `Local validator unreachable`
every 11 s and paged `PRIMARY UNREACHABLE WHILE STAKED` once, the hung validator kept the identity and voted again on SIGCONT. The primary now fences it. On a node last seen STAKED, when the identity read has
failed continuously for `HOLDER_UNREACHABLE_STOP_SECS` (default 30 s, floor 20) **and** it is still the same validator process (its pid at the first unreadable cycle) **and** its unit is not starting, stopping or
reloading **and** the LOCAL `getSlot` (`curl -m 5`) is silent **and** one external read of the vote account (`TIER2_RPC`, then `TIER3_RPC`, the same provider both times) shows `lastVote` unchanged for at least
`VOTE_LIVENESS_MIN_INTERVAL` while the cluster tip advanced, the validator is hard-stopped through the self-fence ladder, and `HOLDER HUNG — HARD STOP 🚨` names the three facts and the branch taken. Every doubt is a page,
never a kill - `HOLDER UNREACHABLE — not stopped (<why>)`, throttled by `ALERT_THROTTLE`: an external read that fails, `lastVote` growing or going backwards, a local RPC that answers, a validator that restarted (since
the last readable read, or during the episode) or vanished, a busy unit. A voting validator with a wedged admin socket is left alone (a restart costs minutes of missed votes). `DRY_RUN=true` pages `[DRY RUN] WOULD HARD-STOP the hung validator` once per
`ALERT_THROTTLE` and stops nothing. **The ladder's two branches:** a process in state T (stopped) or D (uninterruptible sleep) cannot handle SIGTERM, so a blocking `systemctl stop` would only wait out its timeout - the
ladder skips it, asks systemd for the stop without waiting (`systemctl stop --no-block`: a requested stop, so `Restart=` does not bring the unit back after the kill), notes the unit's `ActiveState` in the log and goes SIGKILL → verify → re-verify (the fast branch); any other state, and a state that cannot be read from `/proc/<pid>/status`, takes the normal ladder unchanged (`systemctl stop`
first). **Timing** (from the code: the real main loop and the real ladder over a simulated clock, `tests/test_primary_gap_demote.sh` (23); `HOLDER_UNREACHABLE_STOP_SECS=30`): the first failed identity read ends 8 to 11 s after the hang (the read is bounded at 8 s; its cycle starts up to one `CHECK_INTERVAL` after the hang); the unreadable cycles are 11 s apart (the 8 s read + `CHECK_INTERVAL` 3) and the first one also takes the baseline external read of the vote account (about 1 s), so the rung's clock reads 0, 12, 23, 34 s and it acts on the first reading at or after the knob: 30 means the fourth (34 s after the first), a knob of 22 would mean the third (23 s, as would any value from 13 to 23). That cycle spends up to 5 s on the local read (a stopped validator accepts the connection and never answers) and about 1 s on the external one. The fast branch follows at once (`systemctl stop --no-block`, SIGKILL; the request and the state read take milliseconds, counted as zero like the host's other work): the validator is dead 48 to 51 s after the hang (that is the SIGKILL; a validator with a large resident set is gone a few seconds later, and since rc1 F19 the ladder waits for that - polling once per second, up to `HARD_STOP_EXIT_WAIT_SECS` = 15 s - before it calls the stop failed). The normal ladder adds `systemctl stop` (bounded at 15 s, then 5 s of kill grace) before the kill: 50 to 53 s when the stop returns after 2 s, 70 to 73 s when it is wedged for its whole bound (then SIGTERM, 2 s, SIGKILL). The reads are taken at their bounds and the host's own work as zero: every second the external read takes beyond 1 s adds a second. On Frankendancer the identity read is an RPC bounded at 5 s: the clock reads 0, 9, 17, 25, 33 s and the validator is dead 44 to 47 s after the hang (66 to 69 s on a wedged stop). The spare's earliest take, the readiness margin aside (it can only hold a take later), comes 73 s after the holder's last vote at 3.7 slots/s and 79 s at 2.5 (`TAKEOVER_DELAY` 60 from the anchor, plus the gates, at `MAX_DELINQUENT_SLOTS` 15; 104 / 125 s at 0; not re-derived for the Alpenglow rate), pinned by `tests/test_own_view.sh`, check (6-min): the fast branch kills at least about 10 s before it, a wedged TERM ladder lands next to it. In both cases the process is not voting at that moment (the rung's precondition: the external `lastVote` is frozen), and a thaw after the take is closed by agave's duplicate-instance exit (S16: 6.0 s to the decision, 7.9 s to exit). The rung does not make the take safe by itself: it removes the window in which a hung holder, which never demoted, could resume voting the staked identity. **A restarted validator is not a hung one (AG-3.8d).** A crash and a restart - systemd, or the operator - leaves the identity unreadable, the local RPC silent and `lastVote` frozen for minutes while the new process loads its ledger, on the unstaked identity (every node starts on it); stopping it would turn minutes of downtime into a downtime that lasts until an operator starts the unit. The rung tells the two apart by the age of the process. On the first unreadable cycle it reads the start time of the validator process (field 22 of `/proc/<pid>/stat`, over `CLK_TCK`, whole seconds since boot, rounded down: the clock of the daemon's monotonic stamps) and compares it with the time of the last readable identity read, which every readable cycle stamps, whatever the identity and before any manual-change grace. A process that started at or after that read (`>=`: the same second counts) is a restart: one INFO line, `[hung] validator restarted (new process, …) - not hung`, no external read, no local read, no kill, no page, and the rung stays quiet until the identity reads again; a validator that hangs after a restart and a readable read is a fresh episode. A start time that cannot be read, or that lies in the future, is `HOLDER UNREACHABLE — not stopped (cannot tell a hung validator from a restarted one: …)`: no kill on incomplete data - the spare takes by its timer, and a thaw after the take is closed by agave's duplicate-instance exit.

**The silent stake (rc2 F21).** An UNSTAKED primary - a demoted holder, or any restart: every node boots on its unstaked identity - whose spare's host is dead leaves the staked identity with nobody voting it, and in Alpenglow mode the primary never takes it back, so FO had nothing to say. Measured on the testnet pair (S18b, `2266130`): the standby holder's daemon was stopped and its validator killed (it restarts unstaked, by the law of the unit); the primary on the other host, unstaked and healthy with both providers reachable, paged **nothing** - 420 s in `RECOVERY_MODE=manual` (one INFO line a minute) and 720 s in `rpc` (the recovery pass returned at its first gate, `Still delinquent (Tier 1) — not recovering`, every 3 s, and never reached the re-take's `WITHHELD` page). Since rc2 the UNSTAKED branch of the main loop reads the staked vote account from outside - `get_staked_liveness_sample`: `TIER2_RPC`, then `TIER3_RPC`, one `getVoteAccounts` read per `VOTE_LIVENESS_MIN_INTERVAL` - before the `RECOVERY_MODE` dispatch and whatever the mode, and pages `STAKED IDENTITY SILENT 🚨` once the vote account's public `lastVote` has not moved for `SILENT_STAKE_PAGE_SECS` (default **90 s**, floor 30) while the cluster tip did. **What it is not:** it takes no action in any mode and none in `DRY_RUN` (there is no action to simulate, so the page is the same there), it never moves an identity, and it shares no state with the recovery ladder or the take path (its own baseline: the previous good read's `lastVote`, tip and provider). **The evidence** is the hung-holder rung's: two reads of the SAME provider with the tip advanced past the previous good read and `lastVote` equal prove that no vote landed between them (`lastVote` only rises on chain); the first such pair starts the span, so the span is a lower bound. A `lastVote` that rises ends the episode (one INFO line, the page state cleared; the next freeze is a new episode and pages at once). **Doubt is no page:** no usable answer from either provider (one WARN per `ALERT_THROTTLE`, the next read waits at least 30 s, the open episode is kept), a tip that did not advance past the previous good read (so a view that froze after the span started is not evidence either), a `lastVote` that went backwards and a change of provider (the baseline moves, an open span restarts) are not evidence of silence. **The page** comes when the span reaches the knob, repeats per `ALERT_THROTTLE` while the silence lasts, and reads `nobody is voting the staked identity: public lastVote <slot> frozen for <N>s (tip <slot>); this node is UNSTAKED and never takes in Alpenglow mode — check the holder (the spare's host) and start it, or move the identity by the warm swap (docs/SAFETY.md)`. **The pairing rule:** an ordinary failover must end before the span does. An armed spare's take comes 73 to 79 s after the holder's last vote at `MAX_DELINQUENT_SLOTS=15` (about 3 s later, 76 to 83 s, at the v0.7 wizard's 24; 104 to 125 s at `MAX_DELINQUENT_SLOTS=0`; the figures of the hung rung above, not re-derived for the Alpenglow rate), and the first frozen pair is a read interval or more after that vote (`VOTE_LIVENESS_MIN_INTERVAL` 10 s plus a cycle): with fast-detect the span is about 70 s or less when the votes resume (about 75 s at the v0.7 wizard's 24), short of the default 90 = the spare's `TAKEOVER_DELAY` 60 + 30 by 15 to 20 s (arithmetic from the code's bounds, pinned by no test); without fast-detect it can reach 90 before the take, and then the knob goes up with the spare's delay. The primary cannot read the spare's env, so the shipped defaults and the arithmetic are pinned by the `facts` job (`ci.yml`), a value other than 90 is announced at start (`[config-drift]`, one line for a lower value and another for a higher one), the spare's template and its wizard's delay prompt carry the rule from its side, and the floor is 30. An unarmed spare (the default) never takes: the page is then the second signal beside its own `TAKEOVER WITHHELD`, and it repeats per `ALERT_THROTTLE` until the votes resume. **Residuals, named:** a lagging provider can overstate the span by its lag (the tip guard checks that the view advanced, not at what rate - the exposure of the hung rung and the take path); a provider that changes more often than every `SILENT_STAKE_PAGE_SECS` restarts the span each time, and a provider whose view stops advancing is no evidence either - while either lasts the page waits (late, never false) and, unlike blindness, no line says so; a holder that votes now and then starts a new episode at every vote and pages again after each 90 s of silence, sooner than `ALERT_THROTTLE`; a BACKUP spare (the wizard's `TAKEOVER_DELAY` 120) takes only after the STANDBY failed too, later than the span, so the page comes first - true (nobody is voting), but not a failover that works; both nodes parked on purpose (maintenance) page every `ALERT_THROTTLE` until the votes resume; the read is `getVoteAccounts`, a full-cluster answer on mainnet, once per `VOTE_LIVENESS_MIN_INTERVAL` while the node is unstaked and `VOTE_PUBKEY` is set.

**What the armed spare does not do.** It does not re-take on the primary (`RECOVERY_MODE=rpc` stays withheld), pre-warm, copy or move a vote-history file, or give the identity back: the way back to the old
node is the operator's warm swap, above.

**Prerequisites on the holder.** The monitor unit carries the `ExecStop=` TERM re-send (*Known bash behaviour* below; `failover arm` verifies it), `LEDGER_PATH` in the env file names the ledger directory (the
fence has no detection of its own; `failover arm` refuses a real arm without it), and `SOLANA_PATH` in the env file is an absolute path: systemd does not expand `$HOME` in an `EnvironmentFile=` (measured on
systemd 255.4: `$HOME`, `${HOME}` and `$(...)` reach the process literally), so a literal `$HOME/...` there hands the fence a path that does not exist. The deploy scripts write `SOLANA_PATH="$HOME/..."`;
replace it before arming.

**The act-then-alert window.** The rule (*The spare's own view*): between the fresh re-check's return-0 and `set-identity` - no network, no alerts; one bounded local veto read allowed. That holds as written for the
primary and for an unarmed spare; an armed spare adds one bounded local read after the veto, the readiness margin: two bounded local reads, the veto, then the margin. The voter add is an admin call, not a read.
`PROOF_MAX_AGE` (50 s) is re-derived: acceptance slack 3 s + the re-check's 36 s + the veto's 10 s + the margin's 11 s (`curl -m 3`, its 7 s pet, ~1 s of parse) = 60 s > 50 - it does not converge by 10 s. The
figure is left unchanged because the edge check that would read it is wired into no take path in this release; whoever wires it (Block 6.4) must move it to 61 or take the margin read before the re-check.

**Residual (accepted for this release).** A holder whose whole host was frozen and thaws after the take votes until its gap rule demotes it: milliseconds on a healthy host; about 24 s when the reads that fall due at the top of
that cycle are all at their bounds (the external gate probe's first read `curl -m 10`, the version read and the vote-admission read `curl -m 3` each, the identity read 8 s), 34 s when the probe's second external read is taken
too, and more on an armed unit (the fence check's `systemctl` reads and the watchdog pets, each bounded at 5 s plus a 2 s kill grace) - arithmetic from the code's bounds, not a measurement, and no test pins it. agave's duplicate-instance check is the second line:
measured once on the testnet pair (the second node's `set-identity <staked>` while the holder was live), the holder logged `duplicate running instances of the same validator node` after 6.0 s and exited after 7.9 s
(status 1; systemd restarted it on its unstaked identity), and during the 5.97 s of overlap both nodes cast identical votes (29 of them: the same slot, type and block), with no divergence. Measured once;
duplicates, not equivocation; the holder's exit is not a guarantee when the forks diverge. No slashing is enforced for this on mainnet today; what a duplicate costs is the credits of those slots.

## The cross-node invariant

> **Alpenglow mode (v0.7):** the take this section guards is the *retained* path — by default v0.7 pages instead of taking, and a standby armed with `AG_ARMED_TAKE=true` makes the cold take instead (voter first, once the readiness margin also holds: [Armed cold take](#armed-cold-take-opt-in-rc1)) behind the same gates. The ordering below still decides when the page is sent and, armed, the earliest moment of the cold take.

A spare must not take the staked identity until the previous holder has **provably relinquished** it.
Two independent mechanisms enforce this:

1. **Holder self-fence (~30s).** A PRIMARY that loses its local RPC, stops advancing its slot, or whose
   own votes stop landing (egress-only partition) demotes *itself* to its unstaked identity. A node on
   its unstaked identity structurally cannot vote the staked account.
2. **Spare takeover delay + vote-liveness fence.** The STANDBY waits `TAKEOVER_DELAY`
   (default **60s** = the holder's ~30s self-fence worst case + a 30s cross-node margin) **and** confirms
   via external RPC that the staked vote account has **stopped advancing** before it takes. Gossip
   presence alone is treated as advisory (a staked identity lingers in gossip for ~48h), so the
   authoritative signal is vote-liveness, not gossip. Since v0.7 (Block 6.3.1) the last read before
   the take is the spare's **own** node: one bounded read (`curl -m 2` + a watchdog pet) of its
   confirmed view that withdraws the take if the holder shows voting there, if the read fails, or if
   the spare's own head is not advancing. That read is not the only added cost: the spare also samples
   its own head (`getSlot` at *confirmed*) — once per cycle of an open episode, before each external
   read of the take cycle, and at the head of the take — so a take cycle carries five to twelve bounded
   LOCAL reads at the defaults (each `curl -m 2` + a pet; five with prompt tiers and `GOSSIP_VERIFY` off,
   seven on, twelve with `TIER2` failing at the probe and the fence and taking the confirm's latency path;
   an armed unit's watchdog-elapsed evaluation adds one, the opt-in witness fast path up to four; these counts are not pinned by a test, the sample sites are: `tests/test_own_view.sh`, check (7g)), plus
   up to one take cycle of re-phasing: milliseconds on a healthy loopback; measured against the 6.3 build (harness measurement on a v0.7 development build, not pinned by a test),
   **+15 s** (`MAX_DELINQUENT_SLOTS`=0) / **+14 s** (=15; +9 s at the wizard preset) when every LOCAL read
   takes 1 s with prompt tiers; with a slow tier as well, where the take lands, up to **+40 s** in the
   measured cells (the probe's sample can push the first frozen verdict under the span floor — a whole take
   cycle; phase-dependent: a measured maximum, not a bound). **With `TIER2` failing late and a slow `TIER3`
   the spare never takes a dead holder** (residual 7 — introduced by 6.3.1's own-view veto, an availability
   regression: the 6.3 build has no veto and takes these holders; the spare pages the veto page
   `⚠️ Take VETOED by this spare's own view (it could not testify): …` and then the starvation page
   `⚠️ TAKEOVER STARVATION: …`): the veto's own-head baseline must span `TIER2`'s time to
   failure (a timeout at its 10 s bound, or any unusable answer — an error body, garbage, a refusal — that
   arrives late), `TIER3`'s answer and two LOCAL reads within 16 s — after `TIER2`'s timeout, `TIER3` 7 s
   late or more with prompt LOCAL reads, 5 s or more when every LOCAL read takes 1 s; a `TIER2` error after
   8 s with `TIER3` at 9 s alike (the tests' whole-second clock; a real host stamps whole seconds too, and
   there one second less is vetoed BLIND at some sub-second phases). **As a LOCAL read approaches its 2 s bound the take slides later, and at 2 s or more the
   spare never takes** — the veto's own read times out, every veto is BLIND; loudly: the veto page, then
   the takeover starvation page. (A harness world with EVERY read at its bound, +28 / +32 s (harness measurement on a v0.7 development build, not pinned by a test), is an
   idealization — it lets LOCAL reads answer at their bound; it is not a real world.)
   ([the spare's own view](#the-spares-own-view-v07-block-631), *What it costs, measured*).

```
t0        PRIMARY isolated
t0+~30s   PRIMARY self-fences → unstaked           (holder relinquishes)
t0+60s    STANDBY confirms vote frozen → takes     (spare takes)
          └─ 30s margin between the two: no overlap
```

A hand-edited `TAKEOVER_DELAY` below the safe floor **refuses to start** (opt-out only via
`ALLOW_UNSAFE_TIMING=true`, for labs). For a 3-node setup the BACKUP floor is stricter still — it must
also outwait the STANDBY's takeover becoming externally visible.

**The invariant, measured (v0.7, Block 6.3.1 — D6; re-measured in its fix round 1).** The two timers
above are designed against each other; this table measures them against each other, per failure class.
**t = 0 is the holder's last landed vote.** The holder column is the moment its own monitor demotes it
(for a wedged demote: the moment its validator process stops), measured on the REAL primary startup
path (`load_state`, the tier tests, the identity wait, `STARTUP_GRACE`) and main loop over a physical
model of the holder's node, at the **latest** read phase per `CHECK_INTERVAL` 1 / 3 / 5 and, for every row
whose I/O includes a slow collision-check read, over the collision check's whole 60 s phase too (6.3.1 fix
round 2 — before it those rows were measured at the read phases only and missed their worst phase by up to
44 s) — the holder's latest fence is what faces the spare's earliest take (`tests/test_d6_holder.sh` pins
every row except N7, from real-systemd container runs below, and the internet-lost demote, by reading). The
model has an **integer-second clock and zero per-cycle overhead**: a real cycle costs a few hundred ms more
(the measured 3.12–3.33 s cycles at `CHECK_INTERVAL` 3), and a millisecond model of the same loop lands the
frozen fence at 30.3–36.1 s (`CHECK_INTERVAL` 3) / 32.0–37.0 s (5) against the 30–32 / 30–34 below (the 6.3.1
delta review's executed model) — a margin under ~4 s below is not a margin. The
spare columns are the **earliest** moment a spare can take (the un-armed timer path) or the
watchdog-elapsed provider can **mint** (armed — the proof gate is wired only in 6.4, so this is the
earliest proof, labelled as such): the minimum over the read phase and the spare's `CHECK_INTERVAL`
1 / 3 / 5, measured on the real standby main loop (`tests/test_own_view.sh` (6)) with a dead holder
behind tiers that show it frozen, at the assumed 2.5 slots/s and the measured mainnet 3.7. **Every row
assumes prompt I/O** — every read answers at once — unless it says otherwise; the worst-case I/O column
below drops that assumption.

| Spare (earliest, from the last vote) | `MAX_DELINQUENT_SLOTS=15` (the v0.6.6–v0.6.9 wizards' value; the v0.7 wizard writes 24, which this table does not measure) | `MAX_DELINQUENT_SLOTS=0` (daemon/template default) |
|---|---|---|
| un-armed timer path — take | **79 s** at 2.5 slots/s, **73 s** at 3.7 | **125 s** at 2.5, **104 s** at 3.7 |
| armed watchdog-elapsed — earliest mint | **119 s** at 3.7; **125 s** at 2.525; at exactly 2.5 none while the own confirmed head is smooth (the rate layer abstains), but the confirmed head held 12 slots behind processed (10 more than usual) around its anchor sample mints at **126 s** (one read phase measured — the slow-cluster residual, *Slot time*) | **150 s** at 3.7; **170 s** at 2.525; at exactly 2.5 with the anchor hold **171 s** |
| armed verified-demote (G2) — earliest PROVEN; not wired to a take until 6.4 | on **separately pinned** vantages (another operator's RPC): only after the holder's unstaked identity is live at its endpoint for 60 s — at least the holder's fence + 60 s; never for a holder that does not fence. On the **default** vantages (= `TIER2`/`TIER3`) one splicing intermediary forges the flip: measured PROVEN and gate-accepted at t132 with the holder voting since t90 — only the own-view veto (BLIND: the spare is cut off) holds the take (*Shared vantages*) | same |

| Holder failure class | Holder fence (from the last vote; the latest phase at `CHECK_INTERVAL` 1 / 3 / 5) | Against the fastest spare (73 s at 3.7; 79 s at 2.5) | Against `MAX_DELINQUENT_SLOTS=0` (104 / 125 s) | Against the armed mint (119 / 150 s at 3.7) |
|---|---|---|---|---|
| dead local RPC, refusing (the no-answer clock) | 31 / 31–33 / 31–35 s | margin ≥ 38 s | margin ≥ 69 s | margin ≥ 84 s |
| dead local RPC, every LOCAL read at its `-m` bound (over the collision check's phase: its LOCAL read at the bound too; at the read phases only 38 / 42–44 / 46–50) | 38–43 / 42–49 / 46–55 s | margin ≥ 18 s | margin ≥ 49 s | margin ≥ 64 s |
| frozen slot | 30 / 30–32 / 30–34 s | margin ≥ 39 s | margin ≥ 70 s | margin ≥ 85 s |
| egress-only (own votes not landing, N6: `SELF_FENCE_VOTE_LAG_SLOTS` / rate to cross its lag, then its 20 s clock) | 34 / 35–37 / 34–38 s at 2.5; 29 / 30–32 / 29–33 s at 3.7 | margin ≥ 41 s (2.5) / ≥ 40 s (3.7) | margin ≥ 71 s | margin ≥ 86 s |
| garbage answers (non-canonical slot) | 30 / 28–30 / 26–30 s | margin ≥ 43 s | margin ≥ 74 s | margin ≥ 89 s |
| `getHealth` reporting behind (a minority-gossip partition); the internet-lost demote | never later than the frozen / no-answer rows: `getHealth`'s own path (150 slots, past agave's 128) needs ~60 s at 2.5 slots/s; the internet-lost demote fires after `CONNECTIVITY_RETRIES` failed rounds — not crossings; since rc2 F22 that is 6 rounds, about 24 to 34 s at `CHECK_INTERVAL` 3 (3 rounds were about 10.5 to 17 s), in the range of the frozen / no-answer cells and no longer far below them; it is not a bound of this row (a holder cut off from the cluster is also on the frozen-slot, no-answer and vote-lag rows, which set the cells) — at `CHECK_INTERVAL` 5 six rounds take about 34 to 46 s, later than the frozen cell, which is why the cells rest on the other rungs | as frozen | as frozen | as frozen |
| **wedged demote → hard stop**, every daemon term (6.3.1 fix rounds 2–3): the stop lands at trigger + the demote (remove-all to `SETIDENTITY_TIMEOUT`, + its `-k 5`; or remove-all ANSWERING after r s and then the set-identity to unstaked to its bound, + 5) + `systemctl stop` (15 s, + 5) + SIGTERM, 2 s, SIGKILL; at `SETIDENTITY_TIMEOUT` = 15 (the default; the daemon only lower-bounds it, at 8 — a larger value moves every cell by the difference, the other wedge order's by up to twice it: the timeout enters that order twice, as remove-all's answer time and as the set-identity's bound); `CHECK_INTERVAL` 3 / 5 | prompt `systemctl stop`: 45–47 / 45–49 s; the CLI needing its `-k 5`: 50–52 / 50–54 s; the `systemctl` client timing out with SIGTERM ignored (the daemon's SIGKILL): 67–69 / 67–71 s (remove-all at its plain bound: 62–64 / 62–66 s; PID 1 slow, the validator honouring SIGTERM: 60–62 / 60–64 s); **every op at its `-k` bound** 72–74 / 72–76 s; **the other wedge order** (remove-all answering in 7 / 14 s, then the set-identity hanging to its bound + 5; SIGTERM ignored): 74–76 / 74–78 and 81–83 / 81–85 s, **and with the stop at its `-k` bound too (remove-all answering in 14 s — the latest answer on this integer clock; on a host up to ~15 s, about +1 s on these cells) 86–88 / 86–90 s — the row's latest at prompt RPC I/O with a prompt admin socket** — all at prompt RPC I/O; **the admin socket at 7 s** (the worst-case column's admin latency; the tiers and LOCAL reads prompt): every op at `-k` 72–81 / 78–89 s, the other order at `-k` 86–95 / 92–103 s; + the tiers at their bounds, over the collision check's phase: 67–89 / 67–91 s (every op at `-k` 72–94 / 72–96, the other order at `-k` 86–108 / 86–110); + every LOCAL read at 4 s: 80–106 / 84–135 s (every op at `-k` 85–111 / 89–140, the other order at `-k` 99–125 / 103–154); + every LOCAL read 1 s inside its own `-m` bound instead: every op at `-k` 78–149 / 77–155, the other order at `-k` 92–163 / 91–169; **the worst-case column's own mixes** (the tiers at their bounds and the admin socket at 7 s): with every LOCAL read at 4 s every op at `-k` 80–155 / 82–161, **the other order at `-k` 94–169 / 96–175 s — the row's latest over the measured mixes** (not a maximum over every mix: the frozen trigger is not monotonic in latency); with every LOCAL read 1 s inside its bound 85–115 / 87–119 and 99–129 / 101–133 | **CROSSING on the SIGKILL path even at prompt RPC I/O**: every op at `-k` crosses the 73 s spare by 3 s (the 79 s spare holds by 3 s — not a margin), the other wedge order the 73 s spare by up to 5 s with remove-all answering in 7 s (the 79 s spare holds by 1 s — not a margin) and both by 12 / 6 s at 14 s, **with the stop at `-k` too by 17 / 11 s** (the admin socket at 7 s: 103 s, by 30 / 24 s); with the tiers at their bounds by up to 37 / 31 s; with slow LOCAL reads as well by up to 96 / 90 s (169 s), and under the worst-case column's own mix by up to **102 / 96 s** (175 s) (the prompt-stop rows, measured at prompt I/O only, hold: 49 / 54 s at the latest) | **Holds at prompt RPC I/O** (90 s at the latest, 14 s short of 104 s; the admin socket at 7 s: the first order at `-k` 89 s, the other order 103 s — the 104 s spare holds by 1 s, not a margin); **CROSSING with the tiers at their bounds** (the other order at `-k` 110 s: by 6 s; the 125 s spare holds by 15 s), with slow LOCAL reads (135 s by 31 / 10 s; 154 s by 50 / 29 s; 169 s by 65 / 44 s) and under the worst-case column's own mix (161 s by 57 / 36 s; up to 175 s: by **71 / 50 s**) | **Holds with the admin socket at 7 s** (the tiers and LOCAL reads prompt: the other wedge order at `-k` 103 s, 16 s short of 119 s; the first order at `-k`: 89 s) **and with the tiers at their bounds** (110 s, 9 s short of 119 s; the first order at `-k`: 96 s). **CROSSING with slow LOCAL reads**: 135 s crosses 119 s by 16 s; every op at `-k` 140 s by 21 s (155 s with every LOCAL read 1 s inside its bound: by 36 / 5 s); the other order at `-k` 154 s by 35 / 4 s, 169 s by 50 / 19 s; under the worst-case column's own mix every op at `-k` 161 s by 42 / 11 s and the other order up to 175 s by **56 / 25 s** |
| **(1)** still-frozen restore over a corrupted slot — the monitor restarted 30 / 45 / 63 s after the last vote | grace 30: 75 / 90 / 108 s; grace 0: 45–60 / 60 / 78 s (45 only when the persisted stall stamp is ≥ 30 s old at the restore, else 60) | **CROSSING**: grace 30 — 75 s lands 2 s after the 73 s spare (4 s before the 79 s one), 90 and 108 s 11–35 s after the spare can take; grace 0 — 78 s lands 5 s after the 73 s spare | grace 30: 108 s lands **4 s after** the 104 s spare (crossing); the rest hold | holds (108 < 119) |
| **the plain restart** — a canonical state file, the monitor restarted +30 / +45 / +63 during the stall (the startup blind window: restart + the tier tests + `STARTUP_GRACE`) | 60 / 75 / 93 s; with the startup tier tests at their `-m` bounds, over the collision check's phase, 80–97 / 95–97 / 113 s (at the read phases only 83–85 / 95 / 113) | **CROSSING**: 75 s by 2 s, 93 s by 20 / 14 s; with slow tier tests every row (by up to 40 / 34 s) | with slow tier tests 113 s crosses by 9 s; the rest hold | holds (113 < 119) |
| **the un-armed unit's own crash** (`Restart=always`, `RestartSec=10`) 1 s before the fence would land | 70 / 30–72 / 30–74 s; with the tier tests at their bounds, over the collision check's phase, 90–100 / 30–102 / 30–104 s (at the read phases only 90 / 92 / 31–94) | **CROSSING**: 74 s by 1 s; with slow tier tests by up to 31 / 25 s | with slow tier tests 104 s TIES the 104 s spare (`CHECK_INTERVAL` 5) — not a margin | holds |
| **(1)'s restart member** — a second restart 1 or 4 cycles into the first restarted instance, after a 0 or 20 s stop (`CHECK_INTERVAL` 3) | first restart at +30: **93–122 s**; at +63: **126–155 s** | **CROSSING on every row** (by 20–82 s) | **CROSSING**: the +30 rows cross 104 (by up to 18 s), the +63 rows 104 and 125 (by up to 51 / 30 s) | **CROSSING**: the +30 rows cross 119 (by up to 3 s), the +63 rows 119 and 150 (by up to 36 / 5 s) |
| **a fully wedged validator with the monitor RUNNING** (the admin socket unreadable) | **never by the self-fence** (the loop takes the unreachable path and never evaluates it; armed, it keeps petting, so `OnFailure` never fires); **since AG-3.8 the unreachable path has its own rung**: the hard stop after `HOLDER_UNREACHABLE_STOP_SECS` when LOCAL `getSlot` is silent and the external `lastVote` is frozen (48 to 51 s after the hang on the fast branch, 70 to 73 s on a normal ladder whose stop is wedged - *The hung holder's rung*, above); a voting validator is never stopped | **CROSSING** | **CROSSING** | **CROSSING** |
| **N7** fresh-start silent gap (RPC silent from a (re)start at R; garbage before any canonical answer) | **never** by the self-fence (un-armed: never, every class — executed, below); ARMED: never while the admin socket answers (class A), **R + 90 s** when it is silent too (class B, below) | **CROSSING** (never fenced; class B lands 17 s after the 73 s spare even at R = 0) | **CROSSING** for the never-fenced forms; class B crosses once R > 14 s (R > 35 s against 125) | class A crosses; class B crosses once R > 29 s (R > 60 s against 150) |

**The worst-case I/O column.** The self-fence decides on LOCAL signals only, but it is evaluated once per
main-loop cycle, and that cycle also carries the identity read (the admin socket, 8 s bound),
`tier1_check_delinquency` (`-m 10`) and, every 60 s, the collision check (LOCAL `getClusterNodes`
`-m 5`, `TIER2`/`TIER3` `-m 10` each) — and every (re)start first runs the external tier tests. Measured
at `CHECK_INTERVAL` 3 with the tiers at their `-m` bounds and the admin socket at 7 s, over the collision
check's whole 60 s phase (6.3.1 fix round 2 — the first fix round sampled 8 phases 10 s apart and missed
the worst of four of the seven rows: frozen 76–120, dead-refusing 52–66, dead-at-bound 57–106, tiers-only 31–47;
its garbage and both N6 rows already held theirs — fix round 2's text said "every row's"), in TWO I/O
mixes — every LOCAL read at 4 s, and every LOCAL read 1 s inside its own `-m` bound (the `-m 10` reads at
9 s): frozen slot **52–127 s** / 57–87 s (frozen is not monotonic in latency: a slower LOCAL read can reach the
frozen read sooner), dead local RPC refusing 52–74 / 52–74 s, dead local RPC with every read at its bound
57–114 s, garbage answers 26–78 / 26–83 s, egress-only (N6) 63–89 / 67–98 s at 2.5 slots/s and 63–87 /
67–96 s at 3.7 (AG-1.4: the N6 demote first reads the vote account's admission — one LOCAL `curl -m 3` — so these four
cells are 3 s / 2 s later than the 60–86 / 65–96 and 60–84 / 65–94 s measured before it); with only the tiers at their bounds (prompt LOCAL and admin reads) frozen 30–52 s. These are
two sample mixes, not the maximum over every mix. **CROSSINGS at the worst case:** frozen crosses the 73 / 79
s spares (by up to 54 / 48 s), the 104 and 125 s spares (by 23 / 2 s) and the 119 s mint (by 8 s);
dead-at-its-bound the 73 / 79 s spares (by 41 / 35 s) and the 104 s one (by 10 s); dead-refusing the 73 s
spare (by 1 s); garbage the 73 / 79 s spares (by 10 / 4 s); N6 the 79 s spare at 2.5 (by 19 s) and the 73 s
one at 3.7 (by 23 s); the tiers-only frozen row holds (by 21 s). A slow holder host fences later than a spare
with prompt I/O can take.

**The Internet-lost floor (rc2 F22).** The Internet-lost demote is the one rung that counts failed pings, not slots: `check_internet` pings 8.8.8.8 / 1.1.1.1 / 9.9.9.9 once per main-loop cycle and the holder demotes after `CONNECTIVITY_RETRIES` failed rounds in a row, a round being `CHECK_INTERVAL` + a FIXED 1.5 s wait for the pings (`CONNECTIVITY_TIMEOUT` does not change it) + the curl fallback of up to 1 s: 5.5 s measured on the testnet pair. The former default of 3 demoted at about 10.5 to 17 s - well under the isolation rung it is meant to sit beside (`SELF_FENCE_ISOLATION_SECS`, 30 s) - and on 2026-11-05 a 20 s egress blip on the pair showed what that costs: the counter reached 3/3 at +17 s and the holder demoted, the egress was back at +20 s, the spare took the identity at +69 s, and the stake went about 70 s without a vote until a manual swap back - a hiccup the isolation rung would have ridden out. The same blip with `CONNECTIVITY_RETRIES=6` passed with no demote and no page. **The rule:** `CONNECTIVITY_RETRIES` × (`CHECK_INTERVAL` + 2) ≥ `SELF_FENCE_ISOLATION_SECS` - 6 × 5 = 30 at the defaults (about 33 s on the measured rounds; at the very earliest, an outage that starts just before a check with a curl that fails at once, six rounds are 24 s, so the rule is the measured round, not a hard guarantee - seven rounds would be 28.5 s, eight 33 s); the Internet rule must not demote below the floor, the isolation rung is the intended one. The shipped default is **6**. With the self-fence on, the daemon announces a value below the floor once at startup (`[config-drift] CONNECTIVITY_RETRIES=…`: one WARN with the computed seconds, the floor and the smallest value that meets it - a value to set: at a short `CHECK_INTERVAL` the shipped 6 is itself below the floor) - not a refusal, so an older env keeps working, loudly - and the banner prints the computed time beside the knob (`Inet retries: 6 (≈ 30s to the Internet-lost demote; floor 30s)`); with `PRIMARY_SELF_FENCE=false` there is no isolation rung, so there is no warning and the banner says so (`no isolation floor: self-fence off`). Only the primary has the rule: the standby carries no Internet check, and a standby that holds after a take is fenced by its own rungs. What it changes in the ladder: nothing in the cells, and nothing in the margin's 34 s / 200 slots (above); the rung is no longer far ahead of the isolation rung, but at its earliest (about 24 s) it can still fire a few seconds before it. What it gives up: a holder whose pings fail for a while but whose validator keeps voting is no longer demoted before the floor (that was the false demote); a holder whose egress is really gone is caught by the frozen-slot, no-answer or vote-lag rung within their cells, and the Internet rule then fires beside them.

**Page time is outside the cells.** `tests/test_d6_holder.sh` stubs every page and every Telegram send.
The self-fence demotes first and pages after (v0.6.6 N2), but the primary's 3-tier delinquency demote and
its opt-in vote-latency demote (`MAX_VOTE_LATENCY` > 0) page first: `verify_delinquency_tiered` sends its
`🔍 3-tier: …` page (`alert_info` — one `send_telegram`, `curl -m 10`) and then returns its
verdict, and the caller runs `switch_to_unstaked` after it; `verify_latency_tiered` does the same
with `🔍 Latency: LOCAL <n>sl ALCHEMY <n>sl > limit <n>` when `TIER2` confirms. A fence on either path lands
up to 10 s later than the harness, which sends nothing, can show (the send's bound; no delay when Telegram is
not configured).

**Every CROSSING above is a double-sign exposure of this build, named here, not a margin.** Most of
them share the holder's **startup blind window** — after a (re)start no self-fence runs until the
identity wait, the external tier tests and `STARTUP_GRACE` have passed, whatever the persisted baseline
(a canonical one included: the plain-restart row) — and three are not restarts: a wedged demote whose
hard stop waits out every bound, a fully wedged validator whose running monitor never evaluates the
self-fence, and slow I/O stretching the loop. (The text of the first 6.3.1 build said the crossings
"share one shape … a corrupted or empty baseline": false — a canonical-baseline restart crosses too. Fix
round 1's text said every crossing found was named: false — its wedged-demote row had no set-identity-hang order, and its
slow-I/O rows missed the collision check's worst phase; the delta review measured both, and fix round 2 names them above. Fix round 2's text said its
wedged-demote row stated every daemon term: false — the other wedge order with the stop at its `-k` bound
lands 14 s after the first order's latest (the figures here are those of the ladder as it is since rc1 F18: 86–90 s at prompt RPC I/O, 110 s
with the tiers at their bounds, crossing the 104 s spare; 154 s with every LOCAL read at 4 s, crossing the 119 s mint and the 125 s spare; 175 s under the worst-case
column's own mix, the admin socket at 7 s too — the row states it) — the delta review of fix round 2 measured it, and fix
round 3 names it in the row. Since rc1 F18 the hard stop has one step less before the SIGKILL, so every cell of the row is 15 to 20 s earlier than
those fix rounds measured.)
The floor rule behind (1) (`SELFFENCE_RESTORE_CONFIRM_SECS`) trades exactly this against never fencing a
paused healthy holder ([the holder's residuals](#holder-self-fence-the-differential-bar-and-its-named-residuals-v07-block-63),
(1)). No holder-side mechanism changed in fix rounds 1–2; the options the reviews found — one self-fence
evaluation before the tier tests and the grace when `load_state` restores a pending stall from a STAKED save;
an upper bound on `SETIDENTITY_TIMEOUT` and going straight to the kill once remove-all (or the set-identity
after it) has timed out — before the stop, which adds up to 20 s to the SIGKILL path; the collision check's external reads off the self-fence's critical path —
are the reviewer's.
**The reviewer's framing for (1)'s restart member, checked:** "holder fences 45 s – ~95 s after the
restart vs an un-armed fast-detect spare taking ~65 s after the holder stopped voting" — the direction
is confirmed (every restart-member row crosses the fast-detect spare), the numbers corrected: the holder
fences **63–92 s after the FIRST restart** at `CHECK_INTERVAL` 3 (93–155 s after the last vote), and the
fast-detect spare takes at **79 s / 73 s** (2.5 / 3.7 slots/s) after the last vote at its earliest
read phase — its episode opens when the finalized bank shows the holder 15 slots late (32 + 15 = 47
slots: 18.8 s at 2.5, 12.7 s at 3.7), then the 60 s delay. From the same t = 0 the restart member fences
20–82 s after that spare can take. The `MAX_DELINQUENT_SLOTS=0` default and the armed provider keep more
of the ordering, not all of it (the table).

**The silent-restart residual, by execution (armed and un-armed).** An armed holder's monitor sends READY
only after its first identity read (the admin socket), and extends its start only on positive startup
evidence. Executed in throwaway real-systemd containers — systemd **249** (Ubuntu 22.04, the fleet
floor) and **255** (Ubuntu 24.04) — with this build's primary daemon under the shipped monitor unit
(`Type=notify`, `WatchdogSec=30`, `TimeoutStartSec=90s`, `Restart=no`,
`OnFailure=solana-failover-fence.service …`) and a marker fence unit, from a fresh start (no persisted
state) with the local JSON-RPC silent (nothing listening), identical timelines on both versions:

- **class A — RPC silent, admin socket ANSWERING** (the holder's identity readable): READY at t+1
  (`active/running`), **no fence dispatch in 150 s**, no identity mutation — **the residual survives
  arming**: the monitor runs, its self-fence never gets a canonical baseline (N7), and nothing fences;
- **class B — both silent, the validator process present and wedged** (the admin calls hang to their
  timeouts): no READY; the start times out at **t+90** → `failed` → `OnFailure` dispatches the fence at
  t+90;
- **class B′ — both silent, the validator process gone**: the same, the fence at **t+90**.

**Un-armed**, the same three classes under the unit the primary wizard installs (`Type=simple`,
`Restart=always`, no watchdog, no `OnFailure`), same containers and versions: **nothing fences any of
them** — class A runs its loop (every cycle's self-fence read logs "no answer — treating as
validator-unreachable, NOT isolation"), classes B and B′ wait in startup for the validator; no fence,
no restart, no identity mutation in 150 s.

So arming closes N7 only at a (re)start, and only where the admin socket is silent too: class B is
fenced at R + 90 s for a (re)start at R — after the 73 s spare for every R, after the 104 s one once
R > 14 s. An RPC-silent holder whose admin socket answers is fenced by neither the self-fence nor systemd;
a validator that wedges fully while its monitor RUNS is never fenced, armed or not (the table's
fully-wedged row); and un-armed no silent class is fenced at all.

## Failure directions

| Situation | Resolves toward |
|---|---|
| Holder loses local RPC / frozen slot / egress-only | self-fence to unstaked |
| Ambiguous whether the holder relinquished | spare **does not** take (waits / pages) |
| Promoted STANDBY later isolates | self-fence + 600s re-take lockout |
| A demote (`set-identity`) wedges | escalate to stop the validator + page |
| Timing config unsafe | refuse to start |
| Both external RPCs unreachable | cannot confirm → **hold**, do not take |
| The spare's own node shows the holder voting, cannot answer its bounded read, or its own head is not advancing — at the take (v0.7, 6.3.1) | the take is **withdrawn** (the own-view veto) and the countdown re-anchors; no cooldown |
| External RPCs stay down or flap | the hold is **indefinite** while blindness/flapping persists — a real, measured outcome (externals blinking one cycle per <60s starve the takeover for the whole outage) — and **paged** via `TAKEOVER_STARVATION_ALERT_SECS=300`, with a resolution notice at episode close |

## Detection

- **Local delinquency** via a sliding window (DDoS-flicker resistant), confirmed on an external tier —
  read at the *finalized* commitment (the slow, reliable view triggers); since v0.7 (Block 6.3.1) a
  not-delinquent own-bank answer inside an open episode restarts the countdown, and the take itself is
  vetoed on the spare's *confirmed* own view (the fast view vetoes) — [the spare's own view](#the-spares-own-view-v07-block-631).
- **Frozen slot / dead RPC** (isolation the node can see).
- **Egress-only partition** — the node still reaches the internet and its RPC answers, but its *own*
  votes stop landing on-chain; detected by comparing its own last vote against the cluster max.

## What has been tested

Beyond the automated suites (`tests/run_all.sh` — its manifest pins the count, and CI checks the
README's), the release was validated by **live failovers on a real two-node testnet stack** (agave,
systemd, real `set-identity`), with a 1 Hz on-chain observer recording the vote account throughout.
Each scenario below was run end to end and the observer confirmed **no overlap** — at no point did
two nodes hold the staked identity:

| Scenario | What was induced | Observed |
|---|---|---|
| Local RPC isolation | holder's local JSON-RPC blocked | holder self-fenced to unstaked at ~31s → spare took over on the timer |
| Egress-only partition | holder's outbound UDP dropped (it still received blocks) | holder detected its own votes weren't landing (lag 82-98 slots) and self-fenced at ~20-23s |
| Promoted spare isolated | same cut applied to the node that had just taken over | it self-fenced too, and refused to re-take for the 600s lockout |
| Holder daemon restart | `systemctl restart` while staked, with a stale persisted baseline | no false demote; the node kept voting |

**Beyond the staged scenarios, the system has one real, unplanned activation on record.** On
2026-08-10 at 08:45:52 the armed mainnet standby detected its primary gone (the host had been
powered off), walked every gate — local health, a 10/10 delinquency window, external confirmation,
advisory gossip, a frozen vote-liveness read — and took the staked identity exactly 60 s after the
anchor; the validator picked up voting on the new host. Every gate decision is in the log.

**Measured loop cadence** (four armed nodes, two of them mainnet, ~3.2 h windows each): 3.12–3.33 s
per cycle at `CHECK_INTERVAL=3` — mainnet load does not inflate the loop (per-cycle overhead
0.1–0.3 s over the sleep).

Automated suites additionally drive the real decision functions (self-fence, takeover gating,
cross-node timing) with mocked I/O, and every safety fix ships with a control that fails when the fix
is reverted. Network clients reached through `PATH` are caught by `run_all.sh`'s stage (4) on every
leg; at the syscall level, `tests/strace-hermetic.sh` (CI's strace job, ubuntu-24.04) fails on any inet socket in
the whole run.
**Known limit:** these are function-level — they do not prove cross-process ordering between two live
systemd services. A chaos/E2E gate on real nodes is required before unattended operation, and this release does not ship one; the live fault runs that were made are listed in [evidence/2026-11-live-drills.md](evidence/2026-11-live-drills.md).

### Rehearsing the self-fence

**Never on the node that holds the staked identity.** The self-fence answers a lost network, and the usual way to rehearse one - dropping the host's egress with `iptables -I OUTPUT 1 ! -o lo -j DROP` - cuts
the *validator's* traffic along with the daemon's. On a holder that is a stretch without votes for as long as the rule stays in place (40 s in the drill this section replaces), plus the validator's recovery, and
with `DRY_RUN=false` the daemon demotes the holder on top of it while the spare sees a delinquent holder. `DRY_RUN=true` does not make it safe: it gates only what the daemon does, not what the rule does to
the validator.

**What a spare can rehearse.** A node that is not voting the staked identity has nothing to demote, so a network cut there does not exercise the demote ladder; it shows the detection and the recovery page. Before
the cut, check that the node's identity (`getIdentity` on its local RPC) is its UNSTAKED pubkey and that the staked vote account's last vote is advancing under the other node. Then, from a root shell and as ONE
line, so that the rule cannot outlive the shell: `iptables -I OUTPUT 1 ! -o lo -j DROP; sleep 40; iptables -D OUTPUT ! -o lo -j DROP` (40 s is longer than the six rounds of the default
`CONNECTIVITY_RETRIES`, about 33 s - *The Internet-lost floor* above). On a PRIMARY daemon expect, in `/var/log/solana-failover.log`, one `Internet FAILED (n/N)` line per cycle while the cut lasts and, once the
network is back, `✅ PRIMARY internet recovered after N fail(s)` (a critical page that the cut kept from being sent is retried then); no demote line, because the node holds nothing to demote. A STANDBY daemon has no
Internet-lost check of its own: the cut shows there as failed external reads in its log. The holder is not touched and keeps voting.

**The demote ladder itself** - the rungs of the holder self-fence, the Internet-lost demote among them - is rehearsed only on a test pair, with an observer on the vote account, as the scenarios under *What has
been tested* were. It is never rehearsed on a mainnet holder.

## Residual risks (be honest with yourself)

### The big one: liveness is evidence, not a fence

The spare decides the old holder is gone by observing that its **vote account stopped advancing**.
That is *corroboration*, not proof of incapacity. A holder can stop being seen to vote and still be
able to vote:

- wedged on its admin RPC while the validator process keeps running;
- partitioned onto a minority fork whose votes you don't observe;
- votes not reaching the specific RPC providers you polled;
- paused and then recovering.

The mitigation stack (holder self-fence, cross-node margin, hard-stop escalation, re-take lockout)
covers the cases the **holder can detect about itself**. It cannot cover a holder that detects nothing
and later resumes. Closing that requires **external fencing (STONITH)** — a *confirmed* power-off or
network fence of the old host, verified to a terminal state — which this release does not perform.

**Consequence:** fully unattended mainnet failover is not yet a property of this tool. Run it in
`DRY_RUN`, on testnet, or with a human in the loop who fences the old node before the spare is
promoted (there is no built-in assisted mode). See [SPLIT-BRAIN-RESIDUAL.md](SPLIT-BRAIN-RESIDUAL.md) for the full analysis.

### Known hardening items (tracked)

- **Fencing** (v0.7): the watchdog self-fence on the holder. The spare's relinquish proof (verified
  demote / watchdog-elapsed) is built and tested but wired into no take path in this release (Block 6.4
  wires it); external fence providers (STONITH-style, cloud/IPMI) remain v0.8 options on the same interface.

### Fence rot (v0.7, armed hosts): holder-side self-enforcement

The `failover arm` pairing token attests the holder's fence **at pairing time only**. **After
pairing, `watchdog-elapsed` soundness rests on holder-side self-enforcement; the spare cannot see
fence rot** (a masked fence unit, a drop-in re-adding `Restart=`, a disarm) — there is no channel,
by design. The armed holder therefore re-verifies its own *effective* fence properties every
`FENCE_ROT_CHECK_SECS` (default 60 s) and treats **armed + staked + fence-broken** as fence-worthy,
under this escalation contract:

1. **Immediate CRITICAL page** on the first *verified* fence-killing drift, naming the exact broken
   element and the exact fix command, re-paged per `ALERT_THROTTLE`. Drift that verifiably does
   *not* kill the fence now (e.g. a `WatchdogSec` config change that affects only the next start)
   pages CRITICAL too but never starts a demote clock; a failing `systemctl` is *cannot-verify*,
   not rot — it pages after a persistent blind streak and never demotes.
2. **`FENCE_ROT_GRACE`** (default 1800 s, floor max(600, `ALERT_THROTTLE`)): the window between
   first detection and any action — one systemd typo must not take down a healthy production
   validator faster than a human can read a page. A healed fence closes the window; a later
   re-rot starts a fresh one.
3. **Graceful self-demote** only if the rot persists past the grace *and* the node still verifiably
   holds the staked identity: the standard set-identity-to-unstaked path (a PRIMARY's
   `switch_to_unstaked`, a promoted STANDBY's `give_back_identity`). On the retained path the spare then takes
   on its timer path — the v0.6.x semantics, with or without G2: the demoted holder stops voting and the
   spare's detection runs its course; once Block 6.4 wires the relinquish-proof gate, it takes via the
   verified-demote proof. That is an automatic failover to the healthy side where a spare watches the
   demoting node: behind a PRIMARY, the STANDBY; behind a promoted STANDBY, a BACKUP if there is one (the
   old PRIMARY re-takes only with `RECOVERY_MODE=rpc`; at the default `manual` it does not) — **the retained
   path: in v0.7 (Alpenglow mode) the spare pages instead of taking** (an armed spare takes: [Armed cold take](#armed-cold-take-opt-in-rc1)). An unreadable
   identity at expiry demotes nothing (that would be a guess); paging continues.

The availability tradeoff is accepted and bounded: a broken-but-loud fence costs (at worst) one
graceful failover to the healthy spare after `FENCE_ROT_GRACE` of CRITICAL paging (30 minutes at the
default 1800 s, never less than the floor of item 2) — against the
alternative of a spare taking on the holder's silence (its timer path in this release, `watchdog-elapsed`
once the gate is wired) over a holder whose fence silently no longer exists, which is the double-sign
class this tool exists to prevent. During the grace the holder is
voting and paging, so the spare's silence-based path cannot fire against it: the window itself adds
no double-sign exposure.

### Verified-demote (G2) — what it proves, and what it cannot see (v0.7, armed spares)

The armed spare's strongest relinquish proof inverts the polarity of every check above: instead
of evidence that the holder *looks gone* (an absence, always forgeable by a broken view), G2
demands a **positive observation that the demoted state is live *now***. The holder's *unstaked*
gossip identity must be observed **at the staked identity's exact endpoint** (`set-identity`
keeps ports, so a self-fenced holder re-advertises its unstaked key at exactly the endpoint its
staked key last used) at T1 **and still be there ≥60 s later** on the **same two pinned RPC
vantages** from distinct failure domains. The CRDS mechanics make that hold load-bearing: a live
publisher re-signs its unstaked ContactInfo every ~7.5 s, while a stale entry (publisher gone,
or flipped back to staked) cannot survive 30 s in a remote table — so survival across the 60 s
hold proves a live process holds the unstaked key on that box, and the vote gates make a box
whose validator runs unstaked unable to sign staked votes. An entry at a *different* endpoint
proves only that some publisher exists elsewhere and is **not** the proof.

G2 treats its own environment as a suspect. Each snapshot is **one JSON-RPC batch** — a single
POST carrying `getSlot(confirmed)` *and* `getClusterNodes`, with fresh per-request ids — so the
freshness anchor rides **inside the very response that carries the proof**. Every one of these
reads *cannot-determine*, never proof:

| Layer | What it refuses | What it does **not** claim |
|---|---|---|
| batch shape | an answer that is not a 2-element JSON-RPC array (no batching, or a proxy that split our request) | — |
| id echo | any member (or the `getBlockTime` read) not echoing the id this process just sent — a stored/replayed answer carries stored ids | it cannot stop an intermediary that *rewrites* ids in flight |
| slot advance | a vantage whose own confirmed head, batched into the proof-bearing response, advanced fewer than 60 slots across the hold — a frozen or replayed head. **Trusts no clock** | a stalled *cluster* also lands here: cannot-determine, availability, never a take |
| cluster-time skew | a snapshot whose `getBlockTime`(that batched slot) sits more than ±25 s from the spare's clock | it assumes **the spare's own clock is correct** (see residuals); the slot-advance layer is the clock-free backstop |
| node-table advance | a `getClusterNodes` result byte-identical across the 60 s hold — a **totally frozen** response, i.e. a naive cache | it does **not** prove the unstaked-at-endpoint entry was re-observed live: real mainnet tables churn constantly, so a frozen proof entry riding on other nodes' churn passes this compare. Anti-replay duty belongs to the batched slot above |
| cross-vantage identity | byte-identical node tables from the two "distinct" vantages — one source wearing two names | byte-distinctness is **necessary, not sufficient**: a source that varies anything per vantage (a nonce, a re-serialization) passes. The enforceable half is at the arm |
| vantage distinctness (arm) | identical URLs / shared hostname (daemon startup, CRITICAL page, whole run) and identical **resolved address sets** (`REFUSE[P6-vantage]`) | two genuinely different IPs belonging to **one provider** are indistinguishable from here — an operator responsibility, stated plainly |
| batch capability (arm) | a vantage that cannot serve the batch at all (`REFUSE[P6-batch]`) | — |

Mid-hold absence on any vantage is **not-proven** plus a full restart of the attempt — the
flip-then-flip-back kill. A spare that observes *itself* staked closes the episode outright, so an
attempt can never span the spare's own staked tenure.

**Why byte-distinctness is worth keeping even though it is not sufficient:** a single source that
*keeps* a stale unstaked entry across the whole 60 s hold must do one of two things. Either it
freezes its CRDS table — a local clock slow enough to reject fresh gossip stops its body churning,
and the node-table advance and cross-vantage layers fire — or it genuinely re-signs the entry,
which means a live publisher, i.e. the true proof. That churn-versus-purge tension is the real
guarantee; anyone relaxing the advance layer is removing that, not a redundant checksum.

**What G2 cannot see, named honestly.**

1. **After T2.** The verdict rests on the T2 read. A holder that flips back to staked and votes
   *after* T2 is invisible to any snapshot-based proof — that direction is owned by the
   mutation-edge re-check (`_fresh_proof_recheck`'s staked-vote pin, which aborts on any vote
   advance) plus the edge age bound (`PROOF_MAX_AGE`); the provider withdraws and re-proves a
   verdict older than that bound rather than serving it.
2. **An active, protocol-aware intermediary.** Binding the anchor into the batch raises the bar
   from *passive cache / naive replay* to *active tampering*: an intermediary that splits our
   batch, forwards `getSlot` to a live node and answers `getClusterNodes` from storage under our
   id still mints. That was executed against this build and is **not** defended — it is the
   named residual, and no unsigned snapshot protocol clears it. The same applies to an
   environment that fabricates fresh cluster times for old slots.
   **On a shared-vantage host this residual is not bounded by the composition** — see
   *Shared vantages* below. That is the one place the severity statement further down stops
   applying, and it is the default configuration, so it is stated here rather than in a footnote.
3. **A slow spare clock.** The ±25 s freshness compare measures cluster time against *this
   spare's* wall clock, so a spare whose clock drifts by R seconds would collapse the skew of an
   R-second-old replay toward zero. The clock-free slot-advance layer is the backstop.
4. **A slow vantage *local* clock.** The ±25 s budget bounds a vantage's **chain-head lag**, not
   its local system clock — and CRDS purge fires on that local clock. A vantage that is caught up
   on-chain but whose system clock is slow retains a stale unstaked entry longer than the 15 s /
   30 s expiry math assumes. One honest vantage forces not-proven, since it purges on time; the
   both-vantages-slow case is caught, where it is caught at all, by the churn-versus-purge
   argument above (a clock slow enough to retain the entry is slow enough to reject fresh gossip,
   which freezes the body), **not** by the freshness detector. See the deployed-constants note
   below.
5. **One provider on two addresses.** See the table.

Layered refusal is still the posture — every layer above has its own red *and* a neuter control
proving the attack falls through to a named surviving layer, plus an all-layers-neutered control
that restores the forged acceptance (`tests/test_g2_provider.sh` §4/§5). And until Block 6.4 the gate is
not wired into any take path at all (wiring is a later, separately reviewed step).

**Severity of a false G2 proof, stated exactly.** Once Block 6.4 wires it, the gate is an *additional* requirement in
front of the staked mutation, never a trigger for one: the pre-existing, live-tested v0.6.x path
(delinquency detection, the vote-frozen observation, `_fresh_proof_recheck`) must still pass on its
own. A false PROVEN therefore cannot by itself cause a take — it can only fail to *block* a take
that logic already authorized. A double-sign needs **both** a false G2 proof **and** a false-frozen
vote observation of a holder that is in fact alive and voting. **Read *Shared vantages* below
before relying on that sentence: on the default configuration it is true and empty.**

**Deployed constants, and why the number moved twice.** This build deploys `G2_DELTA = 60 s` and
`G2_CLOCK_BUDGET = 25 s` (and `G2_SLOT_ADVANCE_FLOOR = G2_DELTA` slots), derived at one site as
30 s (the provable CRDS bound: 15 s unstaked-origin expiry + ≤ 15 s late re-insert) + 25 s clock
budget + 5 s purge granularity and rounding. The history, recorded rather than tidied away:

1. The project's own CRDS-timeout research record recommends **DELTA = 60 s with a ≥ 25 s vantage
   clock-error budget**, and states its slow-vantage-clock residual against *that* number ("both
   clocks being >25 s wrong simultaneously").
2. The v0.7 design addendum §2.4 deployed **50 s / 20 s** instead, for one stated reason: to fit
   the whole hold inside the 60 s un-armed takeover timer.
3. That reason died when the proof gate made floors **per-provider**: `verified-demote`'s floor is
   its own hold, never `TAKEOVER_DELAY`. Nothing had depended on the fit since, and nobody noticed
   until the constants were re-read against the record.
4. So the constants are back to the record's 60 s / 25 s.

The cost, named: `verified-demote`'s own branch answers about 10 s later than it did. The timer
path is **unchanged** — the gate is additive, so a later G2 answer can only delay a take the
proof would have permitted, never enable one. What is bought is residual 4 above: a 25 s budget
is the one the research record's residual is actually stated against, so the earlier 20 s left
*less* headroom for a slow vantage local clock than the analysis assumed.

**The stale-bound re-arm residual (v0.7, named):** the pairing token carries the holder's
`relinquish_bound` as of pairing generation N, and the spare derives its silence (elapsed) floor
from those stored bounds. A holder later re-armed with a **larger** bound whose operator forgets to
re-pair leaves the spare's elapsed floor resting on the old, smaller bounds — the spare could then
take on silence before the holder's real worst-case relinquish completes: a double-sign direction.
The spare **cannot detect this by construction**: the token is configuration, not state — there is
no holder→spare channel (the same by-design gap as fence rot above). The protection is operational
and mechanical on the holder side: the holder's `failover arm` refuses to complete without printing
the new token ("re-pair every spare" is ceremony, not advice — Block 5.3), and the spare's own arm
re-validates its stored token at every arm. The residual stays and is stated plainly: between a
holder re-arm and the next spare re-pair, the spare's elapsed floor rests on stale bounds.
- **Evidence quality** (tracked, not in rc1): bind `VOTE_PUBKEY` to `STAKED_PUBKEY` via `getVoteAccounts`
  (`nodePubkey`) before acting. What ships instead: only the primary's `RECOVERY_MODE=rpc` recovery pass
  reads the vote account's `nodePubkey`, and it aborts the re-take when that is not `STAKED_PUBKEY`; the
  spare's take path reads the holder's `lastVote` by `votePubkey` alone (the own-bank check, the own-view
  veto, the liveness sampler) and never checks the vote account's `nodePubkey`. Landed in v0.7: the paired liveness sample is provider-pinned, and
  *any* forward movement of `lastVote` now counts as "alive" (`VOTE_LIVENESS_EPSILON=0`, which
  presumes that pinned pair).
- **Failure handling** (tracked, not in rc1): escalate on *any* unverified demote postcondition, not only on
  command timeouts. What ships instead: only a demote command that times out (`authorized-voter remove-all`,
  `set-identity`, `fdctl set-identity` at `SETIDENTITY_TIMEOUT`) escalates to the hard stop; a demote whose
  postcondition fails (the identity read after it is not the unstaked one) pages `SWITCH TO UNSTAKED FAILED ❌`
  (at most once per `ALERT_THROTTLE`) and returns failure, and the self-fence keeps its timer armed and
  retries it on the next cycle. Landed in v0.7: atomic state writes; monotonic (boot-time) safety timers.

### Shared vantages — the spare's observation surface (a standing property, v0.7)

A claim that two checks are independent is a claim about their **inputs**. This section states it
for the spare's whole take path — a standing property of the spare, not a residual of one proof
provider; each provider's section points here. Read from the code, and confirmed by execution
against the real main loop (`tests/test_elapsed_provider.sh` §11–§12, a file-backed clock so reads
take time).

**The premise under test is what `TIER2`/`TIER3` serve, in three forms** — each a measured case, not
an assumption about who is lying:

1. an **active intermediary** in front of both tiers: the tip proxied live, the staked account's
   `lastVote` frozen;
2. an **honest tier lagging but advancing**: the true chain, some seconds late — no adversary at all;
3. the spare **partitioned together with its tiers after the episode's pin** (co-frozen): on a side
   holding less than 2/3 of the stake the tower fails its depth-8 2/3 threshold within ~8 votes, so
   the spare's *processed* bank — the tower's last votable bank — stops, and the co-partitioned
   tiers' view (its max `lastVote`) stops with it.

(An earlier text had "tiers partitioned together with the spare, honestly serving a live tip". That
is not a physical state: a side under 2/3 stops voting within ~8 votes, and a side at or above 2/3
is the canonical chain, where the spare's own bank sees exactly the holder votes the tiers see.)

**Slot time under Alpenglow (v0.7, AG-1.6).** Every public cluster runs Alpenglow, and its slot rate is faster than anything the figures below assume:
mainnet measured **4.667 slots/s** median (4.567–4.817, 214 ms) on 2026-11-01. The slot-params table bounds the rate on both sides — one row per
`reduce_slot_time_to_*ms` gate: 400 (legacy), 350, 300, 250 and 200 ms — so every conversion on an Alpenglow path uses one of its ends, named once in the
daemons (`_AG_SLOTS_PER_S_FAST`) and here: a **minimum** duration expressed in slots is taken at the FASTEST rate, **5 slots/s** (the VAT schedule: the earliest an epoch
can end), an **upper bound** on elapsed time at the SLOWEST, **2.5 slots/s** (the 128-slot delinquency window is at most ≈ 51 s; ≈ 26 s at the fastest rate;
≈ 27 s at the measured one). Under Alpenglow `confirmed` follows the highest finalized slot — measured on public RPC nodes, 2026-11-01: equal in 8 of 8
testnet and 3 of 3 mainnet samples, `processed` 1–2 slots ahead — so the TowerBFT lag of 32 slots between `processed` and `finalized` that some figures
below use does not exist. The healthy vote lag measured p50 2, p90 8, max 9 slots (665 mainnet accounts), which is why the wizard's fast-delinquency preset is
**24** slots (it was 15). Everything below this paragraph was measured at 2.5 or 3.7 slots/s under TowerBFT. A figure that bounds a time from above (a holder
fence's worst case, the lag a spare may carry) still holds — 2.5 slots/s is the slowest rate there is; a figure that is a minimum (the earliest a spare's take can
come after the last vote) belongs to the take path, which AG mode ends in the page by default and, on a standby armed with `AG_ARMED_TAKE=true`, in the cold take
(voter first, once the readiness margin also holds); it stays as measured, not re-derived in this release. In the tables below
*the wizard preset* is the set the v0.6.6–v0.6.9 wizards wrote — `TAKEOVER_DELAY` 60, `CHECK_INTERVAL` 3, `GOSSIP_VERIFY` on, `MAX_DELINQUENT_SLOTS` 15 — which is
what those worlds ran; the v0.7 wizard writes 24.

**Slot time.** Every seconds figure below was measured at **2.5 slots/s** (400 ms slots — the rate
the code's derivations assume, e.g. `N_HEAD = (MARGIN_ELAPSED − 1) × 5/2`). Mainnet **measured ≈ 3.7
slots/s** on 2026-09-26 (265–283 ms per slot: `getRecentPerformanceSamples` on the public
mainnet RPC, ten 60 s samples of 212–226 slots — re-run it to check), so the slot boundaries are the stable facts: the own
bank's delinquency rule is 128 slots (≈ 51 s at 2.5/s, ≈ 35 s at 3.7/s); *finalized* trails
*processed* by 32 slots (≈ 13 s / ≈ 9 s); `getHealth`'s distance is 128 slots; `N_HEAD` is 22 slots
since 6.3.1 (25 before: the mono clock's < 1 s truncation is now budgeted out of `MARGIN_ELAPSED`) —
8.8 s at its assumed rate, ≈ 5.9 s on today's mainnet: **stricter** than its derivation (more blind
reads — availability, never a take). A count of slots is only as many seconds as the cluster's rate
makes it. Since 6.3.1 watchdog-elapsed's `[elapsed-rate]` layer measures **one** head — the spare's own
confirmed head, sampled on the take path — at two **times** across its silence span, and abstains
(blind) when that head **averaged** less than 2.5 slots/s over the span (`2·Δslot ≥ 5·(Δt + 1)` over
at least 24 s — the truncating clock makes Δt uncertain by 1 s). (The two heads of one evaluation — the
payload's cluster-max and the own processed head, ≤ 1 s apart — give a lag, not a rate.) That narrows
the slow-cluster residual; it does **not** retire it (6.3.1 fix round 1 retracts "at a mint `N_HEAD`'s
slots are never more than `MARGIN_ELAPSED − 1` seconds of chain" and "the slow-cluster residual is
retired"). The layer does not bound: a **slowdown late in the span** (`N_HEAD`'s slots are counted at
the rate of the last ~22 slots, which a ≥ 100 s average does not bound); a **shrinking own lag** (a
spare catching up adds the lag it sheds to Δslot); a **confirmation hold at the anchor sample** (the
held slots add to Δslot — the `ELAPSED_RATE_MIN_SPAN` derivation budgets the 22-slot hold at the latest
end, the abstaining direction, and never at the anchor end). **The slow-cluster residual, named** —
executed on this build's real loop (the review panel's worlds, re-run; each cell below a harness measurement on a v0.7 development build, not pinned by a test, except the smooth heads' "never" at 2.0 and 2.5 slots/s, pinned by `tests/test_own_view.sh`, check (4e)), a dead holder unless said:

- 2.0 slots/s, the spare 30 s (60 slots) behind and catching up over t115–t175: PROVEN, and the 6.4
  gate emulation's take, at t221 ("254 slots in 100 s"); the same chain with a smooth head reads SLOW
  OWN HEAD from t191 and never mints; a constant lag reads STALE REFERENCE and never mints;
- 1.5 slots/s, 80 s behind, catching up over t190–t270: PROVEN at t296; smooth: SLOW from t216, never;
- 2.35 slots/s with the confirmed head held 24 slots behind processed over t66–t90 (the anchor
  sample): PROVEN at t176; smooth: never;
- exactly 2.5 slots/s with the confirmed head held 12 slots behind processed (10 more than usual) around
  the anchor sample: PROVEN at t171 (`MAX_DELINQUENT_SLOTS` 0) / t126 (15) — the 6.3 build's times;
  smooth: SLOW OWN HEAD, never;
- 3.7 slots/s, then from t120 1.0 (or 1.7) slots/s, honest tiers 20 s (12 s) late, the holder resuming
  at t146: PROVEN and gate-accepted at t151 ("287 slots in 100 s" / "308"), the holder voting 5 s —
  **only the own-view veto holds the take** (VOTING at t151); with the veto neutered it is taken at
  t151; the 6.3 build mints and takes at t151; at a constant 3.7 slots/s the same view never mints;
- 3.7 slots/s, then from t140 1.25 slots/s, honest tiers 16 s late, the holder resuming at t142: PROVEN
  and gate-accepted at t157 ("351 slots in 106 s" — 21 slots are 16.8 s of lag at the current rate,
  against the 9 s budget), the holder voting 15 s — only the veto holds (VOTING at t157; the own
  finalized bank first shows the holder at t168); the veto neutered → taken at t157;
- 3.7 slots/s until t85, then 0.6 slots/s, honest tiers 34 s late, `MAX_DELINQUENT_SLOTS` 15, the holder
  voting again from t89: watchdog-elapsed mints at t121, 32 s into the renewed voting; the gate
  emulation's take is withdrawn by the veto (VOTING at t121).

At 1.5 slots/s `N_HEAD` is 14.7 s of chain against the 9 s budget: measured silence can overstate true
silence by ~15.7 s, so the 100 s floor admits a proof at a true silence of ~84 s < W + B = 90 s (by
arithmetic; no live-holder mint was built at that rate). The layer's own cost, named: a **smooth** own
head at exactly the assumed 2.5 slots/s is not certified — the provider abstains there (the 6.3 build
minted at t171; 2.525 slots/s t171 → t181; 3.7 slots/s t151 → t151; `test_own_view` (4e)). The 2.5 bound
is itself 0.2 s stricter than `N_HEAD`'s derivation needs (22 slots in 9 s is ≈ 2.44 slots/s); the review's
derived-bound alternative, which mints there, inherits the late-slowdown gap too — the reviewer's call.
Measured at 3.7 slots/s, the timing race below opens its episode at t45 instead of t65 and takes at
t105 instead of t125; since 6.3.1 its veto boundary is the confirmed view's (t104 vetoed, t105 — the
take's own second — taken), where the 6.3 build's was the finalized lag's 32 slots (t96 vetoed, t97
taken after 8 s).

| Input | What reads it on the take path |
|---|---|
| **the spare's own node** (`LOCAL_RPC`) | Tier-1 health (`getHealth`); the own-bank delinquency check that opens the episode and fills the 7-of-10 window (`getVoteAccounts` at *finalized* — agave's default commitment, spelled out in every request body since 6.3.1 — and, when `MAX_DELINQUENT_SLOTS` > 0, a separate `getSlot` reference, also finalized, read FIRST (6.3 fix round 2): any gap between the two answers — a pet, a stall, a slow read — can only make the holder look MORE current, failing toward NOT opening an episode. Read after the payload, as before, the gap pushed a current holder toward "delinquent": a 3 s reference + a 7 s pet read a holder voting every slot as "Latency 25 > 15", and an armed spare took that live holder at t577, measured); since 6.3.1 a not-delinquent answer of that check inside an open episode restarts the takeover countdown and watchdog-elapsed's silence — on POSITIVE evidence only since its fix round 1: the holder in agave's `current` list, a canonical reference with the holder within the threshold, or its `lastVote` advancing above the episode's maximum; a failed or non-canonical reference is not evidence; the **own-head samples** (`getSlot`, *confirmed* — one per cycle of an open episode, one before each external read of the take cycle (fix round 1) and one at the head of each take function); the **own-view veto** at every take (one `[getSlot, getVoteAccounts{votePubkey}]` batch at *confirmed*, `curl -m 2`, after the fresh re-check); watchdog-elapsed's head cross-check (`getSlot`, *processed* = the tower's vote bank) and its rate layer (the own-head samples); the local identity that selects the take branch (the admin socket's contact info; `getIdentity` on frankendancer) |
| **`TIER2_RPC` / `TIER3_RPC`** | external confirm (`TIER2`'s `MAX_DELINQUENT_SLOTS` latency verdict re-reads the holder's `lastVote` AFTER its reference before it can confirm — 6.3 fix round 2); the vote-FROZEN observation, its pinned first sample and the freshness seam they write; the mutation-edge re-check; the gossip advisory (logged, never a gate); the fast-path timer skip (`peer_has_relinquished`, `getClusterNodes` — only with `WITNESS_FASTPATH=true`, default off: it skips the remaining delay, never Gate 2 or 3); watchdog-elapsed's silence — on **every** configuration; G2's two vantages **on the default configuration** |
| **`G2_VANTAGE_A` / `G2_VANTAGE_B`** pinned elsewhere | G2 only |
| **the pairing token** | the proof-gate posture; the derived floors (`elapsed_floor`, `N_HEAD`); watchdog-elapsed's registration, and its re-classification at every evaluation and every serve of a standing verdict |
| **the spare's monotonic clock** | the re-take lockout, the cooldown, the takeover delay and its anchor, the observation-span floor, `VOTE_LIVENESS_MIN_INTERVAL`, `EXTERNAL_CONFIRM_THROTTLE`, the fast-path stagger floor, G2's hold, the silence floor, the proof age edge |
| **the state file** (`STATE_FILE`, stamped with `BOOT_ID`) | the re-take lockout and the cooldown across a monitor restart (a mono stamp is honored only within the boot that wrote it) |
| **the spare's wall clock** | G2's cluster-time freshness compare (±25 s) — no other gate on the take path (alert throttles aside) |

**Where composition adds nothing: any two checks in the `TIER2`/`TIER3` row.** An active,
protocol-aware intermediary in front of those two endpoints — one that proxies the tip live while
freezing the staked account's `lastVote` — supplies, in one capability, the external confirm, the
vote-FROZEN observation and a clean mutation-edge re-check. The tip guard does not stand in its way:
it compares the reference tip against the **pinned first sample's** tip and the frozen path never
re-bases it, so it catches a freeze only **at or before** that pinned sample — a naive, whole-body
freeze that begins after the pin passes it too (measured with tiers frozen together with the spare:
frozen before the pin → held on both paths; after it → taken on the 6.3 build, and since 6.3.1 held as well — the own-view
veto reads the frozen confirmed head BLIND at t125, and armed nothing mints; both pinned by `tests/test_elapsed_provider.sh`,
check (11i)). Two instances matter for the proof gate.

**The G2 instance — on the default configuration.**
The standing condition, in the words the ceremony and the daemon log print verbatim: *G2 and vote-liveness SHARE VANTAGES: one compromised vantage supplies BOTH halves of the double-sign condition — a false verified-demote proof AND a false-frozen vote observation — so the proof gate's additivity does NOT hold on this host.* Mechanically: G2 defaults
`G2_VANTAGE_A`/`G2_VANTAGE_B` to `TIER2_RPC`/`TIER3_RPC`, and every vote-liveness reader in the
daemons iterates exactly those two endpoints (`for rpc in "$TIER2_RPC" "$TIER3_RPC"`). On such a
host the two halves named above are **not independent**: the same active, protocol-aware
intermediary that splices `getSlot`/`getClusterNodes` into a false G2 proof can equally proxy the
tip live while freezing the staked account's `lastVote` into a false-frozen vote observation. One
capability supplies both halves, so the composition adds nothing and the G2 section's residual 2 is
**unbounded by it**. Measured, on a spare cut off after the episode opened (P1b below) with G2 on the
default vantages: the forged flip proves verified-demote and the gate accepts it at t132, the holder
voting for 42 s — since 6.3.1 the own-view veto reads the cut-off spare's own head not advancing (BLIND)
and withdraws the take; the 6.3 build mutated at t132 and the promoted spare's own H1 self-fence (its
local confirmed slot frozen ≥ 30 s) gave the identity back at t168, 36 s after the take. The proof and
its acceptance still happen: on shared vantages only the veto stands between them and the take.

This is **not** refused, deliberately: most operators run exactly two RPCs, and refusing to arm
would trade a named residual for no spare at all. It is **measured and stated**: `failover arm`
compares each vantage against each tier — by normalized URL, by host, and by resolved address set
where a resolver exists — and prints which vantage matched which tier by which comparison, the
consequence, and the fix, both at precondition P6 and again in the end-of-summary; the armed
daemon repeats a URL-level version of the same statement as a startup `WARN` (it does no DNS — the
arm owns resolution, so a shared vantage hiding behind two hostnames is visible at the arm and
invisible to the daemon).

**The way back is a third endpoint in a separate failure domain:** point `G2_VANTAGE_A` and/or
`G2_VANTAGE_B` in `failover-standby.env` at an RPC run by a *different operator* — not another
hostname or another API key for one you already use — and re-run `failover arm`. The arm then
prints the measured "vantages are SEPARATE from the vote-liveness tiers" line, and the additivity
statement of the G2 section becomes load-bearing again — **for G2's path only** (every runtime
remedy text says so). It does not do that for watchdog-elapsed, next.

**The watchdog-elapsed instance — on every configuration.** watchdog-elapsed has no vantage of its
own: it measures the holder's silence through the same liveness sampler the take path reads, so its
silence and the take path's vote-FROZEN observation are **one observation, read twice** — coupled
more directly than G2's default case, and with no configuration that separates them. The
intermediary above supplies the elapsed floor's silence and the FROZEN verdict together; the
provider's head cross-check does not change that (the intermediary proxies the head live, and lag is
what that check measures — splicing is not). What watchdog-elapsed adds is attested **time** — the
pairing token's bound (W + B) on how long a holder whose fence works keeps signing once it is in a
failure that fence covers — never a second **witness** that the holder is silent. So on a host with
separately pinned G2 vantages the gate's additivity holds for G2's path and **not** for the elapsed
path: through watchdog-elapsed the false-frozen view, held for `elapsed_floor` (100 s at the shipped
token bounds — longer than the un-armed timer's 60 s, by the floor's own minimum), is the whole
forgery. Its silence clock starts at the episode's first observation and restarts at every
**stamped** blindness — a cycle in which the take path tried to observe the holder and could not.
Stretches nobody tried to observe are not stamped (with `[elapsed-rate]` neutered at the worlds' 2.5
slots/s: both tiers down t80–t120, inside the delay → the proof still mints at t171; outages overlapping
take-path cycles restart it — mint at the outage's end + 100 s; the shipped provider at 3.7 slots/s, the
same rule: t60–t100, inside that rate's delay → t151 as with no outage, t100–t150 / t140–t170 → t250 /
t270 — `test_elapsed_provider` (12h)); `lastVote`'s on-chain monotonicity and the final same-vantage
read cover them. A host
suspend or VM pause that the uptime clock counts (`/proc/uptime` includes suspended time) likewise
meets the floor with no observation in between and ends on one post-resume read. The standing
verdict is served only while the stored token still licenses it — re-classified at every serve; a
token removed, rotted, turned page-only or re-paired withdraws it at once, and a token adopted
mid-episode restarts the silence — and never after `PROOF_MAX_AGE`. "Adopted" means ANY change to the
stored token FILE (6.3 fix round 2): the adoption is keyed on its full classified line (gen, bounds,
fence, host, crc) and on the stored file's identity (inode, size, change time), so a new gen, a same-gen
re-pair with other bounds, another host's token with the same bounds, and a rewrite back to the same
bytes that no evaluation saw are all new adoptions (measured: a same-gen re-pair to a lower floor at
+121 s proves no earlier than +221 s; before, it proved at +121 s). A **symlinked** token never proves
(6.3 fix round 4): the provider answers *cannot* — "the pairing token is a symlink — store it as a
regular file, as `failover arm` does" — and the startup posture and the status line say so every
interval. No single file identity covers a link: keyed on the link itself, every rewrite of its target
is invisible (a flap proved at +100 s before fix round 3); keyed on its target (`stat -L`, fix round 3),
a link re-pointed away and back is invisible at any spacing (it proved at +100 s there). `failover arm`
always stores a regular file (tmp + `mv -f`, which replaces a link). A dangling link or a link loop at the
token path never proves either: it fails the token classification first ("no pairing token stored" at
startup; after registration, the step's "token no longer classifies ok"). The same holds one level up (6.3
fix round 5): a **symlinked state directory** re-pointed away and back leaves the token file under it
untouched — it proved at +100 s on every earlier tree — so a token whose directory does not canonicalize
to itself (`PROOF_STATE_DIR` reached through a symlink anywhere on its path, or spelled other than its
resolved path) never proves either: *cannot*, "the pairing token's directory is reached through a
symlink — point PROOF_STATE_DIR at the resolved path", on the same three surfaces (the provider's
reason, the startup posture, the status line). The availability cost, by design: **a symlinked state
directory disables watchdog-elapsed until `PROOF_STATE_DIR` is pointed at the resolved path** (and the
monitor restarted to read it; `failover arm` refuses such a directory, `REFUSE[STATE-dir-symlink]`,
instead of writing through the link). Not visible, for the regular file: a rewrite back to identical bytes
within one ctime granule — a kernel tick on ns-timestamp filesystems, 1 s on ext4 with 128-byte inodes,
ext3 or HFS+ (the inode number does not help: ext4 recycles it across a tmp+mv); and the state
directory's contents swapped away and back between two steps — by a rename, a transient symlink or a
mount: the key sees only the token file's identity, and it proves at +100 s on every tree, this one
included (a documented residual, `test_elapsed_provider` (3l-R5a)).

**Where composition does add an independent input — and how much.**

1. **G2 on separately pinned vantages** (the way back above): a different operator's RPC is an
   input the `TIER2`/`TIER3` intermediary does not control.
2. **The spare's own bank.** `LOCAL_RPC` does not traverse `TIER2`/`TIER3`, so no intermediary
   there can splice it. Since 6.3.1 it is used twice, on two commitments — **the slow reliable view
   triggers, the fast one vetoes**:
   - the **finalized** bank is the per-cycle entry gate (the own-bank delinquency check that opens
     the episode), and inside an open episode its "current" verdict now **re-anchors the countdown**
     (a full `TAKEOVER_DELAY` after the last such cycle) and restarts watchdog-elapsed's silence;
   - the **confirmed** view is a **mutation-edge condition**: on every take path the own-view veto (one
     bounded `LOCAL_RPC` read after the fresh re-check — [the spare's own view](#the-spares-own-view-v07-block-631))
     is the last read before the Alpenglow stop, which withholds the take of an unarmed spare (the default)
     and the primary's re-take; on an armed spare the stop makes one more bounded `LOCAL_RPC` read, the
     readiness margin's `getSlot` *finalized*, and that is the last `LOCAL_RPC` read before `set-identity`.

   **Finding 1 (6.3) — the own bank did not bound the exposure; since 6.3.1 it does.** In 6.3 the own
   bank was read once, at the take cycle's start, at finalized, and a "current" verdict vetoed that
   cycle only: a holder that resumed voting was taken over unless its votes reached the finalized bank
   before that read, and the exposure was the finalized lag (32 slots) PLUS every tier read (and, armed,
   every pet) between that read and `set-identity` — Σ. Measured then, the tiers as the intermediary
   (the D0 worlds, `test_elapsed_provider` §11): resumed at t113 → taken at t125 after **12 s**; the
   intermediary also controlling latency → taken at t147 after **34 s** (`GOSSIP_VERIFY=true`: t175 /
   62 s; `TIER2` blackholed: t182 / 69 s); armed with every pet 7 s → Σ = **50 s** (22 s of reads +
   28 s of pets), a holder resumed at t477 taken 62 s into its voting; an HONEST tier 40 s / 10 s
   behind reproduced the race (taken after 12 / 9 s); the armed provider could mature first (t159 →
   taken at t171 after 12 s); the intermittent holder (one vote at t40 its own bank saw, current
   t53–t59) was taken at t80 un-armed and at t126 armed — "100 s of silence" overstating the true
   silence by 14 s. **Measured now, the same worlds:**
   - zero latency: resumed at t113 → the veto reads it VOTING in the confirmed view at t125 — held;
     the boundary is the veto's own read: t124 vetoed, t125 (the take's own second) taken, **0 s**;
   - the intermediary controlling latency: the take still lands at t147, and the veto reads last —
     t146 vetoed, t147 taken, **0 s** (`GOSSIP_VERIFY=true`: vetoed at t175; `TIER2` blackholed: the
     re-check — the 6.3 build's one sequential call — waits out `TIER2`'s 10 s timeout and then reads
     `TIER3` (9 s here), and no own-head sample may sit inside that span, so none is younger than 19 s at
     the veto: vetoed BLIND at t182, and a dead holder behind that latency is **never taken** — residual 7
     of the own view, introduced by 6.3.1's own-view veto (the 6.3 build, with no veto, takes it; a
     re-check that reads the pinned `TIER3` alone, or both tiers at once, takes it too — at t172 / t173 —
     and takes a voting holder elsewhere: neither is in this build);
   - **armed, the exposure left is the veto's own pet** — the one op between the veto's snapshot and
     `set-identity`: with every pet 7 s and prompt tiers the veto reads at t609 and the take lands at
     t616 (fix round 1: t602 / t609; t574 / t581 in the first 6.3.1 build: the take cycle's added
     own-head samples cost a 7 s pet each at this bound-counting); resumed at t608 → vetoed, at t609 →
     taken after **7 s**. The 6.3 Σ
     world itself (the splicer at `curl -m` − 1 s AND 7 s pets) never takes now, not even a dead
     holder: every veto is BLIND (the pre-take sample is 23 s old by the veto read: its pet, the
     re-check's 9 s read and its pet) — availability at the house bound-counting, where a real pet is a
     datagram;
   - honest tiers 40 s / 10 s behind: t113 / t116 vetoed VOTING (were taken after 12 / 9 s);
   - armed (with `[elapsed-rate]` neutered — it abstains at the worlds' 2.5 slots/s): the proof
     matures at t171 and the veto reads the t159 resumption VOTING — held;
   - the intermittent holder: the take waits a full delay from the last own-bank "current" cycle —
     **t119 = t59 + 60** (was t80); armed (rate layer neutered) the mint waits a full floor —
     **t159 = t59 + 100** (was t126); the shipped provider abstains there at the worlds' smooth
     2.5 slots/s (*Slot time*).

**Cadence residual (documented, 6.3 fix round 2).** The episode window opens, triggers and closes on
a COUNT of cycles (7-of-10; "mostly clear"), while the own bank's view of a holder vote is a matter of
TIME (a vote reaches the finalized bank 32 slots after it lands — ≈ 13 s at 2.5 slots/s). So any change
in how long a cycle takes — a pet that costs time, `CHECK_INTERVAL`, read latency — re-phases vetoes
and window closes, both ways, on every tree (the first 6.3 build included). The proof's re-mint cycle
(`PROOF_MAX_AGE` from `observed_at`) is phase too. Measured over a 1,115-world sweep against the
build before fix round 2: the own-bank reference read that round moved to before the payload (at
`MAX_DELINQUENT_SLOTS` > 0) re-phased 18 takes 1–8 s sooner and 49 later; moving `observed_at` back
10 s re-phased 43 takes sooner and 55 later — 22 of them takes where the previous build vetoed, as
that build takes the same family's holders at other resume instants.
That reference read is **moved on every check that reaches the latency compare, and ADDED only on the
checks the payload ends early** — the holder listed delinquent, the RPC unreachable, or no `.result`
— not "added to every check": measured, a healthy live holder's steady-state read multiset is
identical to the previous build's (80 = 80 `getSlot` over 40 cycles; only the getSlot/getVoteAccounts
order changes). The detection cost of a dead holder is **0 s at loopback latency** (the episode opens
on the same cycle as before) and **up to one cycle later when the LOCAL reads cost ~2 s each**
(one extra loopback read, plus a pet on armed units, per listed-delinquent or unreachable cycle). The
`TIER2` latency re-read adds an **external** `getVoteAccounts` only when TIER2's latency verdict fires
on a not-yet-listed holder (alive-but-lagging or intermittent); for a holder already delinquent since
the episode start `TIER2` lists it and never re-reads. Measured in one world (the
holder's one vote at t141, `TIER2` 10 s late during t73–t118, `MAX_DELINQUENT_SLOTS`=0, an armed
spare on the shipped timer path): pets that cost nothing take at t125, 1 s pets at t271, 2 s pets at t274
(fix round 1: t270 / t272 — fix round 2's take-cycle samples re-phased it, and fix round 3's restored re-check
leaves it there; the first 6.3.1 build: t272 / t268 — its fix round's per-read take-cycle samples re-phased it; 6.3:
t254 / t218; the first 6.3 build: t152 / t284); with free pets, `CHECK_INTERVAL` 4 / 5 / 6 takes at
t138 / t125 / t126 on every tree. On a real host a pet costs
milliseconds, far below RPC jitter: the class is the phase, not the pet. It flips when the
episode-close rule becomes time-based (the "mostly clear" window spanning at least the own bank's
visibility period for a vote) — a reviewed change, not in this build (`test_elapsed_provider` (13f)).

**A partitioned or lagging spare.** Agave's `getHealth` (v4.2.1, `rpc/src/rpc_health.rs`) compares
the node's own optimistically confirmed slot with the latest optimistic slot its **own blockstore**
has observed (through replay and gossip), at a 128-slot distance; it never consults `TIER2`/`TIER3`,
and neither does Tier-1 (its `getSlot` is logged, never compared). Measured:

- **Finding 2 (6.3) — partitioned AFTER the episode opened** (cut off, or on a minority fork): the
  frozen bank keeps its delinquent verdict and `getHealth` stays ok (the blockstore learns nothing
  new). In 6.3 **no spare-side gate held on the timer path** — taken at t125 with the holder voting
  since t90 (P1b); armed, watchdog-elapsed refused only against a LIVE view, and with **co-frozen
  tiers** (partitioned together, after the pin) it MINTED and the proof-gated take mutated at t171,
  81 s into the holder's voting; forged G2 on the default vantages was accepted and taken at t132.
  **Since 6.3.1 each is held**: the veto reads the spare's own confirmed head NOT advancing past its
  sample of at most `OWN_HEAD_H` (16 s) ago → BLIND (P1b at t125; the co-frozen spare at t125; the
  forged-G2 take at t132 after the gate accepted it); armed, `[elapsed-rate]` reads the frozen own head
  at 0 slots/s → no mint (SLOW OWN HEAD from t171), and with that layer neutered the veto still refuses
  the minted proof's take — two refusals on ONE input (the spare's own confirmed head), not two
  independent ones: the review's catch-up world passes both together (*Slot time*). A **dead** holder behind such a partition is not
  taken either (availability, correctly: a partitioned spare cannot testify). What is left is the
  exposure below `OWN_HEAD_H` — a spare cut off within ~15 s of the veto read still passes ([the
  spare's own view](#the-spares-own-view-v07-block-631)). A spare cut off *before* any episode opened
  (P1a) never opens one, even for a dead holder: a silent availability loss, no page (unchanged);
- **on a minority fork that PRECEDES the episode**: held — the own bank's finalized read shows the
  holder current (a minority fork does not finalize), and so would a read at *processed* (the vote
  bank freezes within ~8 votes of the fork) or *confirmed* (optimistic confirmation needs 2/3). If
  the supermajority's gossip still reaches the spare, `getHealth` reports it behind and Tier-1 holds
  as well. A fork that begins after the episode opened is Finding 2;
- **replaying behind**: up to 128 slots behind reads ok, and every own-view read lags with the spare's
  replay — including the veto's. 40 s (100 slots) behind: a holder resumed at t95 is held by the
  finalized own bank; t115 (the 6.3 build: taken at t165 after 50 s of voting) and t124 are vetoed
  VOTING at t165; **t125 is taken at t165 after 40 s** — the veto testifies about the chain as of the
  spare's own replay lag, up to the 128 slots `getHealth` admits at the take cycle's Tier-1 check (≈ 51 s
  at 2.5 slots/s, ≈ 35 s at 3.7) — a named residual of the veto. Armed, watchdog-elapsed refuses such a spare (stale reference):
  it cannot prove by time while its own bank lags a live view by more than `N_HEAD`.
  **Tier-1 is the node's own health verdict (6.3.1, tightened in its fix round 1).** Agave's `getHealth`
  reports "behind" only when the node is MORE than its own `--health-check-slot-distance` behind
  (default 128), so every "behind" report means the node is already past that distance: Tier-1 treats
  EVERY such report as not ready: Tier-1 is ready iff `getHealth` answers ok, and `LOCAL_HEALTH_MAX_BEHIND`
  enters no decision (fix round 2 — the first texts' "effective = min(configured, the distance)" named the
  clamped variable, which nothing reads: below the distance the threshold is the distance). A configured
  value above the distance (read from the validator's command line, `--health-check-slot-distance`, else
  agave's 128) is clamped at startup with a loud WARN; one at or below it has no effect (an info line below
  it; silence at it — the default 128 at agave's default distance) — it
  cannot tighten Tier-1, because `getHealth` reports no lag inside the distance. The lagging-spare exposure
  (the own view's residual 2) is bounded only by the validator's own `--health-check-slot-distance`, at the
  take cycle's Tier-1 check (a lag that grows during a slow take cycle is not bounded by it). Measured:
  unclamped, 200 widened Tier-1
  (a spare 150 slots behind took over at t185, 35 s into the holder's renewed voting — now not ready from
  t0, no take); the first 6.3.1 build's clamp to 128 still let a node run at distance 64 through — a
  spare 44 s (110 slots) behind took a holder resuming at t130 at t170, 40 s into its voting (t140: 30 s)
  — now held (the 6.3 build, whose default tolerance was 100 slots, held this world too; the rule now
  is never looser than it at any distance: a "behind" report is never ready).

**What the elapsed head cross-check does and does not see.** It is two-sided against the spare's own
bank (`getSlot`, *processed* — the tower's vote bank): a view more than `N_HEAD` slots behind that
bank reads blind (a lagged fleet), and that bank more than `N_HEAD` behind a live view reads blind (a
stale reference — the cut-off or lagging spare above). Both cost availability, never a take. It does
not see the bank and the view lagging or frozen **together** (Finding 2's co-frozen form — since 6.3.1
the frozen case is refused by `[elapsed-rate]`, which reads a frozen own head at 0 slots/s, and by the
veto; a bank and view lagging together but advancing still pass it), a bank at
the same height on another fork (the compare is on slot numbers), or an intermediary that proxies the
head live (it passes by construction). The head is read after the payload, and the bank moves while
the time between the two answers runs: that time deflates the bank-behind side, so a bank lagging a
live view by up to `N_HEAD` + (slot rate × that time) still passes — the hidden lag. Since 6.3 fix
round 2 the provider stamps the sampler's return and the head read's completion and answers BLIND
when the head landed more than `ELAPSED_HEAD_GAP_MAX` = 1 s (measured on the truncating monotonic
clock; < 2 s true) after the payload. Not stamped: the payload read's own pet and the sampler's parse
(~0.11 s measured on the test box, a 2,001-account payload). The time between the answers is
therefore under 2.2 s on a healthy host (a pet is one datagram — 4 ms measured) — a hidden lag under 6 slots at
2.5 slots/s and under 9 at 3.7 — and under 9.2 s with the payload's pet stalled at its full 7 s:
under 23 slots at 2.5/s, under 35 at 3.7. (The text before this round said "≤ 7 s, ~17 slots"; it
missed the head read's own `curl -m 5` + pet, which nothing bounded: with every read at its bound and
every pet 7 s, the pre-fix tree minted with the spare's bank 50–55 slots behind the view — twice
`N_HEAD` (25 then). That world now reads blind.) The stamps bound only the part **after the payload's
delivery**. The sampler's answer is computed at the server at request time and arrives up to its
own `curl -m 10` later, so the view it reports is a snapshot up to that much older than the arrival
the stamp records: a hidden lag of the slot rate × (the payload's snapshot → its delivery), up to
25 slots at 2.5/s and 37 at 3.7. This is only reachable when the view itself is stale-on-arrival —
a slow or early-snapshot external provider — which is exactly the **bank and view lagging together**
residual above; a live-and-current view carries a snapshot within its transfer time. It is a
**documented residual**, not bounded by `ELAPSED_HEAD_GAP_MAX` (that stamp is taken at the answer's
arrival, not its snapshot): a provider that snapshots getVoteAccounts at request and delivers 9 s
later, with instant free pets, mints with the bank 44 slots (≈ 18 s) behind the live chain — `N_HEAD`
(22 since 6.3.1; 47 = 25 + 22 before) plus 22 hidden at 2.5 slots/s (measured; pinned as a DOCUMENTED
RESIDUAL in `test_elapsed_provider` (5l), with the snapshot-at-delivery control minting only up to
`N_HEAD`). Bounding it would need the sampler to stamp before its own call and treat (head answer −
payload request) as the gap, which fails toward blind on every slow tier; deferred with the gate's
wiring (6.4).

**watchdog-elapsed's own cost, and its verdict's age.** The provider reads nothing below its floor and
nothing while a minted verdict stands (only the token's re-classification per step: a local file read +
cksum, ~20 ms measured), and runs at most one paced evaluation per cycle — its worst added gap is 57 s
at the house bound-counting (the sampler's two reads at their `curl -m 10` bound with a 7 s pet each,
the own-head sample fix round 2 puts between them — `curl -m 2` + a 7 s pet — the head read and its
pet, parse glue), every read petted. Its verdict carries `observed_at` = the evaluation's START, so its
worst MINTING evaluation is 44 s old at the mint and 83 s at the mutation edge by 6.1's
acceptance→mutation arithmetic (both pinned by `tests/test_elapsed_provider.sh`, check (12c-tail); 93 s with 6.3.1's veto
read in that span — its worst 10 s added; 35 / 74 / 84 s before fix round 2's sample — its 9 s taken out; these four by
arithmetic, not pinned by a test): it does not
converge under `PROOF_MAX_AGE` (50 s) — the edge refuses it (availability, never a take), and 6.4
decides (per-provider ages). The healthy path is ≈ 8 s at the edge.

### The spare's own view (v0.7, Block 6.3.1)

The reviewer's principle for this slice: **trigger on the slow reliable view (finalized), veto on the
fast one (confirmed).** The spare's own node (`LOCAL_RPC`) is the one input no `TIER2`/`TIER3`
intermediary can splice (*Shared vantages* above); 6.3.1 makes it testify at every take, and every
piece is **veto-only** — it can turn a take into a hold, never the reverse.

- **The detection reads say `finalized`, spelled out.** Every `getVoteAccounts`/`getSlot` request body
  in both daemons now carries an explicit commitment in `params[0]` (a census test parses every RPC body
  and fails on any that does not). The detection reads — the standby's own-bank check and its reference,
  the `TIER2`/`TIER3` confirm — say `finalized`, which is agave's default when a request carries none, so
  the change is behavior-neutral **by D0.1 (the agave source)**: agave v4.2.1 `rpc.rs` resolves a missing
  commitment with `unwrap_or_default()`, and the `CommitmentConfig` default is `Finalized`. (The census
  test's commitment-aware stub is built on that reading, so it restates it rather than measuring it.)
- **The own bank's "holder voting" restarts the countdown (D2).** Inside an open episode a LOCAL own-bank
  read with **positive** evidence of the holder voting — the holder in agave's `current` list (at
  `MAX_DELINQUENT_SLOTS`=0; at 15 the own-bank check applies its latency threshold, so a holder 20 slots
  behind in `current` is not this evidence — fix round 2, the delta review's CK-7), a canonical
  `MAX_DELINQUENT_SLOTS` reference with the holder within the threshold, or (fix round 1) its `lastVote`
  ADVANCING above the highest the own bank showed this episode — re-anchors the takeover countdown (a
  fourth anchor input of its own, kept apart from the `TIER2`/`TIER3` re-anchor so logs and tests can tell
  which stream moved it) and restarts watchdog-elapsed's silence; it resets with the episode at every
  close. No take for a full `TAKEOVER_DELAY`, and no mint for a full floor, after the last such read —
  the `WITNESS_FASTPATH` skip included (fix round 1: a presented relinquish flip skips the first-delinquent
  timer, never this one). Measured: the intermittent holder t80 → t119; armed, with `[elapsed-rate]` out
  of the way, t126 → t159; the fast path's forged-flip world t66 → t119. **Fix round 1's two corrections,
  red first on the first 6.3.1 build:** (R1) at `MAX_DELINQUENT_SLOTS` > 0 a resumed holder whose votes
  land more than that many slots behind the finalized reference was folded into the episode maximum with
  no stamp — the D0 race class taken again (the holder voting over t40–t50, each vote landing 20 slots
  behind the tip, `MAX_DELINQUENT_SLOTS` 15, 2.5 slots/s: taken at t75, 25 s after its last vote — now
  held to t123, a full delay after the last advance the own bank saw, t63; at 3.7 slots/s with votes over
  t40–t61 t70 → t130; armed at 3.7 the mint t117 → t171); an advance now stamps, and the veto also reads the holder VOTING whenever
  agave's `current` list holds it (the 128-slot rule), whatever `MAX_DELINQUENT_SLOTS` is. **R1's cost
  with HONEST tiers, named (fix round 2 — the delta review's DAV-3; its figures: harness measurement on a v0.7 development build, not pinned by a test):** a holder that voted into the episode
  is taken one more `TAKEOVER_DELAY` later than on the 6.3 build and the first 6.3.1 build, which were already safe there — the
  own bank (finalized) sees the holder's last votes later than the processed tiers, so its advance stamp
  re-anchors later, and the take cycle after the tiers' own re-anchor finds the fence's pin stale: measured
  at `MAX_DELINQUENT_SLOTS` 15, each vote landing 20 slots behind, dead afterwards — voting until t149:
  t255 → **t282 (+27 s)**, 3.7 slots/s t250 → t278 (+28), the wizard preset t252 → t282 (+30) / at 3.7
  t249 → t278 (+29), armed at 3.7 t290 → t318 (+28); voting until t100: t195 → t233 (+38), 3.7 t190 → t229
  (+39); the review's L1 (a) world (votes over t40–t50): t135 → t183 (+48), 3.7 t130 → t179 (+49), the
  wizard preset t132 → t183 (+51); at `MAX_DELINQUENT_SLOTS` 0 none (t270 / t250 on every build) — all
  with prompt tiers. With a slow tier the take cycle that finds the pin stale is longer and the cost grows
  (fix round 3 — the delta review of fix round 2, AV2-8): `TIER2` 5 s late, voting until t149, t230 → t307
  (+77); the L1 (a) world with `TIER2` 5 s late t160 → t208 (+48), with `TIER3` down t135 → t183 (+48; fix
  round 2's concurrent re-check: t193). No veto fires (the D2 stamps are log lines; armed at 2.5 slots/s
  the rate layer abstains on every build since 6.3.1, unrelated), but one page does: the armed 3.7 slots/s
  world pages takeover starvation at t310 before its take at t318 (the 6.3 build, taking at t290, does not
  — fix round 2's text said no page fires). The anchor's time base is NOT changed; the options are the reviewer's: stamp
  D2 at a VOTE-TIME estimate — the second the own head reached the advanced `lastVote`'s slot, from the
  own-head samples — instead of the read time, with its seconds-mapping question (the first sample at or
  past the slot is never earlier than the vote; interpolating between samples can be, and a lagging own
  head moves every mapped second later but still earlier than the read); or the review's own: reset the
  `TIER2`/`TIER3` fence pin when D2 stamps inside an episode (veto-neutral — the own-bank stamp already
  holds the take). (R2) a FAILED
  or non-canonical reference with the holder not listed stamped "holder voting" and delayed a dead
  holder's take silently (measured +15 to +39 s: t80 → t100–t115; the wizard preset t81 → t120; armed at
  3.7 slots/s t121 → t140); now it stamps
  nothing — the 7-of-10 window still records it as not-delinquent, as in the 6.3 build — and its log line
  names the read failure, never "holder voting". **The cost, measured on both presets:** the 7-of-10
  window existed to tolerate a *flickering* own bank; now every positive answer restarts the countdown,
  so a DEAD holder behind an own bank that shows it current once every P seconds is taken only after a
  flicker-free `TAKEOVER_DELAY`: P = 30 s → **never taken** — the hold is loud: the starvation page fires
  at the episode's start + 300 s (t365 at `MAX_DELINQUENT_SLOTS`=0, t320 at 15); P = 61 s → taken one
  delay after the last flicker (t182 / t121; the 6.3 build took at t125 / t80 whatever P). And R1's own
  cost on a slow cluster: at `MAX_DELINQUENT_SLOTS` 15 a dead holder is still inside agave's 128 slots at
  the first take on a slow cluster, so the `current` rule vetoes it — 1.2 slots/s: t100 → t160; 1.0:
  t110 → t170; the threshold depends on the cadence (fix round 2 — the delta review's CK-7: the text said
  "1.35 slots/s and faster: unchanged"): 1.35 slots/s at `CHECK_INTERVAL` 1 or 3 (the wizard preset
  included) t96 → t156, at 5 t100 unchanged; 1.37 slots/s and faster unchanged at every cadence (the
  holder's last vote at the spare's first cycle phase). The 1.2 and 1.0 slots/s cells and 1.35 slots/s at
  `CHECK_INTERVAL` 5 are pinned by `tests/test_own_view.sh`, check (7a-cost); the cadence 1 / 3 cells and the
  1.37 slots/s one: harness measurement on a v0.7 development build, not pinned by a test.
- **One bounded local veto read before the switch (D3).** On every take path (the standby's
  `take_staked_identity`, the primary's `switch_to_staked` — the complete set-identity-to-staked
  census), right after the fresh re-check returns 0 and before the `DRY_RUN` branch: ONE request to
  `LOCAL_RPC`, a JSON-RPC batch `[getSlot{confirmed}, getVoteAccounts{confirmed, votePubkey}]` matched by
  id, `curl -m 2`, then its watchdog pet. It VETOES if the read fails, times out, or answers anything
  non-canonical or not echoing its ids (BLIND); if the holder is in agave's `current` list of the
  confirmed view (fix round 1; list membership alone, whatever `MAX_DELINQUENT_SLOTS` is — not the own-bank check's latency threshold),
  or its confirmed `lastVote` is above the highest the own bank showed this episode (VOTING — the
  countdown and the silence restart); if the spare's own head is not advancing (below). State is written
  before the (throttled) alert; no cooldown is set — a withdrawn verdict, not a failed take. **The
  act-then-alert rule now reads: between the fresh re-check's return-0 and set-identity — no network, no
  alerts; one bounded local veto read allowed**; the censuses admit exactly this read (by structure: the
  take segment's statements are pinned and its fall-through calls no network primitive). On a standby armed with `AG_ARMED_TAKE=true` the window holds a second bounded local read after
  the veto - the readiness margin's `getSlot{finalized}` (`curl -m 3` and its pet): two bounded local reads, the veto, then the margin ([Armed cold take](#armed-cold-take-opt-in-rc1)). The 2 s bound
  is ~400× a healthy loopback read (4–5 ms measured), and every second of it lengthens the
  verdict→mutation span. **`PROOF_MAX_AGE` (50 s) covers the acceptance→mutation span — 49 s, a margin of
  1 s** (the re-check's one sampler call at its worst — `TIER2`'s 10 s timeout, then `TIER3`'s 10 s read,
  each + a 7 s pet, + 2 s of parse: 36 s — then the veto's worst 10 s: 2 s + a 7 s pet + 1 s of parse, after
  3 s of acceptance slack); 58 s if 6.4's gate is placed before the pre-take own-head sample, which does not
  converge. On an armed standby the span gains the readiness margin's read (11 s): 3 + 36 + 10 + 11 = 60 s, which does not converge either - the figure is unchanged because the edge check is wired into no take path in this release. Fix rounds 1 and 2 had shrunk it to 32 s (41 s gate-first) by reading one tier's worth; both
  changes are removed (below), so the first 6.3.1 build's arithmetic stands again. **The re-check is the
  6.3 build's again (fix round 3 — the delta reviews' DL-1, LB-1 and LB-2, each a safety regression):** ONE
  call of the liveness sampler — `TIER2`, and `TIER3` only when `TIER2` yields nothing — and the decision on
  that one answer: an advance (VOTING), a backwards answer, a provider flip or a stale reference aborts; a
  frozen same-vantage answer carries the take. Its body is byte-identical to the 6.3 build's (pinned by
  checksum, and by a decision table over every answer pair in both arrival orders against it —
  `test_act_then_alert` (7)/(7c)). Fix round 1 asked the pinned vantage first, so with the pair pinned on
  `TIER3` a `TIER2` that recovered before the re-check and showed the holder's vote ADVANCED was never read —
  taken 21–34 s into the holder's voting (DL-1's four worlds). Fix round 2 read both tiers at once and
  decided on the pinned vantage's answer: with `TIER2` hanging, that answer was read at the re-check's start
  and carried a take that landed one `TIER2` timeout later — a holder resuming in between was taken 9 s into
  its voting where the 6.3 build reads `TIER3` after the timeout and sees the vote (LB-1: t190 / t130 / t205 in
  its three worlds); and a recovered `TIER2` answering without an advance no longer aborted as a flip —
  taken 21–29 s into the voting where the 6.3 build re-pins onto `TIER2` and its next verdict sees the vote
  (LB-2). On the restored re-check every one of those worlds is never taken (`test_own_view` (7f)); **what
  comes back, named below: residual 6 (the mirror world) — the 6.3 build's own, taken at the same second on
  both builds — and residual 7 (the re-check's starvation) — introduced by 6.3.1's own-view veto, an
  availability regression against the 6.3 build, which has no veto and takes those dead holders on time.** On a single-vantage configuration (`TIER2` = `TIER3`) nothing changed: 49 / 58 s, as on every
  build. Reported, not changed: per-provider ages are 6.4's.
- **The spare's own head: advancing now, and at a rate (D4).** Own-head samples (`getSlot{confirmed}`
  + its pet) are taken once per cycle of an open episode, once at the head of each take function, and
  since fix rounds 1–2 once before EACH external read of the take cycle — the liveness probe, the delay's
  gossip prefetch and relinquish-flip reads, the external confirm (`TIER2`'s payload, its
  `MAX_DELINQUENT_SLOTS` reference and re-read, and the `TIER3` fallback), each of the gossip advisory's
  two reads, the fence's liveness read and its second tier, and armed the watchdog-elapsed evaluation's
  second tier (N-is-all by structure: `test_own_view` (7g)); on the primary's recovery path before each
  external read of a recovery pass and every 2 s over the last `OWN_HEAD_H` of its ladder wait. (b) At
  every take the veto's confirmed head must **exceed** the oldest sample no older than `OWN_HEAD_H` =
  **16 s**. Derived: a healthy confirmed head holds for at most 22 slots — 5 fully skipped leader windows
  + 2 slots of confirmation jitter, 8.8 s at the assumed 2.5 slots/s; two snapshots whose stamps are A s
  apart are at least A − 5 s apart (two 2 s read bounds and 1 s of clock truncation), so A = 14 s
  guarantees a live head advanced; the + 2 s ASSUMES a sample no more than 2 s apart over the veto's last
  16 s, which holds where the take cycle's reads are that close. Where an external read is slow no gap
  holds more than ONE external read — but one read can be long: the gossip advisory's `getClusterNodes` and
  the external confirm's `TIER3` read are bounded at 15 s (fix round 3 — the delta review of fix round 2,
  CKB-2: earlier texts said a tier read is 10 s and named only the advisory), the liveness sampler's reads
  (the liveness probe, the fence's liveness read, the re-check and, armed, the watchdog-elapsed evaluation)
  at 10 s, the delay's gossip prefetch and relinquish-flip reads and the external confirm's `TIER2` reads
  (the payload, its `MAX_DELINQUENT_SLOTS` reference and re-read: turbo's `-m 5`) at 5 s,
  and the re-check, inside the span where no sample may sit, is one sampler call — `TIER2`'s read, then
  `TIER3`'s after a `TIER2` failure; the baseline is what that leaves. **Measured at the veto** (`test_own_view` (7c-age); fix round 3's
  512-cell sweep — `TIER2` answering in 0–10 s, `TIER2` down with `TIER3` in 0–10 s, `TIER3` answering in 10 s
  with `TIER2` in 0–9 s, over `MAX_DELINQUENT_SLOTS` 0 / 15 × `CHECK_INTERVAL` 5 / 3 × 2.5 / 3.7 slots/s ×
  `GOSSIP_VERIFY` off / on: every age identical across the first three, `GOSSIP_VERIFY` as noted): `TIER2`
  answering in x s → 16 s for x ≤ 5 (15 at 5 with `GOSSIP_VERIFY` on), 12 / 14 / 16 / 9 s at 6 / 7 / 8 / 9,
  10 s at its bound; `TIER2` down (every read timing out), `TIER3` in y s → 10 / 12 / 14 / 16 / 14 / 15 / 16 s
  at y = 0 … 6, and from y = 7 **no sample in the window at all** (from y = 5 when every LOCAL read takes 1 s)
  — every veto BLIND, a dead holder never taken (residual 7); `TIER3` answering in 10 s (its `-m 15` reads
  answer, its `-m 10` reads time out), `TIER2` in x s → 16 s for x ≤ 4 (`GOSSIP_VERIFY` on: x ≤ 3, and **8 s**
  at 4), then 10 / 12 / 14 / 16 / 9 s at 5 / 6 / 7 / 8 / 9 — **8–16 s where a tier answers, not 14–16 s
  everywhere**; the cells below 14 s are named in residual 5. A `TIER3` whose reads all time out is residual 5
  (a)'s class: `TIER2` at 0 / 1 / 2 / 3 / 4 s, `GOSSIP_VERIFY` on → 16 / 2 / 4 / 6 / 8 s (taken t140 / t144 /
  t148 / t152 / t156); with `TIER2` at 5 s or more the external confirm holds — its `TIER2` read times out
  under turbo's `-m 5` and `TIER3` is down — no take and no veto, the starvation page at t366–t370
  (`GOSSIP_VERIFY` off alike), the same on the 6.3 build: pre-existing, not the own view's (this sentence's
  cells: harness measurement on a v0.7 development build, not pinned by a test). Both tiers
  failing leave no sample and no take (as ever). Below
  ~9 s a live bank inside its hold budget can read "not advancing" (a BLIND veto, availability — residual
  5). Red first, the review's worlds on the first 6.3.1 build (its baseline was
  the pre-take sample alone, whose age at the veto is the re-check plus its own and the veto's LOCAL
  reads): a healthy hold inside the budget, aligned with the
  veto, vetoed a dead holder's take for +85 to +93 s (TIER2 5 s and a 6 s hold: t145 → t230; the wizard
  preset t104 → t195; …), and `TIER2` down with `TIER3` ≥ 7 s late was never taken; fix round 1's build
  still never took a dead holder when the gossip advisory's `TIER2` read ran to its 15 s bound (every veto
  BLIND, the starvation page at t374; the wizard preset t330). Now the hold worlds and the advisory world
  take on time (t142 / t98); `TIER2` down with `TIER3` ≥ 7 s late (≥ 5 s with every LOCAL read at 1 s; on a
  real host one second less at some phases) is NOT — residual 7, the starvation 6.3.1's own-view veto
  introduces (the 6.3 build, with no veto, takes these holders). An opening-time
  baseline would not do: a spare cut off after the episode opened advanced from it up to the cut. (e)
  watchdog-elapsed's `[elapsed-rate]` layer (see *Slot time* — it bounds the own head's span average only).

**What it costs, measured** (the D0 worlds, `test_own_view`, `test_elapsed_provider` §11–§13; a dead
holder, the 6.3 build → the first 6.3.1 build → fix round 1 → fix round 2 → **fix round 3**): prompt reads
t125 / t80 → unchanged (pinned by `tests/test_own_view.sh`, check (6)); every LOCAL read taking 1 s with prompt tiers t131 → t139 → t145 → t146 →
**t146** (`MAX_DELINQUENT_SLOTS` 15: t97 → t108 → t110 → t111 → **t111**; the wizard preset t95 → t105 →
t108 → t104 → **t104**; these three chains: harness measurement on a v0.7 development build, not pinned by a test); with a slow tier as well the probe's own-head sample can move the first frozen
verdict under the span floor and cost a whole take cycle (the delta review of fix round 2, AV2-7 —
measured against the 6.3 build (harness measurement on a v0.7 development build, not pinned by a test), every LOCAL read at 1 s, `MAX_DELINQUENT_SLOTS` 0, `CHECK_INTERVAL` 5,
`GOSSIP_VERIFY` off: `TIER2` 9 s late t151 → t177 (+26), `TIER2` at its bound or down with `TIER3` prompt t154
→ t184 (+30), `TIER3` answering in 10 s with `TIER2` prompt / 3 s t131 → t146 / t139 → t157 (+15 / +18);
`GOSSIP_VERIFY` on +6 … +9 s; at `MAX_DELINQUENT_SLOTS` 15 more: `GOSSIP_VERIFY` off, `TIER3` answering in
10 s with `TIER2` 5 / 7 / 9 s t107 → t141 / t113 → t149 / t119 → t157 (+34 / +36 / +38), on, `TIER2` 8 s
t114 → t154 (**+40**) and `TIER3` in 10 s with `TIER2` 3 s t105 → t141 (+36), the wizard preset `TIER2` 5 s
t105 → t139 (+34) — phase-dependent, the maximum of the measured cells, not a bound; and where the starvation
holds, never: `TIER2` down (timing out) with `TIER3` 5 s or later, at every preset measured — residual 7; at `MAX_DELINQUENT_SLOTS` 0 pinned by `tests/test_own_view.sh`, check (7c-r7)); a harness world with every read at its `curl -m` bound t215 → t233 →
t241 → t243 → **t243** (15: t240 → t262 → t270 → t272 → **t272**; both chains: harness measurement on a v0.7 development build, not pinned by a test) — an idealization: a real LOCAL read AT
its 2 s bound times out (below); pets at the house 7 s t504 → t581 → t609 → t616 → **t616** (a real pet
is a datagram). With `TIER2` down (timing out) and `TIER3` answering 0 / 4 / 6 / 7 / 9 s late a dead holder is
taken at t150 / t162 / t168 / never / never — **the 6.3 build at t150 / t162 / t168 / t171 / t177**: the
never-cells are residual 7, introduced by 6.3.1's own-view veto — an availability regression against the
6.3 build, which has no veto and takes these holders (`TIER3` 7 s at t193 at the shipped defaults, t173 at 3.7
slots/s, t149 at the wizard preset, t126 at `MAX_DELINQUENT_SLOTS` 15 — each never here); a re-check that
read the pinned `TIER3` alone would take them (t140 / t152 / t158 / t161 / t167), and one that read both tiers
at once (t150 / t158 / t162 / t164 / t168; both rows: harness measurement on a v0.7 development build, not pinned by a test), and each takes a voting holder elsewhere: neither is in this build;
with `TIER3` down the re-check reads `TIER2` alone (a both-tiers-at-once read waits out the dead tier's 10 s:
+10 … +1 s). On the primary's recovery path (one chain model,
1.0 slots/s, `RECOVERY_DELAY` 20 / 40): recovered at t129 / t150, as the 6.3 build — the first 6.3.1 build
read BLIND at every recovery take there (its baseline was older than `OWN_HEAD_H` after the ladder's
30 s waits) and never recovered by t250. **The recovery-path veto passes only in a band** — its take
pass must land 128–158 slots after the staked account's last vote (before, agave's `current` list still
holds the account: VOTING; after, `tier1` reads it delinquent and no pass is eligible): at the shipped
defaults (`RECOVERY_DELAY` 300, `RECOVERY_CHECKS` 3 × 30 s, the 40 s span floor) and 2.5 slots/s
`RECOVERY_MODE=rpc` completes in neither measured world (`RECOVERY_CHECKS`=1: recovered at t342, inside
the ~12 s band), and at 1.0 slots/s a spare that voted the account until t280 reads it VOTING at t408, one
tick before the band, and never recovers (the 6.3 build recovered at t408). **Named residual: the veto band
can keep a `RECOVERY_MODE=rpc` recovery from ever completing, quietly** — the daemon logs "Still
delinquent (Tier 1)" at INFO and stays unstaked, and nothing pages beyond the veto's own throttled page when
a veto holds the pass (measured at the defaults: at 1.0 slots/s one veto page at t408, then nothing to t800;
at 2.5 slots/s no page at all). Fix round 2 added a page for this hold (the delta review's DAV-6); the delta
review of fix round 2 found it firing in recoveries that then complete — `test_act_then_alert` (14d)/(14e)'s
own worlds — and, in the ordinary failed-over state (the STANDBY holding and voting the identity), 732 s after
the switch and every `ALERT_THROTTLE` after, forever (AV2-4, AV2-5, CKB-5), and fix round 3 removed it: the
residual is stated instead. In that failed-over state a PRIMARY whose own bank sees the STANDBY voting the
identity ends its pass there, before the fence (fix round 1's R1 pass stop), so the 6.3 build's one-shot
"ACTIVELY VOTING elsewhere" page (t312 in that world) is not sent either: after a failover an `rpc`-mode
PRIMARY sends no page at all (to t2100 at 2.5 and 1.0 slots/s — `test_act_then_alert` (14f)) and the
STANDBY's `TOOK STAKED ✅` is the signal; the one-shot page still fires when the PRIMARY's own view misses
the advance (its own node frozen from t250: t312 — (14f)). Named, not changed (restoring the page on the
pass stop is the reviewer's). The default `RECOVERY_MODE=manual` is unaffected — it never re-takes on its
own: the main loop's recovery dispatch runs no pass under it (`test_act_then_alert` (14g)). A spare whose own node
answers a loopback read in **2 s or more can never take**: the veto's read times out, every veto is BLIND
(the 6.3 build t156 / t142 / t138 at `MAX_DELINQUENT_SLOTS` 0 / 15 / the wizard preset → never:
harness measurement on a v0.7 development build, not pinned by a test; the R7 world t197 → never, the never pinned by
`tests/test_elapsed_provider.sh`, check (13e)) — loud: the veto page, then the starvation page. **Each BLIND veto costs a full delay
plus the next take cycle** (the delta review's DAV-5) — it re-anchors the countdown (INVARIANT
blindness-is-life): 60 s on a STANDBY with prompt tiers, 120 s on the BACKUP preset, 100 s armed once 6.4
wires the gate (the floor re-elapses); with slow tiers the slow take cycle runs again after it. Measured
on fix round 3's build (one refused veto read at the first take attempt, a dead holder, `MAX_DELINQUENT_SLOTS`
0, `CHECK_INTERVAL` 5; these costs: harness measurement on a v0.7 development build, not pinned by a test): +60 s with prompt tiers; `GOSSIP_VERIFY` on (the default) `TIER2` answering in
5 / 9 s or at its bound +85 / +107 / +106 s, `TIER3` answering in 10 s with `TIER2` 0 / 3 / 7 / 9 s +70 / +86 /
+120 / +122 s, `TIER2` down with `TIER3` 0 / 1 / 2 / 3 / 4 / 5 / 6 s +111 / +122 / +120 / +130 / +140 / **+150**
/ +142 s — not monotonic in the latency (the overshoot to the next slow probe-cycle boundary is
phase-dependent) and the same at `CHECK_INTERVAL` 3, at `MAX_DELINQUENT_SLOTS` 15, at the wizard preset and
at 3.7 slots/s: **up to +150 s** measured; off, +73 … +128 s with a slow tier (that row +102 / +100 / +109 /
+118 / +112 / +120 / +128 s); the advisory residual's world +85 s; `TIER2` down with `TIER3` 7 s or later (5 s
or later with every LOCAL read at 1 s) is never taken at all (residual 7, pinned by `tests/test_own_view.sh`, checks (7c), (7c-age) and (7c-r7); on a real host one second less is
vetoed BLIND at some phases, each such veto costing as above). (Fix round 2's text said +77 to +102 s on its build; the delta
review of fix round 2 measured up to +157 s there and +156 s on fix round 1's — AV2-2, CKB-3 — in cells
the restored re-check no longer takes.) Whether a transient LOCAL hiccup should cost that much is the
reviewer's policy question — the policy is unchanged. Every such hold is loud: the veto page
`⚠️ Take VETOED by this spare's own view (it could not testify): …` (for a veto that read the holder voting,
`⚠️ Take VETOED by this spare's own view: …`), and the starvation page `⚠️ TAKEOVER STARVATION: …` covers the rest.

**What it leaves, named (residuals of the own view):**

1. **The exposure below `OWN_HEAD_H`.** A spare cut off (or frozen) within the baseline's age before the
   veto read (at most `OWN_HEAD_H`; ~15 s measured) advanced from the baseline up to the cut and passes
   (b): measured, a cut at t110 is taken at t125 and one at t109 is held (`MAX_DELINQUENT_SLOTS`=15: t65
   taken, t64 held) — `test_own_view` (4b-residual). A shorter `OWN_HEAD_H` would veto a live bank in its
   longest healthy hold.
2. **The spare's own replay lag.** The veto testifies about the chain as of the spare's own replay:
   a spare 40 s behind takes a holder that resumed within those 40 s (up to the node's own health-check
   distance at the take cycle's Tier-1 check, which Tier-1 now enforces — 128 slots by default: ≈ 51 s at
   2.5 slots/s, ≈ 35 s at 3.7; a lag that grows during a slow take cycle is not bounded by it). A lower
   `--health-check-slot-distance` lowers this bound — measured in residual 6's world.
3. **The instant of the take.** A holder resuming inside the veto's confirmed lag (≈ 1 s) or, armed,
   inside the veto's own pet (up to 7 s at the house bound-counting; milliseconds on a real host) is
   taken: measured 0 s un-armed, 7 s armed.
4. **Only the confirmed view.** A vote the spare's node has not yet optimistically confirmed is
   invisible to the veto; the finalized trigger and the tiers' processed re-check cover the rest.
   The `votePubkey` filter narrows the delinquent-by-node leg to the holder's own vote account — fewer
   "delinquent" verdicts, i.e. only more vetoes.
5. **A young baseline on a slow take cycle** (fix round 2 — the delta review's DAV-1/CK-2/DAV-2; fix round 3
   — the delta review of fix round 2's CKB-2, AV2-3, CKB-4). A baseline of A s withdraws a take (BLIND)
   only on a healthy confirmed-head hold of A s aligned with the veto. (a) **One long read before prompt
   ones.** Two reads of the take cycle are bounded at 15 s — the gossip advisory's `getClusterNodes`
   (the default `GOSSIP_VERIFY=true`) and the external confirm's `TIER3` read — and ONE such read followed
   by prompt fence and re-check reads leaves only the samples after it. The advisory's `TIER3` read at
   15 s with `TIER2` at 1 / 2 / 3 s → 2 / 4 / 6 s (the same with `TIER2`'s advisory read, or with `TIER2`'s
   read answering in 14 s with the holder's stale staked entry; with every LOCAL read at 1 s and `TIER2`
   prompt, 3 s), at both presets and 3.7 slots/s — a 3 / 5 / 7 s hold (5–15 slots at 2.5 slots/s, inside the
   22-slot budget) → BLIND at t144 / t148 / t152, taken at t224 / t233 / t242 (+80 / +85 / +90 s; the wizard
   preset t100 → t180; the middle cell pinned by `tests/test_own_view.sh`, check (7c-age), the others:
   harness measurement on a v0.7 development build, not pinned by a test). The confirm's `TIER3` read (with `TIER2` refusing the confirm's payload) at 14 s with
   the other `TIER3` reads at 2 / 3 s → 4 / 6 s, at 12 s with them at 4 s → 8 s, at 14 s with every LOCAL
   read at 1 s → 4 s, the wizard preset 6 s — a 5 / 7 s hold → BLIND t143 / t145, taken t224 / t229 (+81 /
   +84 s against the 6.3 build; with LOCAL reads at 1 s t141 → t232, +91; this sentence's cells:
   harness measurement on a v0.7 development build, not pinned by a test). One more op of the same shape:
   the take cycle's `TIER2`-unreachable page, when both its sends run to their `-m 10` bounds (20 s), leaves
   the sample taken after it as the baseline — in the harness that sample shares the veto's second, so the
   veto reads BLIND with no hold at all (t145, taken t205: +60; the wizard preset t101 → t161;
   harness measurement on a v0.7 development build, not pinned by a test); on a host its
   age is the rest of the cycle's reads, ~1–2 s, and a hold that short vetoes (a 10 s page leaves 16 s).
   Samples cannot split one read; the options — bound the advisory like the prefetch (`-m 5`: it gates
   nothing, its verdict only picks a log line), skip it on a slow take cycle, or move it out of the take
   cycle; the confirm's `TIER3` read at the liveness sampler's 10 s — are the reviewer's. (b) **The matrix's
   cells below 14 s** (the sweep above): 12 / 9 / 10 s with `TIER2` at 6 / 9 s or at its bound; 10 / 12 s
   with `TIER2` down and `TIER3` at 0 / 1 s; 10 / 12 / 9 s with `TIER3` answering in 10 s and `TIER2` at 5 / 6 /
   9 s; and **8 s** with `TIER3` answering in 10 s and `TIER2` at 4 s under `GOSSIP_VERIFY` on. From 9 s a hold must reach 22.5 slots
   at 2.5 slots/s to veto — beyond the budget with prompt LOCAL reads (an 11 s hold with `TIER2` down or at
   its bound: BLIND at t150, taken t252), inside the derivation's 5 s allowance for LOCAL reads at their bound;
   the **8 s cell vetoes a hold inside the budget even with prompt LOCAL reads**: an 8 s hold (20 slots)
   aligned with the veto → BLIND at t151, taken t241 (+90 s; a 7 s hold is taken on time, t151; fix round 2's
   concurrent re-check made that cell 14 s). At 3.7 slots/s the 5.9 s budget fits inside every matrix cell,
   not inside (a)'s 2 and 4 s. **What fix round 3's restored re-check changed here**, against fix round 2:
   younger — the `TIER3`-at-10-s row at `TIER2` 4 / 5 / 6 / 9 s under `GOSSIP_VERIFY` on (14 / 15 / 16 / 10 → 8 / 10 /
   12 / 9 s) and at 5 / 6 / 9 s off (15 / 16 / 10 → 10 / 12 / 9 s), and the `TIER2`-down row from `TIER3` 7 s
   (10 s → none: residual 7); older — the `TIER2`-down row at `TIER3` 1–3 s (11 / 12 / 13 → 12 / 14 / 16 s),
   the `TIER3`-at-10-s row at `TIER2` 0–3 s under `GOSSIP_VERIFY` on (10–13 → 16 s) and at 7 / 8 s (10 → 14 / 16 s),
   and at 4 s off (14 → 16 s). (Fix round 2's text listed four cells its concurrent re-check made younger than
   fix round 1; the delta review of fix round 2 counted ten per corner, the `TIER3`-at-10-s side included —
   AV2-3, CKB-4. That read is gone; the matrix above is the one that stands.)

6. **The mirror world (the re-check's one call — the 6.3 build's own, back since fix round 3).** With the
   fence's pair pinned on `TIER2` while `TIER2` splices or lags (its answer shows the holder frozen) and an
   honest `TIER3` showing the holder voting again, the re-check never reads `TIER3` — it reads `TIER3` only
   when `TIER2` yields nothing — so the frozen same-vantage answer carries the take, whenever the spare's own
   replay lag also hides the resumption from the veto (residual 2's composition: with the spare current the
   veto reads the holder VOTING and holds). **The exposure is up to that lag**: the take lands at the
   episode's timer delayed by the lag (to the next cycle), and a resumption inside the lag before it is
   taken. Measured (`test_own_view` (7f), (7f-r6); the 6.3 build takes each of these at the same second), the
   holder resuming at t140, at the shipped defaults (`GOSSIP_VERIFY` on, `CHECK_INTERVAL` 5): the
   spare 40 s behind takes at t165, **25 s into the voting** (a resumption at t125: 40 s into it; the ones at
   t118–t124 reach the lagging bank and read VOTING at the veto — the 6.3 build takes those too), 50 s behind
   (125 slots) at t175, 35 s (t125: 50 s), 51 s behind (127.5 slots — the most agave's default
   health-check distance of 128 slots admits at 2.5 slots/s) at t180, 40 s (t129: 51 s), 52 s behind reads
   behind and never takes; at 3.7 slots/s 15 s (t120 → t135); at the wizard preset 20 s (t100 → t120), at
   3.7 slots/s 15 s (t90 → t105); `GOSSIP_VERIFY` off the same; `TIER2` splicing or lagging 40 s, alike. One
   intermediary on `TIER2` is enough. **The mitigation is the spare's own `--health-check-slot-distance`**:
   Tier-1 is the node's health verdict since 6.3.1, so a spare lagging past that distance at the take cycle's
   Tier-1 check never takes (the
   6.3 build's Tier-1 accepted a node reporting up to `LOCAL_HEALTH_MAX_BEHIND` = 100 slots behind, so a
   lower distance does not bound it there: it takes at every lag measured, up to 30 s at 64, 38 and 30
   slots) — measured at the defaults, 2.5 slots/s and a constant lag (in time the bound is the distance ÷
   the cluster's slot rate — 64 slots are 25.6 s at 2.5 slots/s, 32 s at 2.0 — and it bounds the lag at the
   take cycle's Tier-1 check, the cycle's start; a lag that grows during a slow take cycle is not bounded by
   it): at 64 slots the
   resumption at t140 is taken at most 10 s into the voting (a 25 s lag, t150; 26 s and more never), any
   resumption at most 25 s into it (t125 → t150); at 38 slots only at the resumption's own instant (a 15 s
   lag, t140 — residual 3's class), any resumption at most 15 s into it (t125 → t140). A spare that lags
   more than that distance at the Tier-1 check cannot take at all, so the distance trades this exposure
   against availability.
   Pre-existing on the 6.3 build and the first 6.3.1 build; fix round 2's concurrent read closed it and took
   a voting holder in other worlds (the delta reviews' LB-1 / LB-2), so fix round 3 removed that read and
   names this instead.
7. **The re-check's starvation — introduced by 6.3.1's own-view veto: an availability regression against
   the 6.3 build, which has no veto and takes these holders.** No own-head sample may sit inside the re-check (it is
   inside the acceptance→mutation span `PROOF_MAX_AGE` counts), so the veto's youngest baseline is the
   pre-take sample, and its age at the veto is a SUM: the sample's own LOCAL read, `TIER2`'s time to FAILURE
   (x), `TIER3`'s answer (y), the veto's own LOCAL read and the glue between them. `TIER2`'s term is whatever
   makes its re-check read unusable, whenever that arrives — the re-check's one sampler call falls to
   `TIER3` on a timeout at the read's 10 s bound (x = 10, the most it can be) and on a JSON-RPC error body,
   an HTTP 5xx page, garbage or a non-canonical lastVote, a refusal or a reset after x s. When the sum
   exceeds `OWN_HEAD_H` (16 s) every veto is BLIND and a
   dead holder is never taken over, loudly: the veto page
   `⚠️ Take VETOED by this spare's own view (it could not testify): …` (its reason: "no own-head sample within
   the last 16 s"; repeats per `ALERT_THROTTLE`), then the starvation page `⚠️ TAKEOVER STARVATION: …` (repeats
   per `ALERT_THROTTLE`). After `TIER2`'s timeout: with prompt LOCAL reads from `TIER3` 7 s
   late, with every LOCAL read at 1 s from 5 s (4 s is taken, the baseline exactly 16 s old: t171,
   `GOSSIP_VERIFY` on t193). `TIER2` answering a non-canonical lastVote after x s, `TIER3` honest after y s,
   prompt LOCAL reads, at the shipped defaults: x + y = 8 + 9 is never taken (first BLIND veto t190, the
   starvation page t366) and 8 + 8 is, with the baseline exactly 16 s old (t186); with every LOCAL read at
   1 s, 8 + 7 is never taken (BLIND t196, page t378) — these three pinned by `tests/test_own_view.sh`, check (7c-r7);
   harness measurement on a v0.7 development build, not pinned by a test (the same world driver): 9 + 8 never (t189 / t382; the wizard preset 8 + 9 / 9 + 8 t146 / t145, pages t322 /
   t338; `GOSSIP_VERIFY` off t173 / t172, pages t366 / t382), 7 + 9 and 9 + 7 taken at 16 s (t187 / t185; the
   wizard preset 7 + 9 / 8 + 8 t143 / t142, `GOSSIP_VERIFY` off t171 / t170), 8 + 6 at 1 s LOCAL reads taken
   (t191, 16 s). The 6.3 build takes every one of these holders (8 + 9 / 9 + 8 t190 / t189, the wizard preset
   t146 / t145, `GOSSIP_VERIFY` off t173 / t172, 8 + 7 at 1 s t185; harness measurement on a v0.7 development build, not pinned by a test) — on the tests' whole-second clock. A real host's stamps are whole seconds of
   uptime too, so there the edge is phase-dependent: one second less is vetoed BLIND when the pre-take
   sample falls late in its second, and the held share is the fraction of a second the glue between the
   stamps takes — it grows with the host's load (real time, bash 3.2, the real `take_staked_identity`
   against a fake `curl` binary, `TIER2` hanging to its `-m 10`, the take started at ten sub-second phases,
   on an 18-core host at load average 5–7: prompt LOCAL reads — `TIER3` 5 s taken at 10 of 10, 6 s held
   BLIND at 2 of 10 (phases 0.8 and 0.9), 7 s held at 10 of 10; every LOCAL read at 1 s — 3 s taken at 10
   of 10, 4 s held at 2 of 10 (0.8, 0.9), 5 s held at 10 of 10; at load average 13–17, 6 s and, at 1 s
   LOCAL reads, 4 s each held at 4 of 10 (0.6–0.9); `TIER2` REFUSING after x s, one run each: 8 + 9 and 9 + 8
   held BLIND, 8 + 7 and 9 + 6 taken; 8 + 8, the sum-16 edge, at ten phases: held BLIND at 5 of 10 (0.5–0.9)
   and taken at the other five, at load average 81–155; the 6.3 build took every run). A BLIND veto re-anchors the countdown, so such a take waits a
   full countdown more (the per-BLIND-veto cost above). The 6.3 build has no own-view veto and
   takes every one of these holders — the 6.3 build → this build: `TIER3` 7 / 8 / 9 s late at the shipped
   defaults t193 / t197 / t201 → never (first BLIND veto t193 / t197 / t201, starvation page t372 / t385 /
   t368); `GOSSIP_VERIFY` off t171 / t174 / t177 → never (pages t380 / t376 / t370; the 8 s and 9 s pages: harness measurement on a v0.7 development build, not pinned by a test); 3.7 slots/s t173 → never
   (t352); the wizard preset t149 → never (t328; `TIER3` 9 s t157 → never, t324); `MAX_DELINQUENT_SLOTS` 15
   t126 → never (t335); `TIER2` answering at its bound (its `-m 10` reads timing out) with `TIER3` 7 s,
   alike (t188 → never, t380); every LOCAL read at 1 s, `TIER3` 5 / 6 s: t170 / t170 → never (BLIND t175 /
   t179, pages t380 / t371; `GOSSIP_VERIFY` on t188 / t193 → never, t384 / t397). On the test clock `TIER3`
   6 s late with prompt LOCAL reads is taken (t189 at the defaults). A `TIER2` that REFUSES at once — the x ≈ 0
   end — does not starve the take (`TIER3` 7 / 9 s at the defaults: t153 / t161). **What an operator can do:** repair a `TIER2` that
   fails slowly (times out, or answers an error late), or while it is broken leave `TIER2_RPC` empty — the
   confirm, the fence and the re-check then read `TIER3` alone (at the shipped defaults `TIER3` 7 / 9 s taken
   t153 / t161, every LOCAL read at 1 s and `TIER3` 6 s t159; `GOSSIP_VERIFY` off t146 / t152 / t170) and the
   witness fast path, which needs two tiers, is off; on an armed spare with `PRIMARY_UNSTAKED_PUBKEY` set,
   G2's vantage A defaults to `TIER2_RPC`, so G2 is left one vantage — the daemon pages CRITICAL "G2
   VANTAGES NOT DISTINCT" at every start (verified-demote cannot prove for the run once the gate is wired, and
   conditions no take in this release) and `failover arm`'s P6 warns that the spare arms without verified-demote, unless
   `G2_VANTAGE_A` names another provider (with `PRIMARY_UNSTAKED_PUBKEY` empty no G2 is registered: no page,
   no P6 warning) — or use a `TIER3` that answers the full `getVoteAccounts` well under ~5 s (about 3 s when
   every LOCAL read takes 1 s; `TIER2`'s time to failure is at most its 10 s bound, so that holds whatever the
   failure). A re-check that reads the pinned `TIER3` alone (t161) or both tiers at once (t164) takes these
   holders, and each takes a voting holder in other worlds: neither is in this build. Availability only — the
   failure is toward not taking — and one
   intermediary that makes `TIER2`'s read fail late (a blackhole, or an error answer after a delay) with a slow
   `TIER3` is enough. This build's world cells are pinned cell by cell — all of them above but the cells
   named as not pinned: `test_own_view` (7c), (7c-age), (7c-r7); the times of the 6.3 build and of the two
   removed re-checks beside them: harness measurement on a v0.7 development build, not pinned by a test.

### Holder self-fence: the differential bar and its named residuals (v0.7, Block 6.3)

Block 6.3's five review rounds hardened the holder's self-fence against non-canonical and corrupted
input; the rules and the residuals they leave are stated here (the rounds are named by number — the
first 6.3 build, then fix rounds 1–5). Rows (1) and (4) are measured against the spare in *The
cross-node invariant*: (1), its restart member and (4) (N7) are among the table's crossings — with the
plain restart, the un-armed crash, the wedged demote, the fully wedged validator and the worst-case I/O
column that 6.3.1's fix round added.

**The holder's self-fence (both daemons, identical decision logic; the demote action differs by
role).** (Not byte-identical twins: `check_self_fence_isolation` / `load_state` / `save_state` differ
between the daemons in their code lines, comments aside — the demote call, log and alert texts, `LAST_SWITCH`
vs `LAST_TAKEOVER`, the standby's `SELF_FENCE_DEMOTE` restore.) A present non-canonical LOCAL slot /
`numSlotsBehind` / own or cluster `lastVote` counts as frozen / behind / lagging — never healthy, never
the no-answer path's early return (`SELF_FENCE_NOANSWER_SECS=0` still fences through the frozen clock).
A non-canonical slot is also no CANONICAL answer: it keeps (or starts, or backdates from the persisted
start) the no-answer clock exactly as silence does, and only a canonical answer clears that clock and
its restored backdate. A garbage-slot cycle ADDS own-vote-lag (N6) evidence and never removes it: its
lagging (or garbage) vote reading counts and applies the restored backdate as ever, while its healthy
vote reading neither counts toward the B2 hysteresis reset nor consumes the restored backdate.
`load_state` reads every persisted number through `_canon_uint` and decides PER VALUE (never arithmetic
on a raw value; the rest of a fresh save restores): a non-canonical lockout/cooldown re-holds IN FULL
from now (a leading-zero value had been read as octal — "0777" silently expired the lockout); a
non-canonical `SAVE_TS` makes the whole save stale; a non-canonical stall / silence / lag STAMP — and a
same-boot one LATER than now, which can only be corruption where `/proc/uptime` and `boot_id` belong to
one kernel boot (the documented deployment; (5) names the container case) — restores as ANCIENT, applied
only if the first read after the restore still shows the condition (a healthy first read drops it); a
non-canonical SLOT restores as 0 (a baseline existed: the no-answer gate stays armed), the first
canonical answer after the restore is only a REFERENCE, and the stall backdate stays pending until a
later answer shows the slot not past that reference with the reference at least
`SELFFENCE_RESTORE_CONFIRM_SECS` = 15 s old (applied), or past it (dropped); a non-canonical answer
applies it; over a YOUNG stall stamp (under one window) the anchor is the restore instant, never
earlier, behind the same floor. The floor is a constant at ONE derivation site, byte-identical in both
daemons: above the longest hold a HEALTHY confirmed slot shows (assumed, not measured here: 5
consecutive fully-skipped leader windows + 2 slots of confirmation jitter = 22 slots = 8.8 s at 2.5
slots/s, 5.9 s at 3.7) plus the read-timing term (the reference's own `curl -m 5` + 1 s of `mono_now`
truncation), and below `SELF_FENCE_ISOLATION_SECS` (30); 15 s = 37 / 55 slots — a healthy hold longer
than 9 s right after such a restart can be fenced (availability; a corrupted slot and a restart needed).
The vote-lag baseline latch restores SET for any present value but 0 (`save_state` writes only 0 or 1);
a non-canonical hysteresis streak is not restored.

**The differential bar and the named residuals.** Every holder-fence change is proven by DIFFERENTIAL
runs of the review panels' grids — the real `load_state`, startup tail and `check_self_fence_isolation`,
both daemons: 8,656 restart / `load_state` rows per tree (a fresh bash per daemon instance), a 288-row
still-frozen grid at the turbo cadences, and the in-loop sweep (8,942 sequences per daemon and garbage
class) — against the first 6.3 build and fix rounds 1, 2 and 3. The bar: never later than fix round 2 or fix round 3
for any input; never later than the first 6.3 build / fix round 1 except where their fence came from misreading a
leading-zero value (a misread that fenced HEALTHY holders too) or from an aborted startup (no READY,
no grace) — each such row named here for the reviewer, with two further named exceptions: the floor's
own cost against fix round 3 (1), and the fresh-start rows where the first 6.3 build fenced only because it adopted
garbage as its baseline (4):

1. *The floor's cost (later than fix round 3, never later than fix round 2).* A still-frozen holder with a
corrupted slot over a stall a window old fences at the first read at or after reference + 15 s — up to
one LOOP CYCLE past it (the interval plus the cycle's reads and pets); in the free-read harness, grace
30 / 0: 45 / 15 s at `CHECK_INTERVAL` 1, 3 and 5, 51 / 21 s at 7 (a cadence that does not divide 15),
both daemons — where fix round 3 decided at the very next answer (35 / 5 s
at `CHECK_INTERVAL` 5, 33 / 3 s at 3, 31 / 1 s at 1, 37 / 7 s at 7): the decision that also fenced a
PAUSED HEALTHY holder (C F C, C D C, C S F C — 35 / 35 / 40 s at grace 30, 5 / 5 / 10 s at grace 0,
one cycle after the reference at the turbo cadences; never now). fix round 2: 60 / 30 s (65 / 35 s at 7);
the first 6.3 build / fix round 1: the same for a non-numeric slot (30 at grace 30 for the slots of (2)). Its restart
member: a monitor restart inside that ~15 s window (one check cycle on fix round 3, whose second read had
already fenced) defers the fence to the next instance, which fences at its first read if the reference
stamp is already `SELF_FENCE_ISOLATION_SECS` old at its restore, else at its first read at or after
restore + `SELF_FENCE_ISOLATION_SECS` — measured +25..+59 s later than fix round 3 for stops of 0–20 s,
equal to fix round 2 (7).
2. *The leading-zero misread (later than the first 6.3 build / fix round 1 only).* A persisted slot with a leading
zero and an 8 or 9 ("0999", "0400000009"): both references fence at 30 s (grace 30) in EVERY world,
the healthy holder included (their `[[ ]]` octal misread). Here, as on fix rounds 2 and 3, a healthy
holder is never fenced, and a frozen one at 45 s (a stall stamp a window old or young; fix round 3 33 / 35
or 60, fix round 2 60); a garbage decision read at 33 / 35 s (fix round 3 the same or 60, fix round 2 60); a
lagging one at 50 / 51 s, a silent one at 63 / 65 s, one across a boot at 60 s, one restarted between the
reference and the decision at 65 / 70 / 100 s — each equal to fix rounds 2 and 3. In the loop,
the first 6.3 build misread a LIVE "0400000129" (before any canonical answer) the same way and fenced at
30–60 s whatever followed, the healthy G C holder included: those 2,997 in-loop rows (both daemons)
are identical to fix round 3's here.
3. *The aborted startup (later than the first 6.3 build / fix round 1 only).* A `SAVE_TS` or `SF_ADVANCE_MONO` in
that leading-zero class: the references' `$(( ))` error discarded the rest of `startup_checks` (no
READY, no `STARTUP_GRACE`) and their loop fenced at 30 / 33 / 35 s; here the startup completes and
the holder fences after the grace, at 60 / 65 s — equal to fix rounds 2 and 3.
4. *The fresh-start gap (N7; not changed).* The no-answer gate needs a canonical baseline and silent
reads do not run the frozen clock, so a holder silent from a fresh start is fenced by neither: a
non-canonical `SAVE_TS` makes the whole save stale — a holder silent across that restart is never
fenced by the daemon's self-fence, on every tree (on an ARMED unit of the first 6.3 build or fix round 1 the leading-zero
`SAVE_TS` of (3) aborted the startup before READY, so the unit plausibly reached `failed` at its start
timeout and OnFailure fenced it; this build completes its startup, so that path is gone — and the
armed silent-restart classes were EXECUTED in 6.3.1 in real systemd: an answering admin socket sends
READY and nothing fences, a silent one reaches the start timeout and OnFailure fences at restart + 90 s —
[the cross-node invariant](#the-cross-node-invariant)); and garbage before any canonical answer, then silence (H4-N7-GARBAGE-FIRST) —
never on fix rounds 1, 2, 3 and here, where the first 6.3 build fenced such sequences at 33–60 s because it
adopted the digit garbage as its baseline ("0400000123" read as octal; 2^64+100, or a value just past
2^63−1, wrapped): 59 of the in-loop sweep's standby rows and 58 of its primary rows. Letting a present
answer arm the gate is an N7 change, not made (`docs/SPLIT-BRAIN-RESIDUAL.md`, no-answer sub-check).
5. *Corrupted-stamp blips (availability; a corrupted stamp or slot needed — or a container's
virtualized uptime, below).* A stamp restored as ANCIENT turns ONE first-read blip into an immediate
fence: a silent, non-canonical or lagging first read — or, at `STARTUP_GRACE=0`, a 3–5 s pause —
fences at that read (grace 30: 30 s; grace 0: 0 s) where the same holder with canonical stamps arms
nothing; the future-dated stamps now share it; the references had the same exposure for octal-valid
stamps. Over a corrupted slot (canonical stamps, a window old or young) a garbage DECISION read applies
the pending: C G C fences at 35 / 5 s (33 / 31 s at the faster cadences, grace 30), as on fix round 3 —
the first 6.3 build, fix round 1 and fix round 2 never fenced it (a non-numeric slot; the leading-zero slots are (2)) — and
now also over a young stall stamp (never → 35 s at grace 30). The future-stamp rule assumes
`/proc/uptime` and `boot_id` belong to one kernel boot, as on the documented deployment (the monitor
on the validator host; `docs/DEPLOYMENT-MANUAL.md`, Prerequisites): in a container that virtualizes
`/proc/uptime` but not `boot_id` (lxcfs-style) a container restart makes the self-fence stall /
silence / lag stamps "future" → ANCIENT (a future lockout / cooldown stamp restores verbatim and holds
until the uptime passes it), so there — once the container's uptime at that read is at least
`SELF_FENCE_ISOLATION_SECS` — a first-read blip fences with nothing corrupted — measured by the final
panel: a validator still catching up 10–25 s after such a restart, at grace 0, fenced at its first
read, where fix round 3 and the same restart on a normal host never fence (0 future stamps in 2,000
real-clock save → load round trips on a normal Linux host). Named, not changed.
6. *An absent vote-lag latch (every tree; not changed).* A fresh save without
`SF_VOTELAG_BASELINE` keeps N6's fresh-start rule (no healthy baseline → not armed): a holder lagging
continuously across such a restore is never fenced through N6.
7. *A restart between the reference and the decision.* The pending is not persisted: the next
instance restores the reference slot as its canonical baseline, with the reference's stamp as its stall
stamp, and fences as for a canonical slot — at its first read if that stamp is already
`SELF_FENCE_ISOLATION_SECS` old at its restore, else at its first read at or after restore +
`SELF_FENCE_ISOLATION_SECS`. For a restart right after the reference that is every tree's timing (65 /
70 / 100 s in the panel's rows; 45 s without the restart); a restart later inside the floor's ~15 s
window is (1)'s restart member: +25..+59 s later than fix round 3, equal to fix round 2.

The phase residuals, ratified phase-only by the three-lens panel: the revert of `observed_at` to the
evaluation start, the reference-first own-bank read and the head-gap bound re-phase takes (1,115-world
sweep against fix round 1, the build before fix round 2: 62 sooner, 119 later, 28 veto-only — of the 62
sooner, 22 were in worlds fix round 1 vetoed (18 on a holder voting again 0–45 s before the take), takes
the first 6.3 build also made; ratified phase-only because the acceptance predicate is the first 6.3 build's); REG-C — the
episode window closes on cycle COUNT while the own bank sees a vote in TIME, so any cadence change
re-phases vetoes both ways, on every tree (documented and pinned; flips when the close rule becomes
time-based). The PRIMARY's opt-in latency demote (`MAX_VOTE_LATENCY` > 0, off by default) read its reference first
in 6.3, so a stall or pet between its two reads made the holder look more current: whenever the
threshold crossing fell inside that ≤ 27 s snapshot gap (both reads at their `curl -m 10` bound + a 7 s
pet), the demote came up to ONE FULL STAKED LOOP CYCLE later (`DELINQUENCY_RETRIES` consecutive
over-limit reads are needed) — 37 s measured in a latency-only cycle at `CHECK_INTERVAL` 3 and 64 s in
one at `CHECK_INTERVAL` 30; a full default STAKED cycle with every per-cycle read and pet is ~103 s —
and a holder lagging within rate × that gap of the limit never demoted on that path. **Since 6.3.1 it
reads its payload FIRST**, then the reference: a stall between the two can only make the holder look
LESS current — the demote comes sooner, never later (the holder's side of the cost model); the price is
a live holder whose two reads straddle a long stall reading over-limit on that cycle (a demote still
needs `DELINQUENCY_RETRIES` such reads and `TIER2`'s own verdict — or, when `TIER2` gives no usable answer,
those local reads alone). This path is **not** part of the
cross-node invariant: it may fire after a spare's take — the relinquish bound B bounds the self-fence
only.

### Local-host threat model — named, not defended (v0.7)

This tool defends against failures, and against the external RPC surface (the *Shared vantages*
premise). It does **not** defend against root on the spare or the holder: root can edit the env, stop
the monitor or set the identity by hand. Two local cases are named because the mechanisms above might
suggest otherwise:

- **The state directory's contents swapped away and back between two provider steps** — by a RENAME of
  the directory, a transient symlink or a mount. watchdog-elapsed's token key sees only the token
  FILE's identity, so such a swap is invisible: it proves at +100 s on every tree (a documented
  residual, `test_elapsed_provider` (3l-R5a)). What is closed: a symlinked token and a token directory
  reached through a symlink never prove (6.3 fix rounds 4–5), and since 6.3.1 `failover arm` refuses to
  store the token in such a directory (`REFUSE[STATE-dir-symlink]`, `REFUSE[STATE-dir-spelling]` for a
  spelling that is not the resolved path — a trailing `/`, `//`, `.`, `..`, a relative path — and
  `REFUSE[STATE-dir-missing]` for one it cannot create or enter) — the daemon's rule mirrored, a refusal
  by the spelling or by the nearest existing ancestor coming before anything is created (since its fix
  round 1: the spelling is checked first and the nearest existing ancestor canonicalized; before, the arm
  created the missing directories — through a symlinked ancestor too — and then refused). A path whose own `mkdir -p` fails PARTWAY (a component too long, a permission,
  a full disk) is refused `REFUSE[STATE-dir-missing]`, naming the path, and the part of it that mkdir
  created before failing **may remain on disk** — nothing is removed (the 6.3.1 delta review's CK-8: the
  text said "never left created"; fix round 2 then removed the created tail with `rmdir`, and the delta
  review of fix round 2 found that cleanup following a symlink raced onto an intermediate component —
  removing empty directories in the link's target, a pre-existing one included, in the very case this text
  said nothing was removed through (LB-3); fix round 3 removed the cleanup). What remains is a live swap
  by a local root: a symlink raced onto an intermediate component between that ancestor check and `mkdir
  -p` makes `mkdir -p` create the missing tail INSIDE the link's target before the whole-path check refuses
  (`REFUSE[STATE-dir-symlink]`, whose FIX line then says: if you did not create that link, stop and
  investigate) — not defended, named.
- **A container's virtualized uptime** (lxcfs-style: `/proc/uptime` virtualized, `boot_id` not): a
  container restart makes the holder's persisted self-fence stamps "future" → restored as ANCIENT → a
  first-read blip fences with nothing corrupted (availability, the holder side — *Holder self-fence*,
  (5)). The documented deployment runs the monitor on the validator host; not changed.

### Availability-side starvation (blind or flapping externals)

While the external RPCs are unobservable — hard-down or blinking — the takeover holds
**indefinitely**: unobservable time counts as life, and every blind cycle restarts the countdown in
full. This is a real, measured outcome (externals blinking one cycle per <60s starved the takeover
for the whole outage), not a theoretical corner. "Fails safe" here means **does not act, loudly**:
the daemon pages rather than guesses (`TAKEOVER_STARVATION_ALERT_SECS`, default 300s, repeating per
`ALERT_THROTTLE`, with per-episode hold diagnostics and a resolution notice at episode close).

### Other standing notes

- The system trades availability for safety: a genuine failover has a voting gap of roughly one
  takeover delay. That is intentional.
- The gossip **fast-path** (Option A, off by default) is a conservative, fail-closed optimization that
  in practice rarely fires; the proven path is the timer + vote-liveness fence.
- **No lazy provider registration** (v0.7): watchdog-elapsed registers only at the monitor's startup,
  over a token that classifies ok; a spare paired while its monitor runs says so every heartbeat
  ("paired, but watchdog-elapsed is NOT registered — restart the monitor"), and the unpaired posture —
  the `ARMED SPARE NOT ATTESTED 🚨` page at every start and its heartbeat line — names no provider: it says
  the holder is not attested and that this release has no relinquish-proof gate (no provider's verdict
  conditions any take, armed or not; the take follows the v0.6.x semantics, which the 6.3 re-check and the
  own-view veto can only hold), and that from the release that wires the gate an unpaired or invalidly
  paired spare's silence-based take is disabled. By design, not changed.
- **Span starts are stamped after the read that establishes them** (6.3): a silence start can no longer
  predate its evidence. The price, named: the observation-span floor can bind LATER — +19 to +53 s
  measured when it landed, t167 → t197 in the world below (harness measurement on a v0.7 development build, not pinned by a test).
  Since 6.3.1 that world (`GOSSIP_VERIFY` on, `MAX_DELINQUENT_SLOTS` 0, `CHECK_INTERVAL` 5, every LOCAL read at 2 s,
  `TIER2` 9 s late) never takes — the own-view veto's read times out: BLIND at t201; with `TIER2` 4 s late the
  floor holds once, BLIND at t206 — and with every LOCAL read at 1 s it takes at t168: pinned by
  `tests/test_elapsed_provider.sh`, check (13e).
- **The pet gap** (6.3): Tier-1's and the `MAX_DELINQUENT_SLOTS` `getSlot` reads are petted, so the gap
  between consecutive pets through the watchdog-elapsed evaluation went 20 → 17 s; the loop-wide bound
  stays one op + one pet, 22 s (`test_elapsed_provider` (12f) — since 6.3.1 the own-head sample and its pet
  join every open-episode cycle and the measured maximum stays 17 s).
- **The installers' heredoc guard** (6.3) is proven only against the forms its controls execute (an
  absolute-path command, an output redirection, `history -w`, `kill`, a per-command `CANARY_LOG=`) — not
  as a general sandbox, and nothing about any other file or heredoc spelling
  (`tests/test_installer_guardrails.sh`).
- **Known bash behaviour: a TERM can be dropped, or run its trap twice.** The daemons end on `trap cleanup SIGTERM SIGINT SIGHUP`. Measured with a bare
  loop of command substitutions, nothing of this project in it (2,400 TERMs per bash): bash 3.2.57 ran the trap TWICE in 61 runs (a forked `$( )` child ran it as
  well: two log lines, two pages); bash 5.2.37 LOST the trap in 19 and bash 5.2.21 (Ubuntu 24.04) in 5 — the shell caught the TERM, never ran the trap and kept
  looping, until a second TERM ended it at once; bash 5.1.16 (Ubuntu 22.04) did neither. Through the real standby loop on 5.2.21, 1 of 320 TERMs was lost (the
  primary loop: 0 of 320). The test suite now names a lost TERM and fails fast instead of running to its time cap (`test_elapsed_provider` (12e): a bounded 10 s
  wait, a second TERM, a red named `TERM trap lost (bash 5.2 race)`); the daemons are not changed. What it means for operations: a `systemctl stop` whose TERM is
  lost runs to the unit's stop timeout, ends in SIGKILL and sends no 'stopped' page, and the daemon keeps monitoring — and acting — until then. **Required
  before any monitor or fence unit is armed:** the unit's `ExecStop=` re-sends TERM, a few times, while `$MAINPID` lives (each TERM is an independent chance: two
  consecutive losses are about 1e-5 at the measured rate). That line is in the monitor skeleton (AG-3.5): up to 3 TERMs, 1 s apart, while `$MAINPID` lives, always exit 0 (a failing `ExecStop=` leaves the unit
  `failed`, and `failed` dispatches `OnFailure=`); `failover arm` verifies that the rendered unit carries it, `test_arm_ceremony` (18) runs it against a bash that drops TERMs, and on systemd 255.4 it does not run
  on the watchdog path. Every `systemctl stop` takes at least a second longer, and a stop page that takes longer than the 1 s step is followed by a second one (the extra TERM re-enters `cleanup()`; measured on
  bash 5.2.21); the daemons are not changed.
- Tests are function-level with mocked I/O: they exercise the real decision functions, but do **not**
  prove cross-process ordering between two live systemd services. A chaos/E2E gate on real nodes is
  required before unattended operation.
- On-chain slashing for double-signing is not (yet) enforced by the Solana network, but this system is
  built as if it were — do not weaken the fences.
- Always test on testnet, and roll to mainnet one node at a time.
