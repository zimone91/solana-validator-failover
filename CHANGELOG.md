# Changelog

All notable changes are documented here. Versions follow the project's internal `v0.6.x` line;
`v0.6.9` is the first public release.

## v0.8.0-rc1 — 2026-12-15

Release candidate: the node that holds the staked identity may now run full Firedancer.

- **A fence for a Firedancer holder (new: `solana-fd-holder.sh`).** An armed spare takes the staked identity by the chain alone, so a holder that is cut
  off has to let go of it first. On Agave the primary daemon does that. On Firedancer this fence does: when the node's votes stop landing, its root stops,
  its metrics cannot be read or the host was frozen, for 30 s by default, it switches Firedancer to its unstaked key. It never takes an identity. Once a
  minute it checks that it still could act, and pages when it could not; with `HEARTBEAT_URL` set, an outside service pages when the fence itself dies. Two
  optional helpers keep Firedancer's automatic restart working: `fd-holder-viewers-off` and `fd-holder-vh-boot`. Installation and limits: `docs/FD-HOLDER.md`.
- **The spare's re-take lockout no longer starts again at every reboot.** After a self-fence the spare does not take the identity back for 10 minutes
  (`SELF_FENCE_RETAKE_COOLDOWN`). The mark of that self-fence stayed in the state file for good, and every later reboot held the lockout in full again.
  Measured on the testnet pair: the spare took the identity 446 s after the holder died, instead of 70. The mark is now cleared when the lockout ends.
- **An armed spare says that it is armed.** Its status line used to say that the node never takes the staked identity automatically.
- **The spare pages when its RPC providers stop answering.** It confirms a dead holder through them, and with both gone it cannot take the identity or
  page a takeover. New knob: `RPC_WATCH_SECS` (default 600, 0 = off).

## v0.7.0 — 2026-11-09

The v0.7 line, final. The details are in the two release-candidate entries below, in `docs/SAFETY.md` and in the manual; in short:

- **Alpenglow mode is always on** (FO detects and pages, the operator makes the swap; the one opt-in is the armed cold take, `AG_ARMED_TAKE=true`).
- **The holder protects itself** (its own daemon demotes it when it is blind, silent or no longer voting, and every node starts on its unstaked identity).
- **The pair is armed by a ceremony** (`failover arm` and the fence units it installs), and an armed spare's gates read proofs (the verified-demote and watchdog-elapsed providers) and its own view.

The second candidate added the silent-stake page (F21) and the Internet-lost floor (F22). What this final adds follows.

### fixed in the final

- **F23 — the wizards never take a stray key for a yes, and an old env loads only on an explicit yes.** Measured on a live standby install (2026-11-05): a wrong-layout letter, a Backspace and an `n` left two
  bytes in the read; the old test took every answer but `n`/`N` as yes, printed "Loaded existing config" and carried the old env's `DRY_RUN` into the new install. One helper in each wizard, `ask_yn`:
  `y`/`Y`/`yes` = yes, `n`/`N`/`no` = no, an empty line = the default, anything else is asked again and the third unrecognised answer takes NO. It replaces all four yes/no prompts of each wizard,
  and "Load existing values as defaults?" now defaults to NO. New suite `tests/test_wizard_prompts.sh`. The headline was reworded on `main` after the tag: at the tag it says start and enable happen
  "only on an explicit yes" too, which is wider than the rule above — both keep their yes default on an empty line.
- **F24 — the primary wizard no longer prints an outage command.** Its NEXT STEPS offered `iptables -I OUTPUT 1 ! -o lo -j DROP; sleep 40; ...` as a "simulated outage (DRY RUN)": the rule cuts the
  validator's traffic, not only the daemon's, and `DRY_RUN` gates only the daemon. Item 2 now reads "Rehearse on a SPARE, never on the holder". New section `docs/SAFETY.md` → "Rehearsing the
  self-fence"; the manual's testing phases 2 and 4 name their target (a spare, or a TEST pair). Same suite.
- **F25 — no real identity in the public tree, enforced.** One test carried a real node identity as its fixture, and the wizards' banner printed the author's validator key; the suites now take a synthetic identity (`tests/lib/fixtures.sh`), the banner names the author (zim.one) only, and the new suite
  `tests/test_no_real_identities.sh` fails on any base58 literal of 43 or 44 characters under `tests/`, `docs/`, in README.md, SECURITY.md, CHANGELOG.md, the templates and the shipped scripts that is not a row of
  `tests/fixtures-allowlist.txt` (program ids, feature ids, synthetic fixtures).
- **Release tags are signed from this release on** (an SSH signature; the public key is at https://zim.one/failover.pub, and `SECURITY.md` has the verification command). `install.sh` verifies no
  signature: it checks the tag's `SHA256SUMS`, fail-closed.
- **Version 0.7.0:** `FO_VERSION`, the env templates, the manual, the notification pages and the README's pinned install lines. The two daemons differ from v0.7.0-rc2 by that one line.

### Repository history

The metadata of the v0.6.10 fix commit was corrected (author name, a stray trailer); no tree changed; the `v0.6.10` and `v0.7.0-rc2` tag refs were moved to the corrected commits — identical file
bytes, the same `SHA256SUMS`. Every commit above the fix commit has a new id only because its parent's id changed; the old-to-new map is `docs/evidence/v0.7/history-rewrite-map.txt`.

### v0.7.0-rc2 — 2026-11-05

- **rc2 F21 — an UNSTAKED primary pages when nobody is voting the staked identity (`STAKED IDENTITY SILENT 🚨`).** Measured on the testnet pair (S18b, `2266130`): with the standby holder's daemon stopped and its validator killed, the healthy unstaked primary paged nothing - 420 s in `RECOVERY_MODE=manual` (one INFO line a minute) and 720 s in `rpc` (the recovery pass returned at its first gate, `Still delinquent (Tier 1) — not recovering`, every 3 s, and never reached the re-take's `WITHHELD` page). In Alpenglow mode the primary never takes the identity, so a page is all FO can give, and there was none. Pre-existing since v0.6.
  - **What it does:** in the UNSTAKED branch of the main loop, before the `RECOVERY_MODE` dispatch and whatever the mode, the daemon reads the staked vote account's public `lastVote` and the cluster tip from one `getVoteAccounts` payload (`get_staked_liveness_sample`: `TIER2_RPC`, then `TIER3_RPC`; one read per `VOTE_LIVENESS_MIN_INTERVAL`) and pages `STAKED IDENTITY SILENT 🚨` once two reads of the same provider show the tip advanced and `lastVote` unchanged for `SILENT_STAKE_PAGE_SECS` seconds. The page reads `nobody is voting the staked identity: public lastVote <slot> frozen for <N>s (tip <slot>); this node is UNSTAKED and never takes in Alpenglow mode — check the holder (the spare's host) and start it, or move the identity by the warm swap (docs/SAFETY.md)`. The first page is immediate when the span is reached, repeats follow `ALERT_THROTTLE`, one INFO line (`[silent-stake] staked identity votes again …`) says when the votes resume, and the next freeze is a new episode.
  - **Monitor-only.** It acts on nothing, in any `RECOVERY_MODE` and in `DRY_RUN` (the page is the same there), it keeps its own state apart from the recovery ladder and the take path, and it runs only from the UNSTAKED branch (the STAKED branch clears its episode). A manual identity change is a new episode. Doubt is no page: no usable answer from either provider (one WARN per `ALERT_THROTTLE`, the next read waits at least 30 s), a tip that did not advance, a `lastVote` that went backwards and a change of provider are not evidence of silence. Without `VOTE_PUBKEY` the page is off and the start banner says so.
  - **New knob `SILENT_STAKE_PAGE_SECS`** (default 90, floor 30; primary only; validated at startup; in the primary template and the primary wizard; the start banner prints `Silent-stake page: 90s`). Pairing rule: at least the spare's `TAKEOVER_DELAY` + 30 (90 >= 60 + 30), so a failover that works ends before the span does (an armed spare's take comes 73 to 79 s after the holder's last vote at `MAX_DELINQUENT_SLOTS` 15, about 3 s later at the v0.7 wizard's 24); the facts job pins the shipped defaults and the arithmetic, and a value other than 90 is announced at start (`[config-drift]`; one line for a lower value, another for a higher one). The spare's template and its wizard's delay prompt carry the same rule from its side (its `TAKEOVER_DELAY` at most this value minus 30).
  - Documents: `docs/NOTIFICATIONS.md` (the page, the log lines), `docs/SAFETY.md` (*The silent stake*: the evidence, the pairing, the residuals), `docs/DEPLOYMENT-MANUAL.md` (the rc2 knob table). New suite `tests/test_primary_silent_stake.sh`; claim rows and put-back controls in `tests/test_ag_texts.sh`.

- **rc2 F22 — the Internet-lost demote no longer fires below the isolation floor (`CONNECTIVITY_RETRIES` 3 → 6).** Measured on the testnet pair (S21, `2266130`): a 20 s egress blip on the holder was counted by `check_internet` (`ping` to 8.8.8.8 / 1.1.1.1 / 9.9.9.9, one round per cycle) as `Internet FAILED` 1/3 at +6 s, 2/3 at +11 s, 3/3 at +17 s, and `switch_to_unstaked "Internet lost (3x)"` fired at +17 s - the isolation rung (`SELF_FENCE_ISOLATION_SECS`, 30 s) never got its turn. The egress was back at +20 s, but the stake was gone: the spare took at +69 s, about 70 s without a vote, a manual swap back. The same blip with `CONNECTIVITY_RETRIES=6` passed with no demote and no page. Pre-existing since v0.6; the daemon's comment said 13.5-16.5 s and the primary template said "3 × 3s = 9s" - neither was the measured 5.5 s a round.
  - **What changed:** the default is **6** in the daemon, the primary template and the primary wizard, with the comment corrected (a round is `CHECK_INTERVAL` + a fixed 1.5 s wait for the pings + the 1 s curl fallback, `CONNECTIVITY_TIMEOUT` does not enter, 5.5 s measured, so 6 is about 33 s). The rule: `CONNECTIVITY_RETRIES` × (`CHECK_INTERVAL` + 2) ≥ `SELF_FENCE_ISOLATION_SECS`, the isolation rung being the intended floor.
  - **The floor is announced, not enforced.** At startup a value below it logs ONE `[config-drift] CONNECTIVITY_RETRIES=<n> fires the Internet-lost demote at ≈ <s>s, below SELF_FENCE_ISOLATION_SECS=<f>s - …; set CONNECTIVITY_RETRIES >= <n> in <env> and restart` warning (an old env keeps working, loudly; nothing is refused; silent with `PRIMARY_SELF_FENCE=false`, which has no isolation rung), and the start banner prints the computed time: `Inet retries:      6 (≈ 30s to the Internet-lost demote; floor 30s)`. Primary only: the standby carries no Internet rule.
  - **Recomputed:** the timing derived from the old 13.5-16.5 s figure now reads 24 to 34 s (six rounds; about 10.5 to 17 s for the three the default had) - `docs/SAFETY.md` (the margin's derivation: the bound stays 34 s, 170 + 8 = 178, rounded up to 200 - the Internet-lost rung moves from far below the bound to at it and is not what it rests on; the cross-node table's internet-lost row; a new paragraph, *The Internet-lost floor*), `docs/DEPLOYMENT-MANUAL.md` (the failure scenario, the binding-case note, the two timeline blocks, an rc2 knob row), the standby daemon's and its template's margin comments.
  - Tests: new `tests/test_connectivity_floor.sh` (the default in the daemon and template, the warning at 3 rounds and not at 6, the demote after exactly the configured number of failed rounds through the real main loop, controls); claim rows and put-back controls in `tests/test_ag_texts.sh`.

### v0.7.0-rc1 — release candidate (v0.7 line, unreleased)

- **rc1 fix round 2 (F18) — the hard stop no longer masks the unit; a requested stop is what `Restart=` respects.** Since v0.6.9 (H2) the self-fence's hard stop - a demote or give-back that wedged, and the
  primary's hung-holder rung - ran `systemctl mask --runtime <unit>` before the direct kill when `systemctl stop` had failed (the rung's fast branch, which skips the stop, always did), to keep
  `Restart=always` from resurrecting the validator. Measured on systemd 255 (a real host and a replay): `mask --runtime` writes `/run/systemd/system/<unit>` -> `/dev/null`, but a unit file under
  `/etc/systemd/system` takes precedence over `/run` (systemd.unit(5), the unit load path), so the unit stayed `loaded` with `Restart=always` and the validator was restarted 1.1 s after the SIGKILL. The H2 mask was
  inert for a unit under `/etc/systemd/system`; what caught a resurrection was the re-verify (`HARD_STOP_REVERIFY_SECS`, default 15 - unchanged), which turns it into `HARD STOP FAILED` instead of a false ✅.
  - **What protects a direct kill from `Restart=` is a requested stop** (systemd.service(5): a unit stopped by `systemctl stop` - `--no-block` included - is not restarted; the stop job is queued before the process dies,
    so the death ends the job instead of starting a restart). The normal ladder is the same minus the mask: `systemctl stop` (blocking, bounded at 15 s + 5 s kill grace) is the request, then SIGTERM, 2 s, SIGKILL, verify, re-verify.
  - **The fast branch** (the primary's ladder, for a validator process in state T or D, which cannot handle SIGTERM) still skips the blocking stop, but now sends `systemctl stop --no-block <unit>` (bounded) right before the
    SIGKILL, records the unit's `ActiveState` (bounded read; logged - `deactivating`, `inactive` or `failed` expected, otherwise one WARN) and kills at once. A failed request is a WARN too and the kill goes on: the re-verify is
    the catch for anything a stop request cannot promise. The `HOLDER HUNG` page names the branch: `fast: process state T, blocking systemctl stop skipped (stop requested with --no-block)`.
  - **Pages:** the two `(unit masked)` success pages (`PRIMARY SELF-FENCE — HARD STOP ✅ (unit masked)`, `STANDBY SELF-FENCE — HARD STOP ✅ (unit masked)`) are one page each now, whichever way the stop went: the unit is
    stopped by a requested stop (`Restart=` does not apply) and the page says to recover with `systemctl start <unit>` on the UNSTAKED identity. The page for a resurrected validator ends `INTERVENE NOW (systemctl stop <unit>)`
    (it said `systemctl mask --runtime <unit>; then stop it`).
  - **Recovery** after a hard stop is `systemctl start <unit>`: the validator comes up on its own UNSTAKED identity, as every start does; there is nothing to unmask. A mask that a v0.6.9 daemon left behind is `--runtime`:
    a reboot clears it, and `systemctl unmask --runtime <unit>` removes it. The fence script's own stop ladder (`systemd/failover-fence.sh`) is not part of this change.
- **rc1 fix round 2 (F19) — the hard stop waits for the killed validator to be gone.** After the SIGKILL the ladder read the process once, 1 s later, and called it "still running" (`HARD STOP FAILED`, and for the hung-holder rung a false `HOLDER HUNG — HARD STOP` verdict "did NOT confirm") whenever it was not gone yet: a validator with a large resident set takes seconds to be torn down (about 2.4 s measured for ~150 GB), so a stop that had worked was reported as a failure and the fence kept retrying.
  - **New knob `HARD_STOP_EXIT_WAIT_SECS`** (default 15, floor 1, validated at startup in both daemons, in both env templates and both wizards): after the SIGKILL the ladder polls the validator once per second - `_watchdog_sleep 1`, a pet per second under the armed unit - for up to this many seconds. It calls the stop FAILED only when the process is still there at the bound (the page says `still running (pid N) Ns after SIGKILL`); a process that is gone logs `[self-fence] validator pid N gone Ks after SIGKILL`. The H2 re-verify (`HARD_STOP_REVERIFY_SECS`) then runs exactly as before. The same bound in the primary's fast branch, the primary's normal ladder and the standby's ladder. The rung's timing (the validator dead 48 to 51 s after the hang on the fast branch) is the moment of the SIGKILL and does not move.

- **AG-3 (rc1) — the armed cold take under Alpenglow, opt-in; the holder's gap rule and hung-validator rung; unit and ceremony hygiene.** A standby with `AG_ARMED_TAKE=true`
  (default `false`; only the literal `true` arms, anything else is not armed and says so once at start) takes the staked identity itself - cold - when every gate
  of the page has said "take now" and a readiness margin also holds. The primary never takes, armed or not. Every figure and limit:
  [docs/SAFETY.md — Armed cold take](docs/SAFETY.md#armed-cold-take-opt-in-rc1).
  - **The stop is fail-closed:** `if ! _ag_take_allowed` - an undefined predicate withholds (the AG-1 form let it fall through). The `TAKEOVER WITHHELD` page names whether the
    spare is not armed or armed but held by the margin; `DRY_RUN` on an armed spare evaluates the margin and pages `[DRY RUN] WOULD TAKE STAKED (Alpenglow cold take)`.
  - **The readiness margin:** `AG_TAKE_MARGIN_SLOTS=200` (digits only and ≥ 150, or the daemon refuses to start; a leading-zero spelling is accepted and normalized at start, and the take itself accepts only the canonical form): the spare's finalized slot (its root under Alpenglow) minus the holder's
    last observed `lastVote` must reach it; a failed read, a missing baseline or an unusable knob holds the take. One more bounded local read in the act-then-alert window: two bounded local
    reads (the veto, then the margin).
  - **The take is voter-first (G4):** `authorized-voter add` first, then `set-identity --do-not-require-vote-history` (agave and Jito-Solana 4.4.0). A failed or timed-out voter add stops the take
    (`TAKEOVER BLOCKED — authorized-voter add failed`). Reason (A8): an identity before its voter opens a HotSpare / NonVoting window, measured on 2026-10-06 and on the testnet pair on 2026-11-02.
  - **The holder's gap rule:** `HOLDER_GAP_DEMOTE_SECS=30` (floor 20): a staked holder whose monitor did not run for that long (a frozen or suspended host) demotes itself right after the cycle's
    identity read. Pairing rule: the spare's `TAKEOVER_DELAY` ≥ that + 30; `TAKEOVER_DELAY` stays 60 (the standby's floor) = that sum - pinned by the `facts` job together with the other armed-take defaults. An armed spare whose `TAKEOVER_DELAY` is below 60 refuses to start (`DRY_RUN` is no exception); one that is not armed logs a warning.
  - **The hung holder's rung (AG-3.8):** `HOLDER_UNREACHABLE_STOP_SECS=30` (floor 20): a validator last seen STAKED whose identity stays unreadable for that long is hard-stopped by its own daemon when it is
    still the same process, LOCAL `getSlot` is silent and the vote account's `lastVote` is frozen while the cluster tip advances (`HOLDER HUNG — HARD STOP`); any doubt is a page, never a kill
    (`HOLDER UNREACHABLE — not stopped`). A process in state T or D skips the blocking `systemctl stop` (the fast branch of the ladder; since rc1 F18 it asks for the stop with `--no-block` right before the SIGKILL - see the first entry of this section). Reason, measured on the pair (S11a): at 4c6bbc5 the daemon never fenced a SIGSTOPped
    holder - it paged once, kept the identity and voted again on SIGCONT. The unit's `MainPID` is now the validator pid the ladder kills (pgrep stays the fallback). A validator that restarted since the last readable identity read (a crash and a restart on the unstaked identity: the identity unreadable, the local RPC silent, `lastVote` frozen while it loads) is never stopped: the rung compares the process's start time with the last readable read, logs one INFO line and stays quiet until the identity reads again; a start time it cannot read is a page (`cannot tell a hung validator from a restarted one`), never a kill.
  - **Unit and ceremony:** the monitor unit carries an `ExecStop=` that re-sends a lost TERM; `failover arm` refuses a real arm without a readable `LEDGER_PATH` (precondition `P6-ledger`) and
    verifies that the rendered monitor unit carries the `ExecStop=`; both deploy scripts now write the ledger directory they detect into `LEDGER_PATH`.

- **Block 7, trimmed for rc1 — what the armed pair and the monitor-only phase still need.** One suite, `tests/test_block7_rc1.sh`, one section per item.
  - **B7.1 — `_validator_pid` is the validator, never an admin client of the daemon (Block 7, rc1).** `pgrep -x agave-validator | head -1` could answer a bounded admin call of the daemon itself or of the operator
    (`agave-validator --ledger L set-identity | authorized-voter | contact-info | monitor | exit | wait-for-restart-window` has the validator's process name and runs while the hard stop runs): the hard stop then
    killed the client, called a hung STAKED holder "still running" (`HARD STOP FAILED`) and left it voting; in the fence script and the arm ceremony the pid names a systemd unit through its cgroup, so a client of the
    monitor unit could be taken for the validator's unit. Now the unit's `MainPID` comes first in BOTH daemons (the standby's is new), and the `pgrep` fallback (the three process names as before, one `pgrep` per name, all hits)
    reads each hit's `cmdline`: a hit with one of the six words as an argument after `argv[0]`, as a whole word (`--identity /keys/set-identity.json` is not one; the word after `--ledger` is its value), is passed over; a hit with
    `--ledger` and no such word is preferred; a `cmdline` that cannot be read proves nothing (no readable `cmdline` at all = the first hit, as before); only clients alive = no validator, empty. The fence script and the arm
    ceremony carry the same selection and never ask the unit. **The `cmdline` read is bounded (B7.1b):** `timeout -k 1 2 tr '\0' '\n' < cmdline` in all four copies - a validator wedged inside the kernel can hold the mm lock that file takes, and an unbounded read would block the pid lookup (the hard stop, the fence's stop path, the ceremony's check) with it; a read that times out is a `cmdline` that cannot be read, so that hit is not a client and is answered as the floor. Pinned by `tests/test_block7_rc1.sh` (B7.1), with mutants.
  - **B7.2 — one monitor per role per node:** `startup_checks` takes `flock -n -E 77` on `$STATE_DIR/.primary.lock` / `.standby.lock` (descriptor 8, held for the life of the process, released by its exit however it ends;
    a lock file left by a dead copy is simply unlocked) right after its three banner lines - only the lock file's own `mkdir` and open come before the `flock` - and before any identity read, fence-marker consumption or state-file access.
    A second copy - an operator's manual start beside the unit is the case - pages `SECOND INSTANCE REFUSED` once, logs that one line and exits 3, before it can consume a fence marker,
    read an identity or touch the state file; the first copy is unaffected. A guard, not a gate: no `flock` on the box, an unopenable lock file or a `flock` that fails for another reason is one warning and the daemon starts. The state
    dir is created 0700 when missing and keeps its mode when it exists.
    The units the deploy scripts write (`Restart=always`, `RestartSec=10`) carry `RestartPreventExitStatus=3`: a copy the lock refused is not restarted every 10 s into a page every 10 s (exit status 3 is
    the refusal's alone). The armed monitor unit is `Restart=no`, and a `Type=notify` unit whose main process exits before `READY=1` ends `failed` whatever the exit status - `failed` dispatches `OnFailure=`, the real
    fence, on a healthy validator (measured on systemd 255; `systemd/README.md`, "A refused second copy"). So under the armed unit (`NOTIFY_SOCKET` and `WATCHDOG_USEC` set) the refused copy sends `READY=1` after its page and
    exits 3, and the monitor skeleton carries `SuccessExitStatus=3` once: the unit ends `inactive`, nothing is dispatched; outside the unit nothing is sent. Units installed by an older deploy keep their old text until they are re-deployed.
  - **B7.3 — the state file is replaced atomically, and a file cut short is never read:** `save_state` writes `<state file>.tmp` beside the state file (mode 0600, same directory = same filesystem) and renames it
    over with `mv -f`, so a crash mid-write leaves the previous whole save (the old `> state` truncated first - a crash then lost the 600-s re-take lockout and the takeover cooldown that the armed take leans on).
    A state file that is empty or does not end with a newline (a number cut in half reads as a smaller, canonical one) is read by nothing: `load_state` logs one WARN and HOLDS the takeover cooldown and the re-take
    lockout (the primary: the recovery cooldown) IN FULL from now instead of starting them at zero. A file cut exactly at a line boundary and a file from before v0.6.9 load as before.
  - **B7.4 — fail-closed polarity at the two remaining Alpenglow stops:** the primary's re-take (`switch_to_staked`) asks `_ag_primary_retake_allowed` and the standby's pre-warm (`_prewarm_voter_add`) asks `_ag_prewarm_allowed`,
    both `return 1` (never) in rc1 and both used as `if ! …`: an undefined predicate withholds, as the standby's take has done since AG-3.1 (the AG-1 form, `if _ag_mode`, let it fall through). `_ag_mode` itself is unchanged.
  - **B7.5 (rc1) — the `DRY_RUN` monitor-only phase does not storm the operator.** A node on `DRY_RUN=true` runs the same decisions as a live one and only swaps the mutation for a
    log line and a page; a decision that holds for many cycles used to page on every one of them (the offline node every ≈ 5 s, the self-fence's `getHealth` path every 3 s, its
    frozen-slot path every ≈ 33 s).
    - **The primary's dry demote** (`switch_to_unstaked`, the one function every demote goes through: internet lost, the four self-fence signals, the holder gap rule, the vote-latency
      and delinquency escalations, the fence-rot demote) logs `[DRY RUN] Would switch to UNSTAKED — …` on every call and sends the `[DRY RUN] WOULD SWITCH TO UNSTAKED` page once per
      `ALERT_THROTTLE` (600 s) per reason. The reason with its digits stripped is the key, so a changing count or slot number is the same reason; a different reason pages at once and
      each reason has its own window (a partition that is both frozen and behind pages twice, not once per alternation). In memory, on the monotonic clock; the live demote is never
      throttled and the dry branch still returns 0. The self-fence's own pages (`LOCAL RPC SILENT`, `VOTES NOT LANDING`) are untouched.
    - **The standby's `Takeover cooldown: Ns remaining since last attempt`** (a WARN on every turbo cycle, 1 s, for the whole cooldown) and **`Re-take locked out after self-fence: Ns remaining`**
      (already one WARN per 60 s; the cycles in between logged nothing) are WARN at most once per 60 s per line - the first call at once - and the same text at INFO in between.
  - **B7.6 — one version string, the one the operator reads:** `FO_VERSION="0.7.0-rc1"` in each daemon and each deploy script. The start banner (`Solana PRIMARY/STANDBY Failover v…`), the two start pages
    (`🚀 PRIMARY/STANDBY v… started [DRY_RUN]` / `[LIVE]`), the deploy banner, the generated unit's `Description=` and the deploy test messages said `v0.6.9` / `v0.6.10` on a v0.7 daemon; they now say the constant.
    `solana-primary-failover.sh --version` / `solana-standby-failover.sh --version` print `<name> <FO_VERSION>` and exit 0 before anything else runs (only when the file is executed - a sourced copy never exits). The `facts` job pins the
    four constants equal, equal to this heading's version, and carried by line 2 of both env templates, the title of `docs/DEPLOYMENT-MANUAL.md` and the two start-page entries of `docs/NOTIFICATIONS.md`; no printed label of
    those scripts may carry a literal version. The tag name stays the release gate's business - the constant is the string the operator sees.

- **AG-1 — Alpenglow mode: by default FO never takes the staked identity automatically** (the one opt-in, the armed cold take, is
  AG-3 above). Always on, no knob turns the mode off; every figure and limit is in
  [docs/SAFETY.md — Alpenglow](docs/SAFETY.md#alpenglow-mode-v07).
  - **The stop:** the standby's `take_staked_identity` and the primary's `switch_to_staked` (`RECOVERY_MODE=rpc`) return right after the
    own-view veto, before the `DRY_RUN` branch and every admin-socket call - since AG-3 the standby goes on only when it is armed and the
    readiness margin holds (the cold take, voter first: AG-3 above); the pre-warm (`PREWARM_VOTER_ADD`) is inert. One page per
    episode, `TAKEOVER WITHHELD` / `RECOVERY WITHHELD — Alpenglow mode`, with the holder's silence, this node's finalized slot and
    `getHealth` class, its version against `MIN_VALIDATOR_VERSION` (default 4.4.0), the VAT admission, the vote-history state and the
    operator path; repeated at most once per `ALERT_THROTTLE`.
  - **The tripwire** reads the right feature account (`A1pengvuM6JEcyNuTnMqepBKhwHE3N6PmUrdATGawhJS`, Feature account, base64) and only reports.
  - **Vote history:** `vote_history-<staked pubkey>.bin` is classified and logged (sha256 after a confirmed demote), never touched; the
    primary demote no longer deletes the tower (the knobs `TOWER_PATH` and friends are gone).
  - **VAT admission:** `getVoteAccounts.epochVoteAccount` (with `keepUnstakedDelinquents`) is read on a schedule; a *vote-based* demote
    is withheld, with a page, while the vote account is not in the epoch's vote set — a VAT lapse looks like a dead holder.
  - **Readiness:** the running version from `getVersion` (`solana-core`), and the class of every local `getHealth` answer
    (`ok` / `behind N` / `unknown` / `unreadable`; Alpenglow answers Unknown while votor has seen no finalized slot).
  - **Slots and seconds:** every conversion on an Alpenglow path comes from the slot-params table's two ends (2.5 and 5 slots/s;
    4.667 measured); the wizard's `MAX_DELINQUENT_SLOTS` preset is 24 (was 15).
  - **Texts:** the startup `--identity` is this node's own unstaked keypair, never re-pointed (the `identity.json` symlink advice is gone);
    the tower / `--require-tower` switch-back is the warm swap; every text that promised an automatic takeover says what Alpenglow mode
    does or is marked *retained path*.
  - **Tests:** the TERM-trap race of (12e) fails fast and by name instead of running to the suite cap
    ([docs/SAFETY.md](docs/SAFETY.md), *Known bash behaviour*).
  - **Review round:** the standby logs a `MAX_DELINQUENT_SLOTS` of 1–23 once at start (below the new preset; log only, no page — an existing env
    file keeps its value); the page's decision point is documented as up to ≈ 27 s (five reads at 3 s each, plus the vote-history hash bounded at
    12 s); three leftover promises of an automatic take are rewritten (README, the standby env template, the systemd README) and the README names
    the version floor (`4.4.0`); `_vat_reason` no longer leaks a global when jq fails; the CI facts job gains a crude line grep for a deletion
    under a vote-history, tower or ledger path (the suite census stays the real one).

- **Block 6.3.1 — the spare's own view: detection on the slow reliable view (finalized), a veto on the fast one
  (confirmed).** The spare's own node (`LOCAL_RPC`, the one input no `TIER2`/`TIER3` intermediary can splice)
  now testifies at every take, and every piece is veto-only: it can turn a take into a hold, never the reverse.
  Every residual and number lives in `docs/SAFETY.md`: [the spare's own view](docs/SAFETY.md#the-spares-own-view-v07-block-631) and,
  every crossing of the holder's fence and the spare's earliest take, [the cross-node invariant](docs/SAFETY.md#the-cross-node-invariant).
  - **Explicit commitments:** every `getVoteAccounts`/`getSlot` body in both daemons names its commitment
    (detection reads `finalized`, agave's default — behavior-neutral); a census parses every body with jq.
  - **The own bank restarts the countdown:** the own bank's holder-voting evidence (a not-delinquent own-bank read with
    a positive basis, a `lastVote` advance, or a VOTING veto) is a fourth takeover-anchor input; watchdog-elapsed's
    silence restarts with it (`[elapsed-own]`); reset at every episode close; the witness fast path never skips it.
  - **One bounded local veto read before the switch**, on every take path (the standby's `take_staked_identity`, the
    primary's `switch_to_staked`): one `LOCAL_RPC` batch (`curl -m 2`) after the fresh re-check and before the `DRY_RUN`
    branch. A failed read vetoes, a voting holder re-anchors, and the spare's own confirmed head must have advanced past a
    sample no older than `OWN_HEAD_H` = 16 s. The act-then-alert rule: **no network, no alerts; one bounded local veto read allowed.**
  - **The spare's own head:** sampled before every external read of the take cycle (a structural census); watchdog-elapsed's
    `[elapsed-rate]` layer abstains below an average of 2.5 slots/s; `N_HEAD` = (`MARGIN_ELAPSED` − 1) × 5/2 = 22 slots.
    This narrows the slow-cluster residual; it does not retire it.
  - **Small calls:** Tier 1 is the node's own health verdict (`LOCAL_HEALTH_MAX_BEHIND` enters no decision); a failed
    latency reference is no longer holder-voting evidence; the holder's opt-in latency demote reads its payload first
    (not part of the cross-node invariant); `failover arm` refuses a symlinked or non-canonical state directory before
    creating anything, unless a symlink is raced onto the path mid-arm (a local root's race, named in SAFETY).
  - **The fresh re-check is the 6.3 build's, unchanged** (two changes tried in review opened take-while-voting paths and
    were reverted). Residuals, named in SAFETY: the mirror world (6), the 6.3 build's own; the starvation (7), introduced
    by this block's own-view veto (Block 6.3 has none and takes these holders): a `TIER2` failing slowly (a timeout, an
    error answered late) with a slow `TIER3` leaves the veto no fresh baseline — a dead holder is never taken over, loudly
    (`⚠️ Take VETOED by this spare's own view (it could not testify): …`, then `⚠️ TAKEOVER STARVATION: …`); availability.
  - **No relinquish-proof gate in this release** (6.4 wires it; the attestation pages say so): the take follows v0.6.x semantics, which
    the re-check and the veto can only hold. CI: every page sent has an entry in `docs/NOTIFICATIONS.md` (a status — an `alert`'s, a
    direct `send_webhook`'s title — as a whole code span, a heading as a whole span or the opening of one followed by "…" or a blank and "…").
  - Tests: `test_own_view`, `test_d6_holder` (new). `PATH` clients: `run_all.sh`'s stage (4), every leg; inet sockets: `tests/strace-hermetic.sh`.
    A check that cannot run here (a control whose earlier-release baseline this repository does not ship, a host without
    `shellcheck` or `flock`) prints `⏭ SKIP`, never ✅. The two attestation pages open with the verdict and the fix.

- **Block 6.3 — the watchdog-elapsed proof provider (attested time), the spare's observation surface
  as a standing property, and the holder-side hardening of five review rounds.** Every residual and
  every number lives in `docs/SAFETY.md`, linked here.
  - **The provider** (the second behind the 6.1 proof gate; `[elapsed-provider]`, byte-identical in
    both daemons; armed + spare + registered only — zero reads and zero events anywhere else): it
    registers at startup only over a pairing token that classifies ok at the one derivation site, and
    answers PROVEN only when the silence observed on the spare's monotonic clock (restarting at every
    stamped blindness, counted from the adoption of the token in force) reaches `elapsed_floor` =
    W + B + `MARGIN_ELAPSED`, one fresh same-vantage read still shows the episode baseline, and the
    payload's cluster-max is within ±`N_HEAD` of this spare's own head read right after it. A verdict
    is withdrawn — never extended — past `PROOF_MAX_AGE`, when the seam moves under it, or when the
    stored token (keyed on its full line and file identity) no longer licenses it; a symlinked token or
    token directory never proves. Unwired (6.4). Its numbers:
    [slot time](docs/SAFETY.md#shared-vantages--the-spares-observation-surface-a-standing-property-v07)
    and the head cross-check, its own cost and age, in the same section.
  - **The spare's observation surface (D0)** — [Shared vantages](docs/SAFETY.md#shared-vantages--the-spares-observation-surface-a-standing-property-v07):
    on every configuration watchdog-elapsed's silence and the vote-FROZEN observation are one
    `TIER2`/`TIER3` input; the own bank's scope, the partitioned and lagging spare, forged G2 on shared
    vantages — measured on the real loop (`test_elapsed_provider` §11), most of them flipped by 6.3.1.
  - **The spare's take path:** span starts stamped after the read that establishes them; one
    canonical-integer validator (`_canon_uint`) for every external integer; an aborted main loop exits
    1; the Tier-1 and reference reads petted; the own-bank reference read first; `TIER2` re-reads the
    holder's `lastVote` after its reference.
  - **The holder's self-fence:** non-canonical input fails toward the fence; `load_state` decides per
    value; the restore floor (`SELFFENCE_RESTORE_CONFIRM_SECS`); the differential bar and the seven
    named residuals — [Holder self-fence](docs/SAFETY.md#holder-self-fence-the-differential-bar-and-its-named-residuals-v07-block-63).
  - **The heredoc guard (27)** in `test_installer_guardrails`; the standby deploy script's env heredoc
    ran `failover arm` as a command substitution (bare backticks in a comment) — escaped.

- **Install-verification claims aligned to the mechanism (docs, comments and one runtime output
  line; no logic change).** `install.sh`'s header, `SECURITY.md` ("Verifying what you install") and the README
  install paragraph promised more than exists: a signed release tag verified with `git tag -v`
  against a maintainer key at zim.one, and fail-closed `SHA256SUMS` verification with "no
  continue-without-verification path". The facts, checked against the tags themselves: `v0.6.9`
  and `v0.6.10` carry NO signature (annotated tags, zero signature blocks) and NO `SHA256SUMS`
  (neither tag contains a manifest), so for both — including the installer's default version —
  downloads are checked by SYNTAX ONLY, and the installer's own code already says so aloud
  (`PRECHECKSUM_VERSIONS` warning); the script verifies no signature at all. The texts now say
  exactly that: v0.6.x tags are unsigned and will stay so (published tags are never rewritten);
  checksum verification is fail-closed from the first manifest-bearing release on; tag signing
  starts with v0.7, after the maintainer key is published outside GitHub. The one line every
  install prints was wrong too: "Newer releases are checksum-verified; consider installing the
  latest version" — no release is checksum-verified today, and the latest IS v0.6.10, so the
  advice led nowhere. It now reads "Checksum verification starts with the first release that
  ships a SHA256SUMS manifest (v0.7)" — true now and after v0.7 (output text only, no logic).

- **Ratification follow-ups (Block 6.2).** The shared-vantage STANDING CONDITION now reads
  word-identically at every site an operator can meet it — `failover arm` precondition P6, the
  arm's end-of-summary, the armed spare daemon's startup WARN, and `docs/SAFETY.md` — so the
  sentence seen once at the ceremony is the sentence found by `grep` in a log a month later;
  each site keeps its own MEASURED clause and fix text around it, and a suite assert
  (`test_g2_provider` (9e)) fails on a reworded copy (guarded duplication, the `_pairing_crc`
  precedent). The `N_HEAD` coupling gains its condition AT the derivation site, recorded before
  anyone is under pressure: if Block 10 measures vantages failing the head cross-check and
  takeovers starving, the response is to raise `MARGIN_ELAPSED` — which raises the elapsed floor
  with it — never to relax `N_HEAD` alone; the coupling is the property the derivation exists
  for. And `tests/run_all.sh` gains SYMMETRIC failure diagnosis: the 4.4 "diagnosis, not just
  detection" fix had landed only on the printed-FAIL-but-exit-0 branch, so a plain non-zero exit
  recorded a bare suite name while the single reusable `$_suite_out` was overwritten by the next
  suite — a one-off failure left nothing to analyse. That branch now prints the exit code, the
  `❌` lines if any, and the output tail (a suite killed mid-run by `set -e`, a syntax error or a
  crash prints no `❌` at all — its last lines carry the reason), and EVERY diagnostic line in
  both branches is tagged with the suite that produced it (`exit rc=1 [test_x.sh]`,
  `tail [test_x.sh]: …`) — an untagged line in a log of 61 suites is unattached, and a grep by
  suite name missed it and read as "the diagnostics did not fire".
- **Block 6.2 — the G2 verified-demote proof provider (§2.4 + [rev3/№2]).** The first real
  provider behind the Block-6.1 proof gate, in a new `[g2-provider]` twin region (byte-identical
  in both daemons; armed+spare+configured-gated — zero reads, zero events on every un-armed or
  unconfigured host, census-asserted). G2 inverts the proof's polarity: instead of "the holder
  looks gone", it demands a POSITIVE observation that the demoted state is live NOW — the
  holder's unstaked ContactInfo at the staked identity's exact gossip endpoint (the F-A anchor:
  `set-identity` keeps ports) observed at T1 and STILL present ≥ `G2_DELTA=60 s` later on the
  SAME two pinned vantages from distinct failure domains (`G2_VANTAGE_A`/`G2_VANTAGE_B`, default
  `TIER2_RPC`/`TIER3_RPC`). A live publisher re-signs its unstaked ContactInfo every ~7.5 s and a
  stale entry cannot survive 30 s in a remote CRDS table, so survival across the hold proves a
  live publisher holds the unstaked key on that box — which, by the vote gates, means the box
  cannot sign staked votes. DELTA = 30 s provable CRDS bound + `G2_CLOCK_BUDGET=25 s` vantage
  clock budget + 5 s purge granularity/rounding, derived at ONE census-guarded site; G2's floor carries NOTHING of W+B
  ([6.0-COND-1] per-provider floors). Implemented as a per-cycle STATE MACHINE (baseline → T1 →
  hold → T2 → proven): the main loop is never blocked for DELTA — one bounded, petted read-batch
  per cycle (`curl -m 5` class), paced, zero sleeps, memory-only state (a restart mid-incident is
  cannot-determine, never a restored anchor). Every ambiguity fails toward cannot-determine or
  not-proven, NEVER proven; an environment must not be able to forge acceptance. Each snapshot is
  ONE JSON-RPC **batch** — a single POST carrying `getSlot(confirmed)` AND `getClusterNodes` with
  fresh per-request ids — so the freshness anchor is bound INTO the response that carries the
  proof (batching verified by execution against mainnet-beta/agave 4.2.1; members matched by id,
  never by array position). The layers: **batch shape** (not a 2-element array ⇒ cannot-determine
  — the anchor is unbound); **id echo** (any member, or the following `getBlockTime`, not echoing
  the id this cycle sent ⇒ cannot-determine: a stored/replayed answer carries stored ids);
  **slot-advance floor** (`G2_SLOT_ADVANCE_FLOOR = G2_DELTA = 60` slots — the vantage's own
  confirmed head, batched into the proof-bearing response, must advance across the hold; this
  layer trusts NO clock, and a stalled cluster lands cannot-determine: availability, never a
  take); **snapshot-freshness** (`getBlockTime` of that batched slot within ±25 s of the spare's
  wall clock — the block's ONE wall-clock read, pinned in CI); **[rev3/№2] node-table advance**
  (a byte-identical `getClusterNodes` RESULT 60 s apart is a TOTALLY frozen response, i.e. a
  naive cache ⇒ cannot-determine — the ratified control is red-first in the suite);
  **cross-vantage identity** (byte-identical node tables from both "distinct" vantages = one
  source wearing two names ⇒ cannot-determine + throttled page); **endpoint match** (a watched
  key at a DIFFERENT endpoint proves a publisher elsewhere, not this box ⇒ not-proven); **vantage
  distinctness tripwire** (identical/same-host vantage URLs at startup ⇒ CRITICAL page + G2
  permanently cannot-determine for the run); and, at the ARM only, `REFUSE[P6-batch]` (a vantage
  that cannot serve the batch) and `REFUSE[P6-vantage]` (both vantage names resolving to one
  address set). Two layers state their limits explicitly rather than over-claiming: node-table
  advance catches a totally frozen response but does NOT prove the unstaked entry was re-observed
  live (mainnet tables churn constantly — anti-replay duty belongs to the batched slot), and
  cross-vantage byte-distinctness is NECESSARY-NOT-SUFFICIENT for two failure domains (a source
  varying anything per vantage passes it; the enforceable half is the arm's resolved-address
  check, and two IPs of one provider remain an operator responsibility). Mid-hold absence on any
  vantage ⇒ NOT-PROVEN +
  full reset (the flip-then-flip-back kill: the ≤ 30 s CRDS expiry sits inside the 60 s hold); a
  proven verdict older than `PROOF_MAX_AGE` is WITHDRAWN and re-proven, never extended. The
  provider registers into the gate's registry at armed-spare startup and returns the structured
  verdict (observation_id carries gen + T1/T2 mono stamps; `observed_at` = the T2 read) — the
  gate's acceptance path gets its first real exerciser; the PAIRED posture line now prints the
  MEASURED registry (`proof providers registered: …`). The gate stays UNWIRED into any take path
  (wiring is Block 6.4); what G2 cannot see — flip-back-then-vote after T2 — belongs to the
  mutation-edge recheck's staked-vote pin, and the composition is stated at the verdict-minting
  site, and the SEVERITY of a false proof is stated there too: the gate is an ADDITIONAL
  requirement in front of the staked mutation, so a false PROVEN cannot by itself cause a take —
  it can only fail to BLOCK a take the pre-existing v0.6.x logic already authorized, and a
  double-sign needs BOTH a false G2 proof AND a false-frozen vote observation. New suite
  `tests/test_g2_provider.sh` (51 suites at landing): reds-first per detector, the ratified №2 control, the
  multilayer rule over the enumerated layer set (each layer neutered alone → the attack falls
  through to a NAMED surviving layer; ALL neutered → the forged acceptance red restored),
  boundedness/pet censuses from live event order, inertness censuses, constants census extended
  to `G2_DELTA`/`G2_CLOCK_BUDGET`/`G2_SLOT_ADVANCE_FLOOR` with injection reds, twin byte-parity.
  **Panel fix round (blockers + notes, in this same entry — the claims above describe the SHIPPED
  mechanism, not the first cut).** Two blockers were found by executing attacks against the first
  cut and are closed here. (1) The freshness anchor was a SEPARATE HTTP request from the
  proof-bearing read, so a vantage serving honest live `getSlot`/`getBlockTime` while replaying
  only `getClusterNodes` minted PROVEN; the batch + id echo + slot-advance layers above replace
  it. The earlier claim that "even a partially replayed vantage answers with the old slot's old
  time" was FALSE as shipped and has been removed everywhere it appeared. (2) The advance and
  cross-vantage detectors fingerprinted the WHOLE body while the proof is one extracted fact, so
  a frozen proof entry riding on mainnet churn — and one cache behind two names with a
  per-vantage nonce — both passed; the duty moved to the batched slot, the two layers kept their
  place with narrowed claims, and vantage distinctness gained the arm-time resolved-address
  refusal. Named residual, executed and NOT defended: an ACTIVE, PROTOCOL-AWARE intermediary that
  splits the batch, forwards `getSlot` live and answers `getClusterNodes` from storage under our
  id. Binding raises the bar from passive cache/naive replay to that; it does not clear it, and
  no unsigned snapshot protocol can. Also in this round: presence now scans ALL gossip values for
  the watched key (the old `head -1` read an elsewhere-first topology as absent — a false
  negative that also killed attempts mid-hold); `_g2_url_host` handles bracketed IPv6 (two IPv6
  vantages used to collapse to host `[` and trip the same-host tripwire with a false reason); the
  spare closes its G2 episode when it observes ITSELF staked, so an attempt can never span the
  spare's own staked tenure; and the clock-budget attribution is corrected — the ±budget compare
  bounds a vantage's CHAIN-HEAD lag, not the local system clock CRDS purge depends on, which is
  now a named residual in `docs/SAFETY.md`. The batch merged two reads into one, so the region's
  per-op pet census moved 5 → 4 per daemon (totals 42/43 → 41/42 at landing; `tests/test_monitor_fence_integration.sh`
  (14b) pins 51/56 at this release, definition lines included) and its worst added per-cycle gap fell
  36 s → 24 s; the CI wall-clock pins were re-derived and did not move (21/22 at landing, 22/23 at this release).
  **Reviewer conditions (second fix round, in this same entry).** (C1) The severity statement
  above — "a double-sign needs BOTH a false G2 proof AND a false-frozen vote observation" — is
  formally true but MEANINGLESS on the default config, where `G2_VANTAGE_A`/`G2_VANTAGE_B` derive
  from `TIER2_RPC`/`TIER3_RPC` and every vote-liveness reader iterates exactly those: one
  protocol-aware intermediary in front of a shared vantage supplies BOTH halves, so the gate's
  additivity does not hold there and the named active-intermediary residual is not bounded by the
  composition. That is now MEASURED and said out loud rather than left implied. `failover arm`
  compares each vantage against each tier (normalized URL, host, and resolved address set where a
  resolver exists), prints which vantage matched which tier BY WHICH COMPARISON plus the
  consequence and the fix, and re-states it in the end-of-summary; the distinct case prints its own
  measured "vantages are SEPARATE" line, so a clean result is never a silent pass. It is a
  DEGRADATION, never a refusal — most operators run exactly two RPCs, and refusing would leave the
  spare un-armed. The armed daemon logs a URL-level version at startup (`log_warn`, not a page: the
  condition is config, constant for the run; no DNS in the daemon — the arm owns resolution, said
  so in the text). The recommendation — a THIRD endpoint in a SEPARATE FAILURE DOMAIN, meaning a
  different operator — is in `docs/SAFETY.md`, the manual's knob table, the standby env template
  and the installer's rendered env. (C2) The constants return to the project's own CRDS research
  record: `G2_DELTA` 50 → **60 s**, `G2_CLOCK_BUDGET` 20 → **25 s**, `G2_SLOT_ADVANCE_FLOOR` 50 →
  **60** slots (coupled as before). §2.4 deployed 50/20 for ONE reason — to fit the hold inside
  the 60 s un-armed timer — and that reason died when [6.0-COND-1] made proof floors PER-PROVIDER:
  `verified-demote`'s floor is its own hold, never `TAKEOVER_DELAY`. The record's residual
  ("both clocks >25 s wrong simultaneously") is stated against 25 s, so the smaller budget was
  widening the residual it was meant to bound. Cost, named: `verified-demote`'s branch answers
  ~10 s later; the timer path is unchanged because the gate is additive. The stale comment
  claiming `PROOF_MAX_AGE=50` equals G2's DELTA "by numeric COINCIDENCE" is corrected — the
  coincidence dissolved, and no code path assumes any ordering between the two (audited). Every
  suite fixture sized for the 50 s hold was re-derived above 60 s, and the coupling controls'
  mutant numbers with them (budget 25→35 ⇒ DELTA 70, the decoupled control static at 60).
- **Block 6.1 — spare-side proof-gate skeleton + pairing-token intake at the spare arm.** Block
  6's cost model inverts Block 5's: the worst outcome is DOUBLE-SIGN (the spare taking while
  the holder is alive), so everything below fails toward NOT-taking and toward REFUSING to arm.
  New `[proof-gate]` twin block (byte-identical in both daemons; structurally inert today:
  armed-gated AND role-gated, zero events on every un-armed host — census-asserted; NOT wired
  into any take path — wiring is Block 6.4): `require_relinquish_proof` consumes STRUCTURED
  verdicts (k=v records — proven/provider/observation_id + the Block-3 freshness triple +
  `observed_at`), refuses with zero registered providers, and returns a distinct `bypassed`
  outcome only under the exact-`true` `ALLOW_UNFENCED_TAKEOVER` lever (screams at every armed
  start AND per bypassed take). Floors are PER-PROVIDER, never global: `_derive_proof_floors`
  is the ONE derivation site — `elapsed_floor = W + B + MARGIN_ELAPSED` (=100 at the shipped
  30/60) with `N_HEAD = slots(MARGIN_ELAPSED − 1)` (= 22 at the shipped `MARGIN_ELAPSED` = 10; this block built it
  as `slots(MARGIN_ELAPSED)` = 25) COUPLED mechanically (staleness tolerance
  cannot be raised without visibly raising the floor); `PROOF_MAX_AGE=50` is derived from a
  full verdict→mutation read census (the recheck's sampler worst = 2×`curl -m 10` + 2 armed
  pets + glue = 36 s; healthy path 2–4 s — convergence proven with margin) and enforced at the
  MUTATION EDGE by `_proof_age_edge_check`, which refuses absent/0/garbage AND future-dated
  (negative-age) `observed_at`. The spare arm gains P5 pairing-token intake
  (`ARM_PAIRING_TOKEN`): crc/shape re-verified with the 5.3 emission's exact mechanics (one
  `_pairing_crc`, byte-identical in three copies), refusals with MEASURED-vs-REQUIRED texts —
  `P5-token-crc`, `P5-bound` (BOTH directions: `relinquish_bound <= TAKEOVER_DELAY` from
  above, and W/B bounded into `[1, PAIRING_BOUND_MAX=3600]` — the panel's L-1 blocker: a
  crc-valid token with W near 2^63 wrapped `elapsed_floor` NEGATIVE and logged a healthy
  PAIRED; the derivation site now also asserts floor convergence, `>0`/`>=W`/`>=B`, as an
  intake-independent backstop), `P5-floor` (the reviewer's floor MINIMUM: `W+B+MARGIN >=
  TAKEOVER_DELAY` — arming must never make the spare FASTER to take than not-arming;
  watchdog-elapsed stands on time, the weakest evidence kind, so its floor must dominate the
  un-armed timer path BY CONSTRUCTION; `MARGIN_ELAPSED` is READ from the installed daemon's
  single derivation site, never re-declared; the twin backstop re-asserts `floor >=
  TAKEOVER_DELAY` against on-disk-planted tokens and refuses an uncheckable delay),
  `P5-staked-unstaked` (per-entry zero-stake verification of `PRIMARY_UNSTAKED_PUBKEY` via
  bounded RPC — a staked "unstaked" key inherits the ~48 h CRDS extended_timeout and silently
  breaks G2's expiry math; degenerate/empty `getVoteAccounts` bodies are cannot-verify and
  REFUSE), and `P5-store` (tmp+mv+verify persistence). A `fence=page-only` token pairs but
  buys NOTHING on the time path; no token / invalid token / page-only = the §2.7 LOUD
  unpaired posture: CRITICAL page at every armed start, a standing line on the heartbeat
  status surface, and end-of-summary warnings in the arm and the standby wizard. SAFETY.md
  names the stale-bound re-arm residual (a holder re-armed with larger bounds + a forgotten
  re-pair is a double-sign direction the spare cannot detect by construction; the holder's arm
  refusing to complete without printing the token is the operational protection). New suite
  `tests/test_proof_gate.sh` (50 suites at landing): reds-first, forged-token matrix, per-signal
  mutation controls (incl. the defense-in-depth pair: one neutered floor layer does NOT reopen
  the hole, both neutered restores the red), broadened constants census
  (`local`/`declare`/`export`/`readonly`/arithmetic spellings all bite).
- **Block 5.4 — fence-rot detection + `FENCE_ROT_GRACE` escalation (§2.1-rev2.1 №2).** The
  pairing token attests the holder's fence at pairing time only; the spare cannot see
  post-pairing rot — so the ARMED holder now re-verifies its own effective fence properties
  every `FENCE_ROT_CHECK_SECS` (default 60, floor 10) in a new `[fence-rot]` twin block
  (byte-identical in both daemons; structurally inert outside the armed unit — zero systemctl,
  zero pages on every host today, event-log-asserted). Every demote-vs-page classification is
  container-VERIFIED on systemd 249 (fleet floor) AND 255 (design record
  `verify-rot-properties.md`, private tree): fence unit gone/replaced/masked/`bad-setting` and
  monitor `Restart≠no` / `OnFailure` not naming the fence are demote-class (on 249 a
  `Restart=always` monitor NEVER dispatches the fence — watchdog kills included; the masked
  shape that matters is the /etc unit file replaced by a /dev/null symlink, invisible to
  `test -e`); `WatchdogSec` config drift (read via `systemctl cat` — the show-side
  `WatchdogUSec` is runtime-only and reload-immune), `StartLimitIntervalUSec≠0`, both-units
  XOR and a not-loadable monitor unit (whose other show keys are STUBS — never classified) are
  page-class: CRITICAL page, no demote clock; a failing systemctl is cannot-verify — NOT rot,
  paged only after a 4-sweep blind streak. Demote-class drift opens an EPISODIC escalation
  window: immediate CRITICAL page naming the exact broken element + exact fix command
  (re-paged per `ALERT_THROTTLE`), graceful self-demote through the daemon's EXISTING demote
  path only after `FENCE_ROT_GRACE` (default 1800, floor max(600, `ALERT_THROTTLE`) — both
  reasons in the validation error) of persistent verified rot while verifiably STAKED
  (unreadable identity at expiry = no demote, keep paging; heal = resolution + a FRESH window
  for any re-rot). During the grace the holder is voting and paging, so the spare's
  silence-based path cannot fire against it — the window adds no double-sign exposure (the
  reasoning lives as a comment at the grace check). New suite `tests/test_fence_rot.sh`
  (49 suites at landing): reds-first against the pre-5.4 daemons (armed+masked-fence → zero pages, zero
  reads, no clock — logged), per-property red→green, measured episodic table
  (rot→heal→re-rot → demote at 240+grace, stale-anchor control at grace−history), never-instant
  and storm and first-immediate and gate controls (all `mutate()`-loud), both pet censuses
  (live event order + the one bounded `_rot_sysread` funnel), N-is-all systemctl census. The
  census surfaced a pre-existing UNBOUNDED `systemctl show … -p ExecStart` fallback in
  `get_validator_args` (both daemons) — bounded at the reviewer's GO condition with the
  `_rot_sysread` idiom (`timeout -k 2 5`): pre-Block-5 the bare read was harmless (daemon
  hangs, Restart=always), but under the armed Type=notify unit a wedged systemctl there
  blocked startup pre-READY — TimeoutStartSec → `failed` → OnFailure → a REAL fence on a
  healthy validator, the P1-capability trap from the other side. Case (19) pins the bound
  behaviorally (red observed: the bare call hung past the deadline on both daemons); the
  allowlist census asserts the bounded spelling. Docs: SAFETY.md holder-side self-enforcement contract, README knobs paragraph,
  systemd/README item 4 marked BUILT (zero-stake verification explicitly deferred to Block 6).
  **5.4 panel fix round** (3-lens adversarial panel; every fix reds-first, executed): the
  escalation anchor is now PER-SIGNAL — four plain first-seen stamps (file classification /
  fence LoadState / monitor Restart / monitor OnFailure) under one uniform rule: a firing
  signal opens its own window, a POSITIVELY-clean read closes it, a blind read leaves it —
  fixing the panel BLOCKER where a genuine fence heal under any blind sibling read kept the
  ancient anchor and a fresh rot demoted with 0 s of the 1800 s grace (executed on both
  daemons: demote at t=3000 where 4800 is correct; fixed = full grace + one resolution;
  continuous-rot-across-blindness semantics preserved and re-measured). Expiry demote ATTEMPTS
  are throttled at the rot call site (first immediate, then once per `ALERT_THROTTLE` with a
  suppression warn per skipped sweep — the un-completable-demote adapter storm was 60
  CRITICALs/hour; the per-attempt identity re-verify is unchanged), and the standby's
  keypair-blocked `give_back_identity` branch now PAGES (`GIVE BACK BLOCKED` — parity with the
  primary's `SWITCH BLOCKED`; it was silent). intent=none pages now state that a bare fence
  file drop-in will NOT clear the escalation (re-arm + monitor restart re-captures intent).
  Suite: the panel timelines as cases (both daemons), within-group split, never-positively-
  clean hold, stale-anchor + retry-storm controls; young-uptime first-page positives for the
  page-class and cannot-verify 0-sentinels (both were unkilled mutants); case 13 inverted to a
  fail-CLOSED allowlist census (command-position `if systemctl …` injections now bite); the
  live pet census extended through a rot+expiry sweep and the source stray-set widened
  (`$(timeout … systemctl` beside the funnel); (10a) now asserts the `[DRY RUN]` adapter title
  it always claimed; `_fence_rot_check`/`_rot_capture_intent` added to the HOLD baits; the
  pre-impl vacuity census corrected to the MEASURED sets (7 at land, 4 after this round —
  recorded in the suite header). 50→67 checks at landing; monitor skeleton R8 comment split per the
  container record (249: never runs; 255: re-dispatches per iteration — either way outside the
  one-hop contract).
- **Block 5.3 — the `failover arm` ceremony** (`failover-arm.sh`, repo root: SHIPPABLE — in
  SHA256SUMS, shellcheck, and the parse gate — but EXECUTED only by the operator at the v0.7
  rollout, upgrade-then-arm (docs/DEPLOYMENT-MANUAL.md, "Arming the fence"); nothing in this repository runs it). Structure:
  preconditions → probe → install → verify → token, every precondition refusing with the exact
  fix printed. Preconditions: self-v0.7 patsub-guard check on the installed daemons (the
  rev3.2 release condition self-enforced — the ceremony IS the upgrade-then-arm checkpoint);
  socat hard-required (§2.6, the SOLE armed transport — no fallback); busybox-flock `-w` probe
  (reviewer 5.2-GO: detected AT ARM and said aloud — WARN, not refuse); **unit `--identity`
  verification** (the 5.1 proc-gone residual discharged: real-arm REFUSES unless the validator
  unit's ExecStart carries the unstaked keypair; page-only proceeds with WARN; frankendancer
  states the stop-only posture and skips); the §2.3 one-arm-state announcement. The
  §2.1-rev2.1 end-to-end PROBE: a transient Type=notify pair (new `arm-probe` skeletons)
  rendered into ARM_RUNTIME_DIR proves stopped-petting → watchdog → `failed` → OnFailure
  ON THIS HOST before any armed state exists — the one READY pet that starts it IS the §2.6
  socat self-test; no marker → refuse. Install renders the monitor (role fill) + exactly ONE
  fence unit (page-only XOR real per DRY_RUN, stale sibling removed — the arm is the alignment
  mechanism), places the fence bodies (the ceremony is the only placer), **retires the legacy
  monitor before enabling the new one** (fix round 2 blocker: the wizards' pre-fence units
  `solana-failover.service` / `solana-failover-standby.service` — the full set either wizard
  writes or enables — are detected, stopped, disabled, and the retirement VERIFIED via
  `is-active`/`is-enabled` re-reads; any failure → `REFUSE[INSTALL-legacy]` with the manual
  commands printed, the new monitor NOT enabled, no token; the unit file stays on disk for the
  operator to delete. Two Restart=always monitors on one host share the env + state file and
  race set-identity — one demotes, the other re-takes inside the lockout; the fix is this
  ceremony step, not a daemon-side flock: a lock alone would turn the losing notify monitor
  into an exit before READY → `failed` → OnFailure → REAL fence on a healthy validator. The
  daemons' lock that Block 7 added (B7.2) is only a guard for a hand-started copy, and it is
  safe under the armed unit because the refused copy sends READY=1 and exits 3, which the
  monitor skeleton counts as success (`SuccessExitStatus=3`)),
  enables the monitor (the only `systemctl enable` of a Block-5 unit — supersession of the
  legacy deploy services is an ACTION the ceremony performs, not a plan), never touches
  the validator unit; post-install
  verify re-classifies and must agree (render→verify). The §2.1 pairing token
  (`v0.7|gen=N|watchdog=…|relinquish_bound=…|fence=…|host=…|crc`) bumps a persisted generation
  counter and the arm refuses to complete without printing it. New suite
  `tests/test_arm_ceremony.sh` (48 suites at landing): reds-first, every actuator stubbed, every root in
  mktemp (the hard boundary — no test touches /etc, /run/systemd, or a real systemd),
  refuse-gate mutation controls on every gate, arm↔fence byte-parity on the reused
  unit-discovery helpers.
  The fence's "(the arm ceremony (5.3) must verify …)" comments/marker text now read "verified
  at arm since 5.3" — daemon↔fence byte-parity twins untouched.
  **5.3 panel fix round** (3-lens adversarial panel on the arm ceremony; every fix reds-first,
  every executed attack re-run and shown dead): P1 now requires WATCHDOG CAPABILITY in each
  installed daemon (`_watchdog_active()` + ≥1 `READY=1` + ≥10 `_watchdog_pet` sites, all
  comment-stripped) beside the patsub guard — the panel armed a v0.6.10 daemon whose READY-less
  monitor would have fenced a healthy validator; P4 verifies the KEY, not the path string
  (readlink-resolve, derive the pubkey via the host's `solana-keygen`/`agave-keygen`, compare
  to the env's `UNSTAKED_PUBKEY` — a symlink-to-staked at the configured path now refuses;
  unverifiable refuses too, with the manual command printed and the documented dangerous
  override `ARM_ACCEPT_UNVERIFIED_IDENTITY=1` that WARNs loudly; multiple `--identity` flags:
  the LAST wins, said aloud); the renderer is structural (bash replace, no sed — `&`/`\`/`|`
  paths render byte-exact, the delimiter refusal gone with the sed) with per-file post-render
  content verification and a directory-at-destination refusal; probe markers are file-typed
  with stale-marker announce+clean (the panel's M-A mutation survivor, now killed by a case +
  control) and an unremovable-marker refusal; an un-removable stale fence sibling under REAL
  intent refuses (was WARN — §2.3's one-unit invariant); the generation bump is
  flock-serialized (bounded; absent-flock residual named) and verified to persist as a regular
  file holding the bumped value; the "only enable" claim is scoped to the Block-5 unit set
  everywhere it is printed or written; all five `systemd/*.skel` render sources joined
  SHA256SUMS (integrity artifacts for root-installed units); `tests/run_all.sh` dispatches via
  `"${BASH:-bash}"` (interpreter-drift class closed). Suite 56 → 85 checks at landing, mutation controls
  M1–M10. (5-lens adversarial verification panel; folded into the Block
  5.2 commit — every fix red-first, every panel mutant re-killed, every attack scenario re-run).
  **5.3 fix round 2** (reviewer blockers, both reds observed on a tool-bearing machine —
  docker bash:5.2 with socat/flock/util-linux installed): the arm suite's scenario PATH is now
  `"$STUB_DIR:$TOOLDIR"` with NO system path appended — TOOLDIR is a per-run dir of symlinks
  to the real host binaries for the arm's non-actuator commands (N-is-all by comment-stripped
  grep), so a DELETION stub means the tool resolves NOWHERE; the old appended `/usr/bin:/bin`
  made `STUB_NOSOCAT`/`STUB_NOFLOCK` vacuous exactly where the tools exist (every real
  validator host): with socat installed, (2a) ARMED with a printed pairing token where
  `REFUSE[P2-socat]` was expected (83/85, run_all 47/48 — reproduced, then fixed, then green
  on the same machine; standing non-vacuity tripwires (B6)/(B7) — asserting the exact PATH
  string the runner used (a snapshot at the deletion cases), never a locally rebuilt copy,
  so a runner-side PATH regression turns them red too; the flock-absent case (3c)
  is now exercised unconditionally on every leg). Plus the legacy-monitor retirement above
  (suite (15a–h) + mutation control M11: retire neutered → the dual-monitor arm completes,
  observed), and the `P1-capability` refusal now prints the failing daemon's MEASURED counts
  against the REQUIRED floors instead of static shipped-daemon figures (the old "carry 7 and
  35+" disagreed with the reviewer's count of the same daemons — illustrative numbers drift,
  measurements do not). Suite 85 → 97 checks at landing, controls M1–M11.
  **FF-B1 (false-fence blocker):** the wedged-demote paths now pet their COMPLETED timed-out
  ops — a `timeout` rc 124/137 return IS a completed bounded op (the monitor is alive and
  remediating): the primary's `switch_to_unstaked` rc-124 branches pet BEFORE entering
  `_selffence_hard_stop`, the standby's `give_back_identity` branches pet before
  `_giveback_wedged_escalate`, and the escalate's own identity re-read is petted. Panel's
  measured pet-free stacks: PRIMARY 40 s → 20 s, STANDBY 48 s → 20 s (attack_petgap2 re-run),
  both < WatchdogSec 30 with margin. The N-is-all audit over the whole class (every
  early-return/branch after a ≥ 5 s-bound op) closed 11 more sites: primary
  `tier1_check_delinquency` / `tier1_get_vote_latency` ×2 / `_check_rpc_delinquency` /
  `_check_single_rpc` ×3, standby `tier1_check_local_health` / `local_check_delinquency` /
  `tier2_check_delinquency` / `tier3_confirm_delinquency` (capture-rc-then-pet idiom), and
  converted every loop-top pet (liveness sampler, alpenglow fetch, collision/gossip/relinquish
  loops, both daemons) to post-op placement so the loops' final reads are covered on every
  exit. **FF-B2:** the tiered checks' unreachable paths pet their completed 15 s curls —
  both-externals-hanging confirm: 30 s/0 pets → max gap 15 s (re-run). **FF-B3 + HOLD-B1:**
  all 11 main-loop/HOLD `sleep` sites route through `_watchdog_sleep` (chunked ≤ 10 s + a pet
  per chunk under the armed unit; byte-identical plain sleep un-armed — asserted): ANY legal
  `CHECK_INTERVAL`/`TURBO_INTERVAL` is now armed-safe — no interval ceiling needed; the A3
  comment no longer leans on the 3–5 s defaults, and it names the primary's opt-in
  MAX_VOTE_LATENCY>0 term (2 × 10 s, per-op petted). **FF nits:** the wait loop re-sends
  EXTEND immediately BEFORE and AFTER the one-time H3 alert (the composed flap+alert 72 s
  EXTEND→EXTEND trace closes to 52/33 s < 60, re-run); armed-only throttled re-page while the
  pre-READY wait extends ("validator still in startup after Ns; protection not yet active" —
  un-armed hosts unchanged); the monitor skel's WatchdogSec comment now carries the honest
  ≈ 22 s max-gap figure (the "~10–15 s cadence, tolerates one lost datagram" claim
  contradicted the daemons' own derivation) and pins `TimeoutStartSec=90s` (= the systemd
  default) so the part-D no-EXTEND-sent bound is stated where it binds; the honest pet
  call-site count is pinned structurally in the suite: 34 per-op/end-of-cycle call sites in
  the primary, 35 in the standby at landing (`grep -cE '^[[:space:]]*_watchdog_pet\b'` minus the
  definition line — the earlier "36 per daemon" figure counted the definition + a comment); at this
  release the same count is 50 and 55 (the grep reads 51 and 56).
  **HOLD fixes:** `_consume_fence_markers` now runs ahead of EVERY fatal gate of `startup_checks`
  (binary/keypair/one-arm/numeric/vote-liveness) — second only to the single-instance lock that
  Block 7 added (B7.2) — so a fenced node parks in HOLD
  instead of looping a fatal exit-1 through OnFailure → fence-breaker → restart (suite-driven,
  both daemons; the HOLD loop sanitizes CHECK_INTERVAL locally since numeric validation now
  runs later); the fence script's HOLD comments and `systemd/README.md` now state the
  IMPLEMENTED HOLD (READY=1 + continuous pets + throttled re-page — explicitly superseding
  addendum §2.2's original "no watchdog re-arm, one CRITICAL page, quiet" wording, with both
  counterfactual directions traced in README), and the daemons' HOLD comment carries the same
  supersession line; the stale-marker branch re-checks existence before paging (a marker
  cleared mid-check → silent normal startup, no lying "stale marker present" page).
  **Comment-truth:** `systemd/README.md` transport section rewritten to the implemented truth
  (socat-CHILD datagrams + `MAINPID=$$` payload claim + `NotifyAccess=all`; the old
  "main-PID datagrams"/"NotifyAccess=main" wording would produce the functionally-dead unit
  class). **Test honesty (killing the panel's four surviving mutants):** `drive_hold` stubs
  17+ monitoring/takeover entrypoints as bait and case (7) asserts ZERO fire in HOLD (M6a/M6b
  now red); a primary drive-cycle case covers the primary's first-clean-cycle fenced-demoted
  clear (M7-primary now red); end-of-cycle pet CALL-line counts (5/4) and TOTAL pet call-site
  counts (35/36 incl. definitions at landing; 51/56 at this release) are pinned structurally — a call deleted or `:`-neutered
  under its kept comment trips the pin (the M1b class now red); a full non-delay cycle with
  the №8 lever ON asserts ZERO voter adds (M11x now red); the suite's inertness grep widened
  to socat|NOTIFY_SOCKET|WATCHDOG_USEC|READY=1|WATCHDOG=1|EXTEND_TIMEOUT_USEC in code outside
  the [watchdog] block; the red-log provenance note records that the archived red predates the
  final suite revision (identical per-case outcome set re-verified). The primary's dead-but-
  parity-kept `boolf` drift branch is annotated (twin discipline over dead-code purity).
  Suite grows 44 → 60 checks at landing; the panel's M1–M11x battery re-run post-fix: 15/15 mutants red.
- **Block 5.2 — monitor-side fence integration** (installed by nothing; structurally inert on
  every host today — every mechanism activates only under the Block-5 systemd unit, i.e. when
  PID 1 exports `NOTIFY_SOCKET`+`WATCHDOG_USEC`, or when a fence outcome marker exists; both
  asserted by the new suite incl. a zero-inertness grep-proof). **Transport (§2.6):** sd_notify
  datagrams via the research record's `socat -t0` pattern with the `MAINPID=$$` claim; the
  monitor unit skeleton moves to `NotifyAccess=all` (honesty fix: socat is a forked child — its
  credentials are not the main PID's). **Per-op pets (§5):** `WATCHDOG=1` after every bounded
  network/admin op completes plus an end-of-cycle pet; every ≥ 15 s AND every main-loop/HOLD
  inter-cycle sleep is chunked through `_watchdog_sleep` (fix round); the WatchdogSec=30
  arithmetic is derived in-code (max inter-pet gap ≈ 22 s at zero datagram loss;
  the one-lost-datagram residual across a maximal 20 s op is named, not hidden); a pet NEVER
  fires between an op's start and completion — wedge detection is the pets' absence, and a
  timeout RETURN (rc 124/137) counts as completion (fix round).
  **Startup (§2.2 B):** `READY=1` only after the first successful identity read; pre-READY the
  wait loop sends `EXTEND_TIMEOUT_USEC=60000000` (2× the iteration's worst-case bound, derived)
  each iteration WHILE the validator is positively in startup/replay — process alive AND the
  fence's own startup-evidence probe, carried into the daemons as a byte-identical twin, so
  daemon and fence share ONE evidence definition. **Markers (§2.2 C):** same-boot
  `fenced-stopped` → HOLD (CRITICAL page + re-page per `ALERT_THROTTLE`, READY+pets — the one
  documented B1 exception — zero monitoring logic; the operator's clear → exit 0 for a clean
  restart under Restart=no); stale (pre-boot) → page once + monitor normally (same-boot
  semantics at both ends); `fenced-demoted` (any age) → normal demoted monitoring, marker
  cleared on the first clean cycle; the page-only twin's marker is ignored;
  `_marker_same_boot` is a daemon↔fence byte-parity twin (suite-visible divergence).
  **Part D:** the third-branch dispatch loop analyzed at the extension site — the shared
  evidence definition closes it (stable no-evidence terminates on the SECOND dispatch, driven
  as a two-dispatch test; the flap case is rate-bounded and loud, never stops the validator,
  and deliberately gets no counter). **№8 (STANDBY only, DEFAULT-OFF, live-test-gated):**
  `PREWARM_VOTER_ADD=false` — when true, ONE bounded `authorized-voter add` per episode inside
  the takeover delay window + `remove-all` hygiene on episode reset (never while holding
  staked); off/DRY_RUN = zero admin calls (asserted); drift-announced via the new `boolf`
  direction with the live-test-gate wording. New suite
  `tests/test_monitor_fence_integration.sh` (44 checks at landing; 60 after the fix round — mutation
  controls, structural pins, twin parity); at landing too: suite
  count 46 → 47; CI wall-clock pins 19→20/20→21 (the one new site per daemon is the
  `_marker_same_boot` twin — mtime/boot-epoch comparisons are inherently wall-clock, not a
  timer); `test_demote_killafter` census 8 → 9 (the bounded startup-evidence probe).
- **Block 5.1 panel fix round** (5-lens adversarial verification panel; blockers B1/B2/B3 +
  every nit — folded into the Block 5.1 commit). **B1 (double-sign blocker):** the crash-loop
  breaker now honors a `fenced-stopped` marker only if it is from the SAME BOOT (boot epoch =
  now − uptime via `${FENCE_PROC_ROOT:-/proc}/uptime`; pre-boot mtime with a 60 s slack toward
  stale, or unreadable/garbage uptime ⇒ STALE → WARN + page + fence normally) — a stale marker
  surviving an operator's staked recovery must never leave a genuine new incident unfenced,
  unmonitored, and paged journal-only; and a FRESH refusal now also restarts the monitor (dead
  in `failed` at OnFailure dispatch — the restart is what delivers the CRITICAL page and re-arms
  monitoring). The §2.5 proc-gone demote excuse now requires an ACCEPTED (rc 0) set-identity: a
  FAILED set-identity with the process gone goes to the stop-fallback (whose `systemctl stop`
  also cancels a Restart=always resurrection), and the two `fenced-demoted` reasons are truthful
  and DISTINCT — "ladder verified by N sustained unstaked reads" vs the proc-gone outcome naming
  the ACCEPTED set-identity and the unit `--identity` invariant this script cannot verify (arm
  ceremony (5.3) obligation). **B2 (availability blocker):** every monitor restart is
  `systemctl restart --no-block` — the monitor is `Type=notify` with READY gated on its first
  identity read (minutes away mid-replay), so a job-blocking 15 s restart deterministically
  produced a false CRITICAL "UNMONITORED; intervene" on a healthy node (a killed wait is not a
  canceled job); rc now means ENQUEUE outcome only. Also: single-instance guard, `flock -w "${FENCE_LOCK_WAIT:-30}"`
  (not `-n`: a concurrent twin waits for the lock; when the wait runs out the script takes the holder to be stuck — it
  pages, restarts the monitor, fences WITHOUT the lock and exits 1 even when the fence worked; skipped where flock is
  absent — macOS harness only); marker precedence enforced in `_write_marker` (never `fenced-demoted` while a SAME-BOOT
  `fenced-stopped` exists — a stale, pre-boot one is removed and the demote written; a stopped
  write supersedes the demoted sibling); per-rung-sized watchdog pets (the repoll rung's real
  ~104 s bound, stop-path pets) made REAL by the fence unit skeleton's new `NotifyAccess=all` +
  derived `TimeoutStartSec=300` (term-by-term arithmetic in the skel; pets = belt, budget =
  suspenders, failure direction stated honestly — a cut fence is a silent half-fence, not
  "louder"); word-anchored startup token ("restarting" is NOT startup evidence); the
  third-branch fence↔monitor loop named honestly in a comment (loud, nothing stopped; breaker
  is 5.2 monitor-side); frankendancer stop-only posture documented (header +
  `systemd/README.md` — v0.7 limitation, reviewer-packet item). **B3 (test honesty):**
  `tests/test_fence_script.sh` grows 21 → 41 checks at landing — B1 stale/fresh/unreadable-uptime cases,
  B2 enqueue semantics (with a slow-READY systemctl model), and a killer for every panel
  mutation that had survived: unreadable-re-poll-with-live-process abort, stop-UNCONFIRMED
  loudest-page path, delayed re-verify vs a Restart=always resurrection (per-call `proc.seq`
  pgrep model), wedged-BARRIER remove-all not excused by proc-gone, `UNSTAKED_KEYPAIR` guard,
  shipped-default re-poll (5, no env override) + floor clamp 0→1, twin/flock lock, marker
  precedence, and truthful marker reasons. The SIGTERM/SIGKILL kill invocations remain
  structurally unobservable (bash-builtin `kill`; ESRCH pid 2147483647 is the single
  containment — named in the suite header as the recorded coverage hole). `install.sh` joined
  the CI shellcheck list and `run_all.sh`'s parse gate (pre-existing gap the panel found: it
  was checksummed but never linted/parsed).

- **Block 5.1 — the fence script PROPER** (`systemd/failover-fence.sh` promoted from the
  skeleton; every `# BLOCK5-PROPER:` seam filled, structure and failure directions kept). The
  §2.2 identity verdict grows its three real branches: (a) staked/unknown → the §2.5 ladder —
  `authorized-voter remove-all` → `set-identity <unstaked>` → `remove-all` AGAIN (the
  late-voter-add barrier) → SUSTAINED identity re-poll (`FENCE_REPOLL_SECS`, provisional 5 —
  an EMPIRICAL floor Block 10 sets by measurement, [rev3/№5]) → `fenced-demoted`;
  (b) already unstaked → marker + INFO page, zero admin mutations; (c) unreadable + unit
  active + startup-phase evidence → restart monitor, NO stop (the reboot-brick fix);
  unreadable without evidence → stop. Every admin call bounded (`timeout -k 5`, the daemons'
  H4/B1 idiom; wedge rc 124/137 → stop-fallback). Stop-fallback ports the H2
  stop → mask --runtime → SIGTERM/SIGKILL → verify + delayed re-verify discipline; an
  unverifiable stop still writes `fenced-stopped` and exits 1 — **claim MORE fencing than
  proven, never less** (the monitor's HOLD path treats the marker as authoritative).
  `VALIDATOR_UNIT` comes from the validator's cgroup (v2 `0::` line, v1 `systemd:` fallback;
  configured env wins; no unit determinable → no guessed stop, marker + exit 1) — kills the
  hard-coded `solana.service`. Crash-loop breaker: a pre-existing `fenced-stopped` marker →
  page + exit 0, zero actuator calls (`fenced-demoted` allows the idempotent re-run). Markers
  live as files in `FENCE_MARKER_DIR` (default `/var/lib/solana-failover`), ISO timestamp +
  reason, atomic tmp+mv; the monitor consumes them in slice 5.2. NO network anywhere in the
  fence (pages are journal lines — a fence that waits on Telegram can hang mid-demote). Plus
  the §2.3 twin `systemd/failover-fence-page-only.sh` (structural DRY_RUN: marker + CRITICAL
  journal line, zero mutation tokens outside comments — grep-assertable). **Ship-surface
  promotion, deliberate:** both scripts enter `SHA256SUMS`, the CI shellcheck list, and
  `run_all.sh`'s parse gate; the `.service.skel` units stay skeletons — **still nothing
  installs anything anywhere**; execution begins only at the v0.7 rollout (`failover arm`,
  upgrade-then-arm). New suite `tests/test_fence_script.sh` (46 suites at landing): drives the real
  script as a subprocess behind a fully mocked PATH (scriptable `agave-validator`/`systemctl`/
  `pgrep`/`timeout` stubs, ordered event log; no real systemctl can run), covering the exact
  ladder order (with a swap-mutation control), the stale-write re-poll abort, all three
  verdict branches, both breaker sides, unit detection (env/v2/v1/neither), and the page-only
  twin's inertness.

- **Block 5 skeleton — systemd unit skeletons + the ONE-arm-state refusal (№1)**. `systemd/` now
  carries the v0.7 fence topology as repo-only `.skel` files: the monitor under the native
  watchdog (`Type=notify`, `WatchdogSec=30`, `NotifyAccess=main` with socat main-PID pets as the
  sole armed transport §2.6, and the load-bearing R8 pair `Restart=no` +
  `StartLimitIntervalSec=0` so the FIRST missed pet reaches terminal `failed` and dispatches
  `OnFailure=`), the REAL fence unit (§2.5 stale-write barrier ladder mapped verbatim; §2.2
  third identity branch; the two outcome markers `fenced-stopped`/`fenced-demoted`), the
  PAGE-ONLY fence unit (§2.3 structural DRY_RUN — arm-state IS which of the two fence units is
  installed), and the fence script skeleton (ladder structure + failure directions real now,
  every branch labeled toward stop/page; mechanism behind `# BLOCK5-PROPER:` seams that page +
  fail — executing it can never stop, mask, kill, or demote anything). **NOTHING INSTALLS
  THESE**: no code path writes `/etc/systemd/system` or runs `systemctl` for them; they are
  outside `SHA256SUMS` and every CI ship glob (the `.sh.skel` is shellcheck-LINTED only).
  Installation is the future `failover arm` ceremony, gated on the Block-5 entry blocker (all
  four nodes confirmed on v0.6.10+). Both daemons gain the §2.3 [rev3/№1] startup check
  (byte-identical `_fence_unit_state` + `_enforce_one_arm_state`): `DRY_RUN=true` + REAL fence
  unit installed → **refuse to start** + CRITICAL page naming both alignment paths (re-run
  `failover arm` to install the page-only fence, or set `DRY_RUN=false` if arming was intended);
  `DRY_RUN=false` + page-only → WARN (v0.6.x behavior, the §2.3 third row — acceptable);
  classification is pure `test -e` on the two canonical unit paths (BOTH present = `real`, fail
  toward the refusal; no systemctl on the startup path), and `none` — no fence unit exists,
  every host today — keeps the check **structurally inert**. No new env knobs. New suite
  `tests/test_one_arm_state.sh` (45 suites at landing).

- **Alpenglow feature-gate tripwire, as first built** (both daemons, pre-Block-4 №9; AG-1, above, changed what it reads and what it says, and `docs/NOTIFICATIONS.md` lists the pages of this release): agave 4.2.1 ships the entire
  votor/BLS machinery dormant, runtime-gated on the on-chain `alpenglow` feature — on activation
  `set-identity` demands a vote-history file by default (a direct hit on the deliberate
  no-tower-transfer design) and the whole lastVote observation model needs re-derivation. The
  daemons now probe the feature-gate account (`getAccountInfo` on the agave v4.2.1 feature id,
  TIER2→TIER3, read-only) every `ALPENGLOW_GATE_CHECK_HOURS` (default 6, 0 = off,
  drift-announced; first check immediate) and **page the moment the gate shows pending/active** —
  `pending` at WARN (epoch-boundary slack), `active` on the CRITICAL channel (set-identity then
  fails by default without a vote-history file: the promote path may be inert — the
  UNKNOWN-IDENTITY class and channel). The last known state persists in the state file; "unknown"
  (both externals unusable) never overwrites it, logs at WARN, retries on a **900 s floor**
  instead of waiting out the full cadence, and **pages after 4 consecutive failures** (repeating
  per `ALERT_THROTTLE`) — a tripwire whose failure mode is silence would be a dead gate that
  looks alive. The companion gate `alpenglow_fast_leader_handover` is deliberately NOT watched —
  source-verified (one usage, `replay_stage.rs:1611`, subordinate to the main migration status;
  gates neither set-identity nor observation). Page-only — the probe sits at the top of the main
  loop, never inside a takeover/recovery/verdict path.

- **Unstaked-key uniqueness enforced** (STANDBY, pre-Block-4 №3): the relinquish-proof fence (G2)
  and the Option-A fast path both read "a live publisher holds this unstaked key on box X" as
  "box X cannot sign staked votes" — sound only while each unstaked key belongs to ONE host.
  README always required a unique unstaked keypair per node; startup now refuses (same fatal class
  as the staked==unstaked refusal) when the node's own `UNSTAKED_PUBKEY` appears in
  `PRIMARY_UNSTAKED_PUBKEY` (membership over the space-separated list).

- **CI drift-counter pins** (pre-Block-4 №10): the `facts` job now pins the per-daemon counts of
  `date +%s` (wall-clock) and `${var//…}` (patsub) sites the same way it pins the suite count —
  growth = a new wall-clock/patsub site = review-stop (addendum §3b.4); a legitimate change
  updates the pin in the same diff.

- **Act-then-alert (A8) + fresh-proof re-check** (both daemons): the pre-take 🔍 alert is deleted —
  a network call between the verdict and the mutation (the tier summary is not lost: it travels
  verbatim inside the reason of the TOOK STAKED ✅ / WOULD TAKE / TAKEOVER FAILED alert) — and the
  alert now strictly follows the action. Accepted tradeoff, not a free win: the first page about a
  take now follows the mutation, so a process death in the fraction of a second between them leaves
  the take only in the local log (unsent); accepted because the alternative held ~10 s of blocking
  network before a safety-critical mutation on a ~20 s-stale proof, and a dead monitor is covered
  by the dead-man's switch. Immediately before `set-identity`, a **fresh-proof
  re-check** (one fresh sample compared against the episode's pinned baseline — sound because the
  frozen path never re-bases the pin, so the pair interval is pin→now) must re-confirm FROZEN:
  VOTING or cannot-determine **aborts** the take, and **zero network calls** sat between the
  re-check and `set-identity` (amended by Block 6.3.1 — the rule now reads: no network, no alerts;
  one bounded local veto read allowed — the own-view veto). An abort is a withdrawn verdict, not a failed take: **no cooldown is
  set**, no episode state is dropped — the re-check leaves exactly the state the normal fence paths
  would, and pacing comes from the normal re-anchor/re-pin (on the PRIMARY a VOTING abort is paced
  by the observed-span floor + recovery ladder — its recovery anchor never read the liveness
  re-anchor, same as the in-gate design). Abort pages throttle per `ALERT_THROTTLE` (first page
  immediate — a flipping vantage would otherwise page every ~20 s indefinitely); the per-event log
  lines are never throttled. DRY_RUN mirrors the live decision (an aborted take reports the abort,
  never "WOULD TAKE"). Extends the demote path's "safety action FIRST" rule (N2) to the take path.

- **Observed life restarts the observed span**: `_liveness_obs_since` now re-pins at every VOTING
  verdict, so the observation-span floor's claim is self-contained at any config (measured:
  `VOTE_LIVENESS_MIN_SPAN=100` with one observed vote, take moved t0+120 → t0+160; inert at the
  shipped defaults — the N3 re-anchor's 60s exceeds the 40s floor).

- **Docs honesty**: README / SAFETY / SPLIT-BRAIN-RESIDUAL now name the availability-side outcome
  explicitly — with blind or flapping externals the takeover holds **indefinitely** (a measured
  outcome, not a theoretical one) and the operator is paged (`TAKEOVER_STARVATION_ALERT_SECS`);
  "fails safe" there means "does not act, loudly".

- **Blindness counts as life**: any interval in which no external provider yields an observation
  restarts the takeover countdown in full — the 60 s window can no longer collapse to ~15 s across
  an external-RPC outage. A new `VOTE_LIVENESS_MIN_SPAN` floor (default 40 s, 0 = off) additionally
  requires the frozen verdict to rest on the **episode's** actually-observed span (since the
  episode's first successful observation, or the end of the last blind cycle) — a measure that
  converges under provider-flip storms; no-op on the normal path and after any blindness. (The
  first cut measured the span from the re-basable pair pin and was measured non-convergent for
  flip periods strictly between `VOTE_LIVENESS_MIN_INTERVAL` and the floor (10–40 s exclusive;
  flip 20 s / 35 s: no take in 3600 s, while 10 s and 60 s converged) — it never shipped.)

- **Takeover starvation page** (STANDBY): a delinquency episode held
  `TAKEOVER_STARVATION_ALERT_SECS` (default 300, 0 = off) with no takeover now pages, repeating per
  `ALERT_THROTTLE`, with per-episode hold diagnostics (blind cycles / provider flips / span-floor
  holds) and a resolution notice when the episode closes. Page-only — changes no verdict, triggers
  no action — and anchored to `FIRST_DELINQUENT_TIME` by design (the takeover anchor is exactly
  what starvation moves; an alarm anchored to it would starve with the takeover).

- **Upgrade note (PRIMARY only):** envs generated by installers ≤ v0.6.10 carry
  `VOTE_LIVENESS_EPSILON=2`, which overrides the new default of 0 on the primary's rpc-recovery
  fence until the wizard is re-run (in-place daemon upgrades don't touch the env). The STANDBY —
  the double-sign-critical side — never had the knob written and inherits 0 automatically.

- **Safety timers are monotonic** (`/proc/uptime`); the state file gains a `BOOT_ID` line and
  `*_MONO` twins for every persisted safety stamp. **Rollback is safe by construction:** the legacy
  keys keep wall-clock values (derived at each save), so a daemon ≤ v0.6.10 reading a v0.7-format
  file computes correct elapsed times — including the post-self-fence re-take lockout — with no
  operator steps. Upgrading forward needs nothing either: on an old-format file, lockouts and
  cooldowns re-hold in full (fail toward held).

## v0.6.10 — hotfix: alert delivery broken on bash 5.2 hosts (Ubuntu 24.04 / Debian 12)

**One-line fix per script, zero logic changes.** bash 5.2 enables `patsub_replacement` by default,
which makes `&` (and `\`) special in the replacement side of `${var//pat/repl}`. On bash 5.2 hosts
two alert surfaces were affected:

- **Telegram — broken.** `_html_escape` emitted `<lt;`/`>gt;` instead of `&lt;`/`&gt;`; Telegram
  rejects the malformed HTML, so CRITICAL pages (demote/takeover/self-fence/hard-stop) silently
  failed to send and the pending-alert retry could never succeed.
- **Custom `WEBHOOK_BODY` templates — mangled.** A `&` in a substituted value became the literal
  placeholder text and `\\` collapsed to `\`, corrupting the payload (possibly into invalid JSON).

**Not affected:** ntfy.sh push (HTTP headers + raw body via `_header_sanitize`) and the default
JSON webhook (built with `jq -nc --arg`). Failover logic, timers, fences, and the installers'
generated config (`printf '%q'`) are entirely untouched.

The fix — `shopt -u patsub_replacement` at the top of all four scripts — restores the bash-3.2
substitution semantics this codebase is written against, and is a no-op on bash ≤ 5.1 (which is why
the bug never surfaced on the live-test stack). Found by running the full suite under both
interpreters (macOS bash 3.2 **and** Ubuntu 24.04 bash 5.2); both now pass 36/36.

## v0.6.9 — first public release

Automatic staked-identity failover for Solana validators — the holder steps down before a spare
steps up, and ambiguity resolves toward nobody voting. Hardened across multiple internal audit
rounds and validated with live failover tests on a testnet stack (isolation, egress-only partition,
promoted-standby self-fence, holder restart).

**Safety**
- Cross-node timing invariant: holder self-fences (~30s) before the spare takes (60s), with an
  authoritative vote-liveness fence. Unsafe hand-edited timing refuses to start.
- Role-aware timing floors for STANDBY vs BACKUP (a BACKUP must also outwait the STANDBY's takeover
  becoming externally visible).
- Promoted-STANDBY self-fence with a re-take lockout; wedged-`set-identity` escalation to a verified
  hard stop; persisted self-fence baseline with evidence-gated restore across monitor restarts.
- Egress-only ("votes not landing") self-fence; frozen-slot and dead-RPC self-fence; sliding-window
  delinquency detection; identity-collision detector (page-only).

**Installer & UX**
- Interactive `deploy-failover.sh` / `deploy-failover-standby.sh` with Simple / Advanced modes,
  safe-by-default presets, and a DRY_RUN-first flow.

**Notifications**
- Telegram + ntfy.sh push + external dead-man's-switch watchdog.

**Testing**
- 36 test suites (parse-clean on bash 3.2+); each safety fix ships with a non-vacuous control.
