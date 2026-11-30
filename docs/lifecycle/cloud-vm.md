# Lifecycle flow: Cloud VM create, pause, resume, delete, and failure

Part 4 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

Draft: the steps and the code behind each. The fleet walk (fresh and existing profile), the journey test and the
bug fixes follow, one PR per class.

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | Create from the app | New Cloud machine from the agent pane or Settings > Cloud; a spec is picked, progress shows, the pane opens on the machine | `AgentPaneCloudStart*.swift`, `AgentPaneCloudMachineRequest.swift` |
| 2 | Create from the CLI | `cmux vm new` returns an id, waits for ready, prints how to attach | `cmux-tui/src/cli/vm.rs`, `cli/vm_ready.rs` |
| 3 | Backend create | Admission, plan limits, provider create, ready wait; errors carry a reason and a next step | `web/services/vms/createWait.ts`, `fleetAdmission.ts`, `providerGateway.ts`, `vmErrorMessages.ts` |
| 4 | Idle pause | A machine with no attached client and no work pauses after its idle window; the app says so | `web/services/vms/idlePause*.ts`, `backend/apps/api/src/auto-pause.ts`, `CloudIdlePauseTests.swift` |
| 5 | Explicit pause | `cmux vm pause` / the app's Pause; state reads back paused within seconds | `cli/vm_short.rs`, `goPause.ts` |
| 6 | Resume | Opening the pane, Reconnect or `cmux vm resume` wakes it; terminals and agent chats reattach | `AgentPaneCloudWakeOnIntent.swift`, `AgentPaneCloudStartResume.swift`, `cli/vm_short.rs` |
| 7 | Delete | `cmux vm rm` / the app's Delete asks once, frees the machine, and the pane and sidebar drop it | `cli/vm_cleanup.rs`, `reaper.ts` |
| 8 | Failure | Create over plan limit, provider error, resume of a missing VM, network loss mid-create: each shows a reason, a next step and Retry | `vmErrorMessages.ts`, `providerErrors.ts`, `AgentPaneCloudPrewarmFailures.swift` |

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty `ACPMUX_HOME`, sign in, create, pause, resume, delete.
- Existing profile: the same from a profile that already has Cloud machines and a Cloud chat.

Each step that is slow, wrong, unclear or off-style goes here, with a screenshot.

| Step | Fresh | Existing | Bug | PR |
|------|-------|----------|-----|----|
| (walk pending) | | | | |

## Journey test

Planned: a cmux-tui integration test drives create, pause, resume and delete through `cmux vm` against the
backend's fake provider, and asserts the state each step reads back and the message each failure prints. A GUI
matrix run on cmux-ci covers the app pane on the same flow.

Related open work: cmux#70473 (team never-sleep, wake path recovers), cmux#35919 (Reconnect wakes a paused
machine), cmux#42274 (resume by label), cmux#48206 (find a VM in every team), cmux#69545 (relay quiet before pause).
