# FD holder fence (`solana-fd-holder.sh`)

For a validator that runs full Firedancer and holds the staked identity, with FO's standby armed on a second node as the
spare. Tested on one testnet pair.

## What it is for

The spare judges the holder by the chain alone. If the holder is alive but cut off, the spare takes the staked identity, so
the holder has to let go of it first. This fence runs on the Firedancer node and does that: when the node can no longer be
trusted to be voting where the cluster sees it, it switches Firedancer to its unstaked key within a known time. It never
takes an identity and never needs the staked key.

## What it does

While the node is staked it reads this node only (local RPC and metrics), every 2 s:

| Rule | It acts when | Default |
|---|---|---|
| G, gap | the node was frozen or suspended: this long passed between two checks | 30 s |
| H, unreadable | the vote metric or the root metric cannot be read for this long | 30 s |
| V, votes | no vote of ours has appeared in a reward certificate for this long (while the vote account is inadmissible or the node is not in the epoch's stake set, it only pages) | 30 s |
| F, root | the root has not advanced for this long | 30 s |
| R, restart | the validator's unit has a new main process. The one that held the key is gone, so nothing is demoted or killed: a page only | |

G, H, V and F demote: `firedancer set-identity <unstaked key>`, then the identity is read back. A failed demote pages and is
retried. With `ON_DEMOTE_FAIL=kill` the fence then kills the validator's unit, and its `Restart=` brings it back unstaked.

It also pages while a `firedancer watch`, or another command of the same binary, is open on a staked node: after a crash
Firedancer cannot restart until that is closed.

## Requirements

- Full Firedancer (FireBAM 26.11), run by a systemd unit with `Restart=`.
- The unstaked key is `[paths] identity_key` in Firedancer's config, so the validator always boots unstaked.
- Python 3.11 or newer, `bash`, `curl`, `jq`, `flock`.

## Install

On the Firedancer node, from a checkout of this repository:

```bash
sudo mkdir -p /opt/solana-failover
sudo install -m 755 solana-fd-holder.sh /opt/solana-failover/
sudo install -m 600 fd-holder.env.example /opt/solana-failover/fd-holder.env
sudo nano /opt/solana-failover/fd-holder.env
```

Fill in `FD_BIN`, `FD_CONFIG`, `FD_UNIT`, `UNSTAKED_KEYPAIR`, `STAKED_PUBKEY` (the public key only), `VOTE_PUBKEY` and, for
pages, the Telegram settings. Then check that the fence can read everything it needs. It changes nothing and ends in
`CHECK OK` or `CHECK NOT OK: <why>`. Run it again after every Firedancer upgrade.

```bash
sudo /opt/solana-failover/solana-fd-holder.sh --check
```

With Telegram set, send one test page and see it on your phone: `sudo /opt/solana-failover/solana-fd-holder.sh --test-page`.

A fence that has died sends nothing: set `HEARTBEAT_URL` to its own URL on an alert-on-absence service (healthchecks.io,
Uptime Kuma), which pages when the fence stops fetching it.

Start it. `DRY_RUN=true` is the default: it pages what it would do and does nothing.

```bash
sudo install -m 644 systemd/solana-fd-holder.service.skel /etc/systemd/system/solana-fd-holder.service
sudo systemctl daemon-reload
sudo systemctl enable --now solana-fd-holder
sudo tail -f /var/log/solana-fd-holder.log
```

Once you have watched it long enough without a `[DRY RUN] WOULD DEMOTE` page, go live:

```bash
sudo sed -i 's/^DRY_RUN=true/DRY_RUN=false/' /opt/solana-failover/fd-holder.env
sudo systemctl restart solana-fd-holder
```

### Two optional helpers

Both run before every start of the validator's unit, which they expect to be called `firebam.service`, and keep its
automatic restart working.

- `fd-holder-viewers-off` closes any `firedancer watch` still open from the previous run.
- `fd-holder-vh-boot` gives the boot identity its vote-history file back: it renames `vote_history-<key>.bin.bak`, or
  `.bin.swp` when Firedancer died in the middle of a switch, to `.bin`. Without it Firedancer does not start after a
  crash under the staked key. It acts only if the key file's name starts with `unstaked` and the vote-history folder in
  Firedancer's config (`[paths] vote_history`, else `[paths] base`) is a plain absolute path: folder names of letters,
  digits, `.`, `_` and `-` that do not start with a dot, no `//` and no trailing `/`. Otherwise it writes one line to the
  journal and does nothing. If the vote-history folder is on a filesystem mounted late at boot, name it in the unit's
  `RequiresMountsFor=` line.

```bash
sudo install -m 755 systemd/fd-holder-viewers-off systemd/fd-holder-vh-boot /usr/local/sbin/
sudo install -m 644 systemd/fd-holder-viewers-off.service.skel /etc/systemd/system/fd-holder-viewers-off.service
sudo install -m 644 systemd/fd-holder-vh-boot.service.skel /etc/systemd/system/fd-holder-vh-boot.service
sudo systemctl daemon-reload
sudo systemctl enable fd-holder-viewers-off fd-holder-vh-boot
```

## Arming the spare

The fence's start banner and `--check` print B, the longest the fence takes to let go of the identity, and the margin the
spare needs:

```
B = 42 s: the spare needs AG_TAKE_MARGIN_SLOTS >= 218
```

That is with the defaults and `ON_DEMOTE_FAIL=page`. With `kill` B is 4 s longer: 46 s and 238. Those 4 s were measured,
they are not a limit: give the spare more margin than the number printed.

On the spare, in the standby's env file:

- `AG_ARMED_TAKE=true`
- `AG_TAKE_MARGIN_SLOTS`: at least that number, and not below its default of 200
- `TAKEOVER_DELAY`: at least the fence's `GAP_SECS` + 30 (60 with the defaults)

Run the spare with `DRY_RUN=true` first, and read [Armed cold take](SAFETY.md#armed-cold-take-opt-in-rc1) before you arm
it. Arm one spare only.

## Limits

- The spare cannot see the fence. If the fence is not running, or its demote keeps failing with `ON_DEMOTE_FAIL=page`, a
  holder that is alive but cut off still holds the staked key when the spare takes it.
- A node frozen for longer than the spare waits can vote from the moment it thaws until the fence demotes it.
- With `ON_DEMOTE_FAIL=page`, B holds only while Firedancer answers the demote in time. A frozen Firedancer cannot be
  demoted until it wakes; it cannot vote while frozen either. `kill` does not need it to answer.
- A network cut longer than the thresholds demotes a healthy holder. Moving the stake back is manual.
- While the node is staked, leave the boot identity's `vote_history-<key>.bin.bak` where Firedancer put it: the demote
  needs it.
- The validator must be started as `firedancer run ...`: with an option before `run` the fence would report it as a viewer.
- `fd-holder-viewers-off` expects Firedancer's default memory mount, `/mnt/.fd`.
- After you change Firedancer's network provider (XDP or sockets), remove the old run's files from `/mnt/.fd/.huge` while Firedancer is stopped. They
  hold memory the new layout needs, and Firedancer then fails to start with ENOMEM.
- When the whole cluster stops, the fence demotes too: from inside the node it looks the same as a cut.
- If the disk with Firedancer's log and vote history hangs, the demote fails until the disk answers. Firedancer cannot
  vote meanwhile: it writes its vote history before it sends a vote.
- The fence's own log, `/var/log/solana-fd-holder.log`, has no size limit. At one heartbeat a minute it grows by about
  0.25 MB a day.

## Test results

One testnet pair, 10-14 December 2026: 101 runs and a 26-hour soak. The holder ran FireBAM 26.11.3; the spare ran
Jito-Solana 4.5.0-rc.1 with FO's standby, armed, `TAKEOVER_DELAY=60`. Times are seconds after the fault.

| What failed | The Firedancer node | The spare took the key at |
|---|---|---|
| The validator was killed or stopped | came back on its unstaked key | 68-71 s |
| Its network was cut for 32 s or longer | let go of the key at 31-34 s | 68-71 s |
| It hung or froze | could not vote; came back on its unstaked key | 68-73 s |
| Its host was rebooted, or reset without a shutdown | came back on its unstaked key | 70 s |
| Its network was cut for up to 30 s, flapped, or lost 90 % of what it sent | kept the key | not at all |
| All CPUs of its host were busy; its RPC was dead | kept the key | not at all |
| The validator was killed while the spare's first RPC provider was down | | 101 s |

A failover cost about 70 s of votes. With the fence on, no run had two working nodes on the staked key. With the fence off, a
network cut did, for 81 s, until the network came back and Firedancer's own duplicate check stopped it.

In the soak, which crossed an epoch boundary with the fence live and the spare armed, neither of them acted, and the
holder's votes never stopped for more than 6 s.

Not covered: mainnet, and a machine that freezes as a whole (only its processes were frozen).
