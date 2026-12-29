import CmuxNextDaemon
import CmuxNextCloud
import Foundation
import Testing

@Suite struct SSHChatBatchMoveTests {
    private func startedChat(_ session: String, chief: Bool = false) -> CloudMoveTargetRules.Chat {
        CloudMoveTargetRules.Chat(
            offered: false, started: true, chief: chief, running: nil, elsewhere: false,
            backHome: false, machines: [], session: session
        )
    }

    @Test func paletteReplyDecodesPausedCloudV3TargetMetadata() async throws {
        let json = """
        {
          "targets": [
            {"id": "auto", "label": "Auto", "kind": "auto", "status": "No connected machine can take this chat", "reason": "Connect an SSH machine"},
            {"id": "cloud-dev", "label": "cloud-dev", "kind": "cloud", "status": "paused · wakes on move", "paused": true, "cloudRegistryId": "vm_dev123", "reason": null}
          ]
        }
        """
        let reply = try #require(await CloudMoveTargetRules().paletteReply(Data(json.utf8)))
        #expect(reply.targets.count == 2)
        let cloud = reply.targets[1]
        #expect(cloud.id == "cloud-dev")
        #expect(cloud.kind == "cloud")
        #expect(cloud.isPausedCloudTarget)
        #expect(cloud.cloudRegistryId == "vm_dev123")
        #expect(cloud.reason == nil)
        #expect(!reply.targets[0].isPausedCloudTarget)
    }

    @Test func resolveCloudMachineIDRequiresExplicitRegistryIDAndFailsClosedOtherwise() {
        #expect(CloudMoveTargetRules.resolveCloudMachineID(cloudRegistryID: "vm_explicit") == "vm_explicit")
        #expect(CloudMoveTargetRules.resolveCloudMachineID(cloudRegistryID: "  vm_trimmed  ") == "vm_trimmed")
        #expect(CloudMoveTargetRules.resolveCloudMachineID(cloudRegistryID: nil) == nil)
        #expect(CloudMoveTargetRules.resolveCloudMachineID(cloudRegistryID: "") == nil)
        #expect(CloudMoveTargetRules.resolveCloudMachineID(cloudRegistryID: "   ") == nil)
    }

    @Test func batchMoveWakesPausedTargetOnceDeduplicatesSkipsUnstartedAndReportsPartialResults() async {
        actor Recorder {
            var wakeCount = 0
            var movedSessions: [String] = []
            var progressSteps: [(Int, Int, String)] = []
            var seenPeerURLs: [String] = []

            func recordWake() { wakeCount += 1 }
            func recordProgress(_ current: Int, _ total: Int, _ id: String) { progressSteps.append((current, total, id)) }
            func recordMove(_ session: String, _ peers: [CloudMoveTargetRules.Peer]) {
                movedSessions.append(session)
                seenPeerURLs.append(peers.first?.url ?? "")
            }
        }
        let recorder = Recorder()
        let unstarted = CloudMoveTargetRules.Chat(
            offered: false, started: false, chief: false, running: nil, elsewhere: false,
            backHome: false, machines: [], session: nil
        )
        let items = [
            SSHChatBatchMove.Item(id: "t1", title: "One", chat: startedChat("s1")),
            SSHChatBatchMove.Item(id: "t1-dup", title: "One dup", chat: startedChat("s1")),
            SSHChatBatchMove.Item(id: "t-draft", title: "Draft", chat: unstarted),
            SSHChatBatchMove.Item(id: "t-chief", title: "Chief", chat: startedChat("s-chief", chief: true)),
            SSHChatBatchMove.Item(id: "t2", title: "Two", chat: startedChat("s2")),
            SSHChatBatchMove.Item(id: "t3", title: "Three", chat: startedChat("s3")),
        ]

        let report = await SSHChatBatchMove().run(
            items: items,
            to: "cloud-dev",
            peers: [CloudMoveTargetRules.Peer(name: "cloud-dev", url: "")],
            wake: {
                await recorder.recordWake()
                return .success([CloudMoveTargetRules.Peer(name: "cloud-dev", url: "ssh://cloud-dev")])
            },
            progress: { current, total, item in
                await recorder.recordProgress(current, total, item.id)
            },
            move: { chat, dest, peers, _ in
                let session = chat.session ?? ""
                await recorder.recordMove(session, peers)
                switch session {
                case "s1": return .moved(session: "\(dest)/s1")
                case "s2": return .failed("transfer.signed_out: Claude Code is not signed in on cloud-dev")
                default: return .needsConfirmation(code: "running_turn", dirty: false)
                }
            }
        )

        #expect(await recorder.wakeCount == 1)
        #expect(await recorder.movedSessions == ["s1", "s2", "s3"])
        #expect(await recorder.seenPeerURLs == ["ssh://cloud-dev", "ssh://cloud-dev", "ssh://cloud-dev"])
        let steps = await recorder.progressSteps
        #expect(steps.count == 3)
        #expect(steps[0].0 == 1 && steps[0].1 == 3 && steps[0].2 == "t1")
        #expect(steps[2].0 == 3 && steps[2].1 == 3 && steps[2].2 == "t3")

        #expect(report.wakeError == nil)
        #expect(report.skipped == ["t1-dup", "t-draft", "t-chief"])
        #expect(report.moved == [SSHChatBatchMove.MovedItem(id: "t1", title: "One", session: "cloud-dev/s1")])
        #expect(report.failed.count == 1)
        #expect(report.failed[0].id == "t2")
        #expect(report.needsConfirmation == [SSHChatBatchMove.ConfirmationItem(id: "t3", code: "running_turn", dirty: false)])
        #expect(report.attemptedCount == 3)
    }

    @Test func batchMoveAbortsImmediatelyWhenWakeFailsAndDoesNotWakeWhenNothingEligible() async {
        actor Counter {
            var wakes = 0
            var moves = 0
            func incWake() { wakes += 1 }
            func incMove() { moves += 1 }
        }
        let c1 = Counter()
        let failedWake = await SSHChatBatchMove().run(
            items: [SSHChatBatchMove.Item(id: "t1", title: "One", chat: startedChat("s1"))],
            to: "cloud-dev",
            peers: [],
            wake: {
                await c1.incWake()
                return .failure(SSHMoveRefusal(message: "Could not wake cloud-dev."))
            },
            move: { _, _, _, _ in
                await c1.incMove()
                return .moved(session: "cloud-dev/s1")
            }
        )
        #expect(failedWake.wakeError == "Could not wake cloud-dev.")
        #expect(await c1.wakes == 1)
        #expect(await c1.moves == 0)

        let c2 = Counter()
        let emptyBatch = await SSHChatBatchMove().run(
            items: [SSHChatBatchMove.Item(id: "t-chief", title: "Chief", chat: startedChat("s0", chief: true))],
            to: "cloud-dev",
            peers: [],
            wake: {
                await c2.incWake()
                return .success([])
            },
            move: { _, _, _, _ in
                await c2.incMove()
                return .moved(session: "cloud-dev/s0")
            }
        )
        #expect(emptyBatch.skipped == ["t-chief"])
        #expect(await c2.wakes == 0)
        #expect(await c2.moves == 0)
    }

    @Test func detectsPausedCloudV3TargetFromLivePeersOrCachedPaletteMetadata() {
        let peers = [
            CloudMoveTargetRules.PeerState(name: "cloud-dev", url: "ssh://cloud-dev", connected: false, state: "offline", link: "paused", leased: true, cloudRegistryID: "vm_dev123"),
            CloudMoveTargetRules.PeerState(name: "live-box", url: "ssh://live-box", connected: true, state: "connected", link: "connected"),
            CloudMoveTargetRules.PeerState(name: "offline-box", url: "ssh://offline-box", connected: false, state: "offline", link: "offline"),
        ]

        let direct = CloudMoveTargetRules.pausedCloudTarget(named: "CLOUD-DEV", peers: peers, cachedCloudRegistryIDs: [:])
        #expect(direct.isPaused)
        #expect(direct.cloudRegistryID == "vm_dev123")

        let prefixed = CloudMoveTargetRules.pausedCloudTarget(named: "peer:cloud-dev", peers: peers, cachedCloudRegistryIDs: [:])
        #expect(prefixed.isPaused)
        #expect(prefixed.cloudRegistryID == "vm_dev123")

        let cached = CloudMoveTargetRules.pausedCloudTarget(named: "cloud-other", peers: peers, cachedCloudRegistryIDs: ["cloud-other": "vm_cached"])
        #expect(cached.isPaused)
        #expect(cached.cloudRegistryID == "vm_cached")

        let connectedOverridesCache = CloudMoveTargetRules.pausedCloudTarget(named: "live-box", peers: peers, cachedCloudRegistryIDs: ["live-box": "vm_stale"])
        #expect(!connectedOverridesCache.isPaused)

        let offline = CloudMoveTargetRules.pausedCloudTarget(named: "offline-box", peers: peers, cachedCloudRegistryIDs: [:])
        #expect(!offline.isPaused)

        let auto = CloudMoveTargetRules.pausedCloudTarget(named: "auto", peers: peers, cachedCloudRegistryIDs: ["auto": "vm_bad"])
        #expect(!auto.isPaused)
    }

    @Test func wakeAttachResolvesMachineConnectsWithUserOriginAndWaitsForConnectedPeer() async {
        actor FakeOps {
            var calls: [(op: String, machine: String?, origin: AppsRunRequest.Origin)] = []
            var peerReads = 0
            func record(op: String, machine: String?, origin: AppsRunRequest.Origin) {
                calls.append((op, machine, origin))
            }
            func nextPeers() -> [CloudMoveTargetRules.PeerState] {
                peerReads += 1
                if peerReads == 1 {
                    return [CloudMoveTargetRules.PeerState(name: "cloud-dev", url: "ssh://cloud-dev", connected: false, state: "offline", link: "paused", leased: true)]
                }
                return [CloudMoveTargetRules.PeerState(name: "cloud-dev", url: "ssh://cloud-dev", connected: true, state: "connected", link: "connected", leased: true, cloudRegistryID: "vm_dev123")]
            }
        }
        let fake = FakeOps()
        actor ReconnectTracker {
            var waitedPeers: [String] = []
            func record(_ name: String) { waitedPeers.append(name) }
        }
        let reconnects = ReconnectTracker()
        let wake = SSHChatMoveWake(waitForReconnect: { peer in await reconnects.record(peer) })
        let result = await wake.attach(
            target: "cloud-dev",
            cloudRegistryID: "vm_dev123",
            appOps: { op, args, _, origin in
                await fake.record(op: op, machine: args["machine"]?.stringValue, origin: origin)
                return .object(["state": .string("up")])
            },
            readPeers: { await fake.nextPeers() }
        )

        guard case .success(let refreshed) = result else {
            Issue.record("expected wake attach to succeed")
            return
        }
        #expect(refreshed.first?.connected == true)
        let calls = await fake.calls
        #expect(calls.count == 1)
        #expect(calls[0].op == "cloud.machine.connect" && calls[0].machine == "vm_dev123" && calls[0].origin == .user)
        #expect(await reconnects.waitedPeers == ["cloud-dev"])

        // Fails closed without calling connect when authoritative cloudRegistryID is absent.
        let missingID = await wake.attach(
            target: "vm_dev123",
            cloudRegistryID: nil,
            appOps: { _, _, _, _ in Issue.record("must not call connect without registry id"); return .object([:]) },
            readPeers: { [] }
        )
        if case .failure(let refusal) = missingID {
            #expect(refusal.message == "wake_failed")
        } else {
            Issue.record("expected wake attach to fail closed without cloudRegistryID")
        }

        // Fails closed when peer never reports connected after connect + daemon reconnect wait.
        let neverConnected = await wake.attach(
            target: "cloud-dev",
            cloudRegistryID: "vm_dev123",
            appOps: { _, _, _, _ in .object(["state": .string("up")]) },
            readPeers: { [CloudMoveTargetRules.PeerState(name: "cloud-dev", url: "ssh://cloud-dev", connected: false, state: "offline", link: "paused", leased: true)] }
        )
        if case .failure(let refusal) = neverConnected {
            #expect(refusal.message == "wake_failed")
        } else {
            Issue.record("expected wake attach to fail closed when peer stays disconnected")
        }
    }
}
