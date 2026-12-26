# Upgrading running Cloud machines

> **CLI note (2026-09-30):** the Mac-side `cmux vm push`, `vm pull` and exec verbs named
> below were removed in the Rust CLI cutover.

A machine from an image with the store (`/opt/cmux/current`, `cmux host run`)
updates its cmux-tui and cmux-tui-hook by itself: the session host, acpmux, the
Cloud receiver and `cmux host` itself (see "Self-update" below). Everything
else a machine keeps from its image for its whole life, and so does a machine
from an older image (the devbox supervisor), so every other change to guest
software, the daemon's command line, or the attach contract reaches only
machines created after the next bake unless it is shipped to running machines
on purpose. This doc is the contract that makes that shipping possible, the
runbook for doing it, and the plan for machines it cannot reach.

## Self-update

The first status report also carries `updater.first_ready`, the image's
pre-ready update observation saved across the exec into the channel build.
It records `image_behind`, content-addressed binary versions (`from_version`
and `to_version`, SHA256), the full `channel_commit`, Unix-ms `started_at`
and `finished_at`, monotonic `check_ms`, and `update_ms`. Durations round up
to milliseconds. An already-current image has `image_behind=false` and
`update_ms=0`; a channel that could not be read has null comparison and
update duration. `outcome` is `updated`, `current`, or `on_image`, so a failed
attempt is never presented as a successful update. Later updater checks and
the post-update process retain this first observation. Older machines have
no observation; consumers must report unavailable, never infer zero.

The `first_ready` and `a_machine_made_on_an_old_image` tests in
`cmux-host/src/updater/tests.rs` exercise the report from fake behind/current
images, persistence across exec, and an unreadable channel. The existing
Cloud status sender carries this updater block without a second route.

`cmux host run`'s `updater` role (`cmux-tui/crates/cmux-host/src/updater`)
reads the signed channel `https://files.cmux.com/cmux-tui/channels/cloud-machine.json`
30 s after it starts, on every resume, about every 20 s while a turn runs and
every 30 minutes while none does. CI moves the
channel to every feat-cmux-next push whose cmux-tui build is published
(`point-machine-channel` in `cmux-tui-artifacts.yml`; signed with the web update
key, which never leaves CI). When the channel names another build, the machine
waits until no acpmux session runs a turn or waits on a permission, downloads
both binaries into `/opt/cmux/store` (sha256 and size from the signed file),
builds the next profile, flips `/opt/cmux/current` and restarts the work user's
`acpmux.service`, other services running the old binary and last
`cmux-host.service`. The new build must report the channel's commit from the
session host and acpmux within ten minutes, or it flips back; a guard timer
running the previous build rolls back one that never starts. A rolled-back
build is not tried again, and a machine never goes back to a build older than
one it applied. So the rules below for cmux-tui apply to every merge, not just
to a fleet upgrade: a merge reaches running machines within minutes of its
build.

- Read it on a machine: `sudo cmux host update status`; run one check now:
  `sudo cmux host update check`.
- A bad build: [take it back](#runbook-stop-or-take-back-a-build).
- Off on one machine: `sudo touch /etc/cmux/no-self-update` (the bake writes it
  while it runs and removes it at park; the image smoke writes it on its clones).
  A machine whose `~/.cmux/bin/cmux-tui` the Mac app replaced in place
  (`cmux link machine update`) also leaves itself alone.
- The image is a cache: a machine from an older image boots its image's build
  and updates 30 s later. Rebaking is a periodic refresh, not the path for fixes.

Read it before changing any of: `cmux-tui` (daemon, terminal host, remote
protocol, journal), `web/services/vms/images/devbox/` (the boot supervisor and
baked files), `web/scripts/build-devbox-freestyle.ts`, or any attach, open or
route code in `web/services/vms/` that reads `providerMetadata`.

## Why this exists

On 2026-09-24, [#14125](https://github.com/manaflow-ai/cmux/pull/14125) made attach refuse any machine whose row lacked
`cmuxTuiContract: "snapshot-v2"`, on the premise that no older machine
existed. 16 running machines of 10 users did. Their terminals stopped
connecting, and every team Mac retried each refused machine every 45 s: about
26,000 `502`s a day, each tagged `operator_fault`. Most of those machines
already ran a compatible daemon. Only a create-time database marker was
missing, and an in-place upgrade plus a one-row backfill restored them
(2026-09-28).

## What can reach a running machine

| Change | Reaches running machines? | How |
| --- | --- | --- |
| `cmux-tui` binary and `cmux-tui-hook` on a store image (`cmux host run`) | Yes, by itself | The `updater` role (Self-update, above) |
| `cmux-tui` binary, `cmux-tui-hook`, and the state-mount helper on a devbox image | Yes | `web/scripts/upgrade-fleet-cmux-tui.ts` (below) |
| Coding-agent hook entries | Yes | Same run: the pinned install command re-runs `cmux-tui agent hook install` |
| Guest `cmux` adapter, browser opener and Cloud CLI (`/usr/local/libexec/cmux-cloud-*`) | Yes | Same run: the install script puts this web build's guest integration in with the binary, so the adapter always reads the binary's exits (a timed-out `process wait` exits 124). An update that replaces only the binary (the app's machine update) leaves the old adapter, and a shell running the old adapter keeps its code after the file is replaced, so on a Cloud machine the binary exits 124 for that wait only to a caller that sets `CMUX_CALLER_READS_WAIT_124=1`, as the current adapter does on each call; a machine whose binary is already current still gets the integration |
| `cmux-devbox-boot`, systemd units, the daemon's argv and environment | No | Bake only. The supervisor that is running keeps its own copy |
| Baked packages, agent pins, desktop, `/etc/cmux/*` | No (agent pins: only on machines opted into `agentUpdates: "latest"`) | Bake only; opted-in machines update their coding agents on attach (`web/services/vms/guestAgentUpdates.ts`) |
| Create-time provider config: inline TLS rules (coderouter), VPC, firewall | No | Fixed at `vms.create`; the platform ignores later rules |
| `cloud_vms.provider_metadata` written at create | Only by a backfill | A reviewed SQL update, per machine, after verifying the guest |

So a change is updatable when it lives in the cmux-tui binary and stays
compatible with every supervisor, host and client still running. Anything
else is image-only: design it so old machines keep working without it.

## Rules for changes

### cmux-tui

- **The daemon's command line is owned by old supervisors.** Existing machines
  start `cmux-tui server start --session cloud --remote-ws <bind>
  --remote-ws-insecure-bind --remote-ws-trusted-carrier` from their baked
  `cmux-devbox-boot`, with the environment it exports. A new daemon must run
  correctly with exactly that argv and environment. Add flags only as optional
  with defaults that preserve today's behavior; never make a new flag or
  environment variable required, and never remove or rename one.
- **A new daemon adopts every live terminal host.** Each terminal runs in its
  own `__terminal-host` process (`cmux-tui-core/src/terminal_host_runtime.rs`),
  and a replacement daemon adopts them. The hosts keep running the build that
  spawned them, possibly for weeks, so the daemon must speak the terminal-host
  protocol (`spec/terminal-host.md`, `PROTOCOL_VERSION` 4) to every host
  build still in the fleet. Extend it only through negotiated flags; a version
  bump that refuses older hosts ends every running terminal on upgrade.
- **SIGTERM hands off.** The supervisor and the upgrade both stop the daemon
  with SIGTERM and start the new binary. SIGTERM must leave hosts alive and
  adoptable. Never kill hosts on shutdown, and never move them into a path
  where `systemctl restart cmux-tui-daemon` is the only restart (the unit's
  `KillMode=control-group` kills every host).
  Each terminal host runs in its own transient scope
  (`cmux-terminal-host-<pid>.scope` in `cmuxhosts.slice`) when the
  unit sets `CMUX_TUI_HOST_SCOPES=systemd` (baked units do; the daemon moves
  each host it starts with `StartTransientUnit`, through `sudo -n busctl`
  with a fixed argv when it runs as the Cloud user). A `systemctl stop` or
  `restart` of the daemon unit then keeps every terminal, and the next daemon
  adopts them. The move fails open: hosts on a machine whose unit predates
  the variable, or whose `StartTransientUnit` call failed (logged once),
  keep running unscoped in the unit's cgroup, and a unit stop ends them. A
  scope is a lifetime boundary, not an isolation guarantee. A host ignores a stray SIGTERM, SIGHUP, SIGINT or SIGQUIT (it is the
  only holder of its PTY) but honors a SIGTERM from PID 1, so a machine
  shutdown ends each terminal promptly through the host's normal exit path
  (exit record written), never after the stop timeout.
- **Journal and registry migrations are forward-only and one-way.** The new
  daemon must open every older on-disk schema. After it migrates, the old
  binary may not start, so a rollback is only safe before the new daemon runs.
  State this in the PR when a change migrates on-disk state.
- **The stored-output cleanup is one-way.** A daemon that finds terminal
  output in its registry (older builds journaled every output chunk) builds a
  new registry without it in the background and swaps it in at its next
  start. The removed records leave runs of missing journal sequences, listed
  in `journal_pruned_ranges`. An older build still opens the swapped registry
  and serves its workspaces, but it is degraded: it does not know
  `journal_pruned_ranges`, so its journal reads, journal subscriptions and
  restore previews that cross a removed run end with a gap error, and its
  agent roster restore skips those runs. It is not refused, because a refused
  daemon would not start at all. The replaced file stays as
  `workspace-registry.sqlite3.pre-output-cleanup` until a start after a full
  start on the new registry. To roll back in that window, stop the daemon and
  rename the `.pre-output-cleanup` file over the registry (remove its `-wal`
  and `-shm` files first).
- **Startup time is data-dependent.** A daemon replays its journal and adopts
  hosts before it listens; a 12 GB journal took about 3 minutes (2026-09-28).
  Nothing that waits for a daemon may assume seconds.
- **The remote protocol (`CMXR`, protocol 5) stays compatible** with released
  Mac clients, which the version gate already enforces.

### web (attach, open, create)

- **Never gate a running machine on a create-time marker alone.** A new marker
  or contract needs, in the same PR, either a backfill that sets it on every
  running machine that already qualifies, or a check against what the running
  daemon reports. Query the running fleet first:
  `select provider_metadata->>'cmuxTuiContract', count(*) from cloud_vms where destroyed_at is null and status = 'running' group by 1`.
- **A permanent refusal is not a `502`.** When a machine cannot be served and
  retrying cannot help, return a non-retryable status with a stable code and
  a user action (recreate), so clients stop polling and the UI can say what
  to do. `vm_cloud_service_unavailable` with `retryable: true` is for
  transient provider failures only.

### image (bake)

- Anything the daemon needs at start must work when absent: an old machine
  upgraded to the new binary will not have the new file, package or setting.

## Runbook: stop or take back a build

**Step.** A person takes each step to a wider share. Name the build, as a full
commit, and the share:

```sh
gh workflow run cloud-machine-rollout-step.yml -R manaflow-ai/cmux \
  --ref feat-cmux-next -f commit=COMMIT -f to=internal-100    # then customer-50, customer-100
```

It is refused when the channel names another build, when an update of this
build failed or cut a turn, for customers before our own machines are at 100%,
and for customers with fewer than 20 updated machines. The workflow's schedule
does nothing unless repository variable `CLOUD_MACHINE_ROLLOUT_STEP_BY_ITSELF`
is `true`; then it takes the next step by itself every 30 minutes, customers
included.

**Stop.** Freezes every share where it is:

```sh
gh workflow disable cloud-machine-rollout-step.yml -R manaflow-ai/cmux
```

Machines already let in by the current share still update, and a new build
still replaces the channel's, with customers' share at its first step. Go on
with `gh workflow enable`. A take-back below works either way.

Two things that look like a stop and are not:

- Never clear `CLOUD_MACHINE_FIRST_PCT`. It turns the shares off, so the next
  build goes to every machine at once.
- `CLOUD_MACHINE_ROLLOUT_STEP_GHA_OFF` does nothing: the schedule runs the
  default branch's copy of the workflow, which does not read it.

**Finish first.** A new build waits until the one before it is at every
customer, or its share has stood still for 12 hours. Every step to a wider
share starts those 12 hours again. The waiting run says so in
its summary. Nothing comes back for that build: the next merge's build is
offered in its place. A take-back, a lift and a rollback never wait. To put an
urgent build ahead (it still starts with our own machines):

```sh
gh workflow run cloud-machine-take-back.yml -R manaflow-ai/cmux \
  --ref feat-cmux-next -f ahead=COMMIT -f reason="WHY"
```

**Take back.** One command. Name the bad build and the one its machines go to,
both as full commits:

```sh
gh workflow run cloud-machine-take-back.yml -R manaflow-ai/cmux \
  --ref feat-cmux-next -f revoke=BAD -f to=GOOD    # -f dry_run=true prints the file only
```

- Name every build with the fault, not only the channel's:
  `-f revoke="BAD1 BAD2"`. Machine images roll on by themselves, so new
  machines may already run a newer build with the same fault, and a build that
  is not listed stays. The run's last step names the newer images' builds the
  list leaves out.
- A machine on BAD goes to GOOD at its next check, whatever the shares and
  even when GOOD is older. If it still holds GOOD, it downloads nothing.
- Allow 30 minutes and more. While a turn runs a machine looks about every
  20 s and moves when the turn ends. Awake with no turn, it looks every 30
  minutes. After a resume it takes no update for 30 minutes. Nothing tells a
  machine that the channel changed.
- No other machine moves: both shares are 0.
- The channel is held at that file. A new build or the next share would drop
  the list within minutes, so neither is taken until the hold is lifted.
- GOOD is any earlier commit with a published build. The proven build
  (`cloud-machine-proven.json`) is not always one: a build is recorded there
  minutes after its release, so it can be the bad one.
- A machine paused through the whole hold stays on BAD until a later build's
  share reaches it. New machines start on their image's build, which this
  does not change.

**Lift** it once the fix is merged and built:

```sh
gh workflow run cloud-machine-take-back.yml -R manaflow-ai/cmux --ref feat-cmux-next -f lift=true
```

The next build then moves the channel, from the first share.

## Runbook: upgrade cmux-tui on running machines

The target is the cmux-tui build the default image bakes (the manifest's
`cmuxTuiCommit`), so an upgraded machine runs what a new machine runs.
Machines created by fork, restore or a template boot the source's snapshot,
not the default image, so they keep its older cmux-tui and belong in the
inventory like any other running machine.

1. **Inventory.** List running machines and their owners (read-only):
   `select provider_vm_id, provider_metadata->>'cmuxTuiContract', provider_metadata->>'cmuxRemoteAuth', image_version from cloud_vms where destroyed_at is null and provider = 'freestyle' and status = 'running'`.
2. **Canary.** Run one machine you own, then attach to it from the Mac:

   ```bash
   cd web
   FREESTYLE_API_KEY=... bun scripts/upgrade-fleet-cmux-tui.ts --vm <vm-id>
   ```

3. **Fleet.** Internal machines, then external:
   `bun scripts/upgrade-fleet-cmux-tui.ts --vms-file <file>` (one id per line).
4. **Backfill** machines that were created before snapshot-v2 and now report
   `OK`, one reviewed statement, guarded so it cannot touch anything else:

   ```sql
   update cloud_vms
      set provider_metadata = provider_metadata || '{"cmuxTuiContract":"snapshot-v2","cmuxRemoteAuth":"trusted-carrier"}'::jsonb,
          updated_at = now()
    where provider_vm_id = any($1)
      and destroyed_at is null
      and coalesce(provider_metadata->>'cmuxTuiContract', '') = ''
      and (provider_metadata ? 'networkIpv4' or provider_metadata ? 'networkIpv6')
   returning provider_vm_id;
   ```

   Save the rows first (`select row_to_json(v) ...`). Confirm the next attach
   for each machine returns 200 (Axiom `cmux-prod-otel-traces`, span
   `POST /api/vm/[id]/attach-endpoint`).

What the guest script (`web/scripts/cloud-vm/cmux-tui-upgrade.sh`) does per
machine: it runs detached as root from its own run directory
(`/var/lib/cmux-tui-upgrade/run-<time>-<commit>/`, with `result` and `log`),
and holds a per-machine lock, so a second run reports `SKIP busy`. Before it
touches the daemon it atomically installs the current state-mount helper and
runs its `ensure` path, so a running machine receives the bounded state-image
growth fix even when its daemon is crash-looping. If the daemon upgrade needs
to roll back, the previous helper is restored with the binary.

- `SKIP unsupported-cloud-auth`: the supervisor starts neither a trusted-carrier
  daemon nor a `freestyle-edge-grant` host-configured daemon. A new binary
  would not make it attachable; the machine is image-only (below).
- `SKIP disk-free=<n>MB`, `SKIP no-daemon`, `SKIP daemon-not-listening`:
  nothing changed. A no-daemon machine usually crash-loops or has a full
  disk; inspect it.
- Otherwise it saves the running binary into the run directory, runs the
  pinned install command the bake uses (sha256-verified, atomic rename), sends
  the listening daemon SIGTERM, and waits up to 10 minutes for the
  supervisor's new daemon to listen. `OK upgraded` means the new daemon serves,
  no terminal host died, and the terminal count did not drop; either loss is
  `FAIL` instead, and `UNVERIFIED` means every host survived but a terminal
  count could not be read, so check that machine by hand.
- When the new daemon crashes or never listens, the script restores the saved
  binary and restarts the daemon. The new daemon may already have migrated
  on-disk state that the old binary cannot open, so the restore is trusted
  only when the old daemon serves again: `ROLLBACK` means it does,
  `FAIL rollback-daemon-unhealthy` means it does not and the machine needs a
  person (reinstall the target and debug it, or recreate the machine).

A connected Mac sees one daemon restart per upgraded machine: its link drops
and resumes; the terminals and their processes do not restart.

## When a machine cannot be upgraded

Some machines can never take a new contract in place: a supervisor too old for
the daemon's command line, create-time provider config that is missing, or a
guest too broken to exec into. Plan for this outcome in every contract change:

1. **Detect.** The inventory above plus the guest script's `SKIP` results name
   these machines; report them with owners before merging the change.
2. **Refuse clearly.** Attach returns a non-retryable status and code, and the
   client shows "Recreate this machine" instead of retrying.
3. **Keep the user's data reachable.** `cmux vm push`, `cmux vm pull` and exec
   do not use the attach route; do not gate them on the attach contract.
4. **Offer recreation.** A new machine from the current image; the user
   carries files across. Tell external owners before their machine stops
   working, not after.
5. **Stop the cost.** Idle machines that cannot be served still bill. Stop
   them with the owner's consent.
