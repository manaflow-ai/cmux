# Lifecycle flow: Cloud VM create, pause, resume, delete, and failure

Part 4 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

Draft: the steps and the code behind each. The fleet walk (fresh and existing profile), the journey test and the
bug fixes follow, one PR per class.

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | Create from the app | New Cloud machine from the agent pane or Settings > Cloud; a spec is picked, progress shows, the pane opens on the machine | `Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudStart.swift`, `Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudMachineRequest.swift`, `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudMachineCreateFlow.swift`, `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudMachineCreation.swift`, `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Handlers/CloudHandlers+Account.swift` (`cloud new-machine`) |
| 2 | Create from the CLI | `cmux vm new` returns an id, waits for ready, prints how to attach | `cmux-tui/crates/cmux-tui/src/cli/vm.rs` (app absent: VM API), `cli/vm_short.rs` (app verbs), `cli/vm_ready.rs` |
| 3 | Backend create | Admission, plan limits, provider create, ready wait; errors carry a reason and a next step | `backend/packages/protocol/src/cloud-machine-ops.ts` (`cloud.machine.create` and its error codes), `web/services/vms/createWait.ts`, `fleetAdmission.ts`, `providerGateway.ts`, `vmErrorMessages.ts` |
| 4 | Idle pause | A machine with no attached client and no work pauses after its idle window; the app says so | `web/app/api/cron/vm-idle-pause/route.ts` -> `web/services/vms/idlePauseJob.ts`, `idlePause.ts` (`decideVmIdlePause`), `backend/apps/api/src/auto-pause.ts`; app: `CloudService.setIdlePause`, `CloudIdlePauseTests.swift` |
| 5 | Explicit pause | `cmux vm pause` / the app's Pause; state reads back paused within seconds | `cli/vm_short.rs` (`pause` -> `cloud pause-machine`), catalog `cmux-action-catalog/src/catalog/cloud.rs` (`cloudPauseMachine`), `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Handlers/CloudHandlers+Machine.swift`, `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudService.swift` (`pauseMachine`), `CmuxNextCloud/Bootstrap/CloudAppOp.swift` (`CloudMachinePower`, op `cloud.machine.pause`) |
| 6 | Resume | Opening the pane, Reconnect or `cmux vm resume` wakes it; terminals and agent chats reattach | `Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudWakeOnIntent.swift`, `Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudStartResume.swift`, `cli/vm_short.rs`, `CloudHandlers+Machine.swift` (`cloudResumeMachine`), `CloudService.resumeMachine` (op `cloud.machine.start`), `cmux-tui/crates/cmux-cloud-machine/src/power.rs` |
| 7 | Delete | `cmux vm rm` / the app's Delete asks once, frees the machine, and the pane and sidebar drop it | `cli/vm_short.rs` (`ask_delete`, `rm` -> `cloud kill-machine`), `CloudHandlers+Machine.swift` (`cloudKillMachine`), `CloudService.deleteMachine` (op `cloud.machine.delete`), `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudMachineSession.swift` (`retainForDeleteTransition`); orphans: `web/services/vms/reaper.ts` |
| 8 | Failure | Create over plan limit, provider error, resume of a missing VM, network loss mid-create: each shows a reason, a next step and Retry | protocol error codes in `cloud-machine-ops.ts`, `web/services/vms/vmErrorMessages.ts`, `providerErrors.ts`, `Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneCloudPrewarmFailures.swift`, list answer `cmux-tui/crates/cmux-cloud-handlers/src/fields.rs` (`machine_list`: `error`, `pending_error`, creating `reason`) |

## Bugs found by reading

| # | Step | Bug | Where | PR |
|---|------|-----|-------|----|
| R1 | 5, 6 | `cmux vm resume` answers `status: running` as soon as `cloud.machine.start` returns, but the op answers `starting` and only a later upsert brings `running` (protocol doc of `CloudMachineStart`). Pause hardcodes `paused` the same way where the op answers `pausing`. A script that runs `vm resume dev && vm exec dev ...` is told the VM runs before it does. | `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Handlers/CloudHandlers+Machine.swift:195`, `:202`; `backend/packages/protocol/src/cloud-machine-ops.ts:377-378` | fixed: pause and resume answer the status the op returned (`pausing`, `starting`), falling back to those when it names none; `CloudMachinePower.run` returns it (lane/lifecycle-p4-power-answer) |
| R2 | 1, 8 | A VM named while it is still being made (`cmux vm new dev`, then `cmux vm pause dev`) is refused as `cloud.unknown_machine` ("no Cloud VM of yours has the id or name dev"); with no name the same state says "still being made". A create that failed reads as unknown too, and its reason is dropped. | `cmux-tui/crates/cmux-tui/src/cli/vm_short.rs:217-260` | lane/lifecycle-p4-vm-making-named |
| R3 | 8 | `cmux vm ls` shows a failed create as `failed` with no reason, and a VM whose last pause/resume/delete failed (`error`) or whose start waits on an error (`pending_error`) shows only its status, though the app's list answer carries both. | `cmux-tui/crates/cmux-tui/src/cli/vm_short.rs:381-403` | lane/lifecycle-p4-vm-making-named |
| R4 | 7 | `cmux vm rm` that finished inside the wait still answers `pending: true, status: deleting` (the same fields as a timed-out one), so a caller cannot tell a delete that landed from one still running. The list settles it later. | `CloudHandlers+Machine.swift:184-186`, `cmux-tui/crates/cmux-cloud-handlers/src/fields.rs:29` | open |

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty `ACPMUX_HOME`, sign in, create, pause, resume, delete.
- Existing profile: the same from a profile that already has Cloud machines and a Cloud chat.

Each step that is slow, wrong, unclear or off-style goes here, with a screenshot.

| Step | Fresh | Existing | Bug | PR |
|------|-------|----------|-----|----|
| (walk pending) | | | | |

## Journey test

`cmux-tui/crates/cmux-tui/tests/cloud_vm_journey.rs` (cmux#70629), run with
`cargo test -p cmux-tui --test it cloud_vm_journey`. The built `cmux` binary, with no app (the VM API route), runs
`vm new` → `vm show` (running) → `vm pause` (paused, read back) → `vm resume` (running, read back) → `vm rm`
(gone from `vm ls`). It then checks the failures: `resume` and `rm` of a gone VM (not found, exit 14), and a
create the provider refuses (503, exit 18, which prints the `--idempotency-key` to retry with). Each step runs
against a stateful fake VM API on loopback: no network, no spend.

Still to come: the app route (`cloud pause-machine` and the others through the app socket), which carries bugs
R1 to R4, and a GUI matrix run on cmux-ci for the pane on the same flow.

Related open work: cmux#70473 (team never-sleep, wake path recovers), cmux#35919 (Reconnect wakes a paused
machine), cmux#42274 (resume by label), cmux#48206 (find a VM in every team), cmux#69545 (relay quiet before pause).
