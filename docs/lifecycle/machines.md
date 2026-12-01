# Lifecycle flow: machines (add, connect, lose the network, sleep and wake, remove)

Part 3 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

Scope: a remote Mac or Linux VM the person adds to cmux NEXT (not a cmux Cloud machine, except where they share code).

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | Add a machine | Add Machine card (sidebar Machines section, palette, Settings > Devices): host field or picked candidate (ssh config, in-app peer), name field, checklist with a word per step, Try Again on a failed step, Open Workspace at the end. Joined machines come from a pair code or the join consent ask | `AddMachineDialog`, `AddMachineModel.add/begin/fix`, `AddMachineChecklist`, `SSHConfigHosts`, `HostCLI` (runs `acpmux machine join`/doctor), `MachineJoinService`, `JoinConsent*`; tests `AddMachineFlowTests` (`addRunsEnrollAndEndsReady`, `aFailedStepFailsTheRunAndTryAgainRunsIt`), `MachineJoinLineFlowTests`, `JoinConsentTests`, `PairInviteFlowTests`, `AddMachineShotsTests` |
| 2 | First connect | Row says Connecting, then Connected; an old or missing remote app asks to install, with progress ("Installing"); auth, host key and unreachable each name the cause with Copy Error | `SSHService.connect(destination:)`, `SSHMachineSession`, `SSHConnectionMachine` (status/events), `SSHMachineLink` (spawn, probe, first dial), `RemoteInstaller`, `SSHConnectRecovery`, `SSHConnectingRows`; tests `RemoteLinkFirstDialTests`, `RemoteConnectRecoveryTests`, `SSHConnectRecoveryTests`, `SSHLinkStartupFailureTests`, `SSHStaticInstallNoticeTests`, `AARemoteConnectSequenceTests` |
| 3 | Network lost | Row leaves Connected within the link's liveness window and reads Reconnecting; open terminals and chats keep their place and show a quiet reconnect, no error | `SSHConnectionMachine` (`linkInterrupted`/`linkLost` -> `reconnecting`), `SSHMachineLink` (link client is the only redialer, cmuxterm-hq#7766), `SSHCommandLine` (`-oConnectTimeout=15`); tests `SSHLinkReconnectingTests`, `RemoteTerminalReconnectQuietTests`, `RemoteMachinesConnectionQuietTests`, `SSHMachineLinkRecoveryTests` |
| 4 | Network back, reconnect | Link redials by itself, row returns to Connected, no click; manual Reconnect always works and refills the retry budget | `SSHMachineLink` (redial), `SSHMachineSession.wake/connect`, `SSHService.reconnect`, `MachineReconnectRoute`, `DaemonService.retryWake`; tests `RemoteLinkOneRedialerTests`, `SSHSessionInUseTests`, `MachineReconnectRouteTests` |
| 5 | Local Mac sleeps and wakes | On wake every autoConnect SSH, server and joined machine redials with no click and no stale Connected | SSH: `SSHService.start` didWake -> `wakeAll(.systemWake)` (SSHService.swift:98). Server/joined: `ServerReachService.start` (didBecomeActive only on main) -> fixed on `lane/lifecycle-p3-joined-wake` (66a98c79315f): both use `ReturnSignals.stream()` (CmuxNextWakeups). No test yet |
| 6 | Remote machine sleeps and wakes | Row shows Reconnecting/Unreachable while it sleeps (not an error pop-up), recovers without a click once reachable; Wake action for cloud/Mac servers | `SSHConnectionMachine` unreachable -> redial, `ServerMachineSession.wake`, `MachineReconnectRoute.wakeServer`, `CloudMachineWire` (path monitor, cloud only); tests `MachineReconnectRouteTests`, `SSHPlainStatusDetailTests`, `SidebarSpaceReachabilityTests` |
| 7 | Remove the machine | Undo toast, row gone at once; after the toast the saved host, the home session record (order, groups, pins) and the acpmux peer are all gone, and a route another session uses keeps its peer | `SSHService.hide/unhide/commitForget/forgetMachines(reachingPeer:)`, `SSHPeerForgets`, `RemoteForgetUndo`, `ServerReachService.remove`, `JoinedMachineStore.perform`; tests `ForgetRemovesBothListsTests`, `RemoteGroupRemoveRefusesTests`, `InternalPageForgetTeardownTests`, `JoinedMachineRowsTests` |


### Suspected bugs

- No network-change observer: `SSHConnectionMachine.Wake.networkChanged` (SSHConnectionMachine.swift:62, 183) is only sent by tests (SSHSessionInUseTests.swift:35); no `NWPathMonitor` feeds SSH or server machines (only cloud `CloudMachineWire.swift:113`, phone host, updater). Step 4 depends on the link's own redial timer.
- Copy promises it: "It tries again when the network changes" (RemoteStrings.swift:117) while nothing observes the network.
- Server and joined machines woke only on `didBecomeActive` (ServerReachService.swift:~97), never on system wake; fixed on `lane/lifecycle-p3-joined-wake`, not yet on main, and no test covers either service's wake.
- `ServerMachineSession.wake()` sends `.user` to the link (ServerMachineSession.swift:104), so an app-activation wake refills the budget and retries auth failures like a click; `SSHService.wakeAll` sends the right `.appActivated`/`.systemWake`.
- `ServerReachService.remove` ends silently when no record id, no `profiles` capability or no home connection (ServerReachService.swift:~300): the registry record stays and the server can return on the next read.
- `SSHService.commitForget` logs a failed `forgetSession` and moves on (SSHService.swift:~290): the machine can come back from the registry with no message to the person.

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty `ACPMUX_HOME`; add a second fleet Mac as the remote.
- Existing profile: the same, starting from a profile that already has machines, chats and terminals on them.

| Step | Fresh | Existing | Bug | PR |
|------|-------|----------|-----|----|
| (walk pending) | | | | |

## Journey test

Drive step 1 to 7 headlessly in `CmuxNextAppTests` (swift test, no GUI), extending the existing fakes rather than a new harness:

- Add and connect: `AddMachineFlowTests` fake `AddMachineServices` plus `RemoteLinkFirstDialTests` link fakes.
- Drop and reconnect: `SSHLinkReconnectingTests`, `RemoteLinkOneRedialerTests`, `SSHSessionInUseTests` (drive `SSHConnectionMachine.handle` with `.linkInterrupted`, `.wake(.networkChanged)`).
- Wake: post `NSWorkspace.didWakeNotification` on `NSWorkspace.shared.notificationCenter` (after joined-wake merges) against a `ServerReachService` and `SSHService` built as in `ServerReachAdmissionTests` and `ForgetRemovesBothListsTests.service()`; assert both reconnect.
- Remove: `ForgetRemovesBothListsTests` (`forgetRemovesThePeerOnlyWhenItIsWritten`) and `JoinedMachineRowsTests`.
- Planned file: `MachineLifecycleJourneyTests.swift` (CmuxNextAppTests) chaining the above and asserting the sidebar status after each step; fail first on step 5 (server) and on step 4 without a network signal.
- Real daemon leg: Rust `cmux-tui/crates/acpmux` tests for `machine join`; GUI leg on a fleet Mac pair with `cmux-ci`. chat-sim (`webviews/test/fixtures/chat-sim`) only replays chats, so it is not the machine harness.
