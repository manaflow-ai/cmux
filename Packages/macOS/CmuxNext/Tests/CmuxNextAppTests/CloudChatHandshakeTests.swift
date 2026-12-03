@testable import CmuxNextApp
import Foundation
import Testing

@MainActor @Suite
struct CloudChatHandshakeTests {
    /// A Cloud chat's handshake answers before its credential restore does: the restore reaches the
    /// machine, and the page draws nothing of the chat until the handshake answers, so awaiting it
    /// held every Cloud chat on a spinner a local chat never showed. The open-time restore runs
    /// beside the handshake with `allowReconnect == false` so opening a paused machine's chat never
    /// wakes it.
    @Test(.timeLimit(.minutes(1))) func aCloudChatsHandshakeDoesNotWaitForItsCredentialRestore() async throws {
        let release = AsyncStream<Void>.makeStream()
        let restored = AsyncStream<String>.makeStream()
        var host = AgentTabRemoteHost(surface: 7, session: "s-cloud", machine: "devbox", hostID: "devbox", endpoint: { throw CancellationError() })
        host.restoreCloudCredential = { surface, session, allowReconnect in
            restored.continuation.yield("\(surface)/\(session)/\(allowReconnect)")
            // Held until the handshake answered: a handshake that awaited this would never return.
            for await _ in release.stream { break }
            restored.continuation.finish()
            return true
        }
        let handshake = try await host.handshake(sessionId: nil)
        #expect(handshake.sessionId == "s-cloud")
        release.continuation.yield()
        var seen: [String] = []
        for await value in restored.stream { seen.append(value) }
        #expect(seen == ["7/s-cloud/false"])
    }

    /// A fronted Cloud chat opened while its machine is paused has no live daemon tree yet: its
    /// handshake must succeed on the persisted session so the pane renders its saved transcript,
    /// then pick up the live surface once the machine wakes, while still refusing a confirmed-missing tab.
    @Test(.timeLimit(.minutes(1))) func aPausedCloudChatHandshakeSucceedsBeforeLiveTreeLoads() async throws {
        @MainActor final class State {
            var treeLoaded = false
            var liveTab: (surface: UInt64, session: String?)?
        }
        let state = State()
        var host = AgentTabRemoteHost(surface: 0, session: "s-paused", machine: "Cloud machine", hostID: "registry:r1", endpoint: { throw CancellationError() })
        host.existing = { @MainActor in state.liveTab }
        host.liveTreeLoaded = { @MainActor in state.treeLoaded }
        host.readCapabilities = { @MainActor in
            .init(known: state.treeLoaded, trust: state.treeLoaded, login: state.treeLoaded, side: state.treeLoaded, fork: state.treeLoaded, ownerCloud: state.treeLoaded, linksHost: state.treeLoaded ? "registry:r1" : nil)
        }

        // Before the Cloud daemon connects (paused VM), handshake succeeds with the persisted session.
        let paused = try await host.handshake(sessionId: nil)
        #expect(paused.sessionId == "s-paused")
        #expect(paused.sessionMustExist == true)

        // After the VM wakes and mirrors its tree, handshake resolves the live tab.
        state.treeLoaded = true
        state.liveTab = (surface: 42, session: "s-paused")
        let woken = try await host.handshake(sessionId: nil)
        #expect(woken.sessionId == "s-paused")

        // Once the live tree is loaded and confirms the tab is gone, handshake refuses it as unknown_tab.
        state.liveTab = nil
        await #expect(throws: AgentRemoteStartRefusal(code: "agent_session.unknown_tab", machine: "Cloud machine")) {
            _ = try await host.handshake(sessionId: nil)
        }
    }

    /// When a remote host has an `existing` store lookup and that lookup returns nil, its credential
    /// gate must never fall back to a provisional or stale surface to deliver a Copilot grant.
    @Test(.timeLimit(.minutes(1))) func credentialGateDoesNotFallBackToUnconfirmedSurface() async throws {
        @MainActor final class Recorder { var surfaces: [UInt64] = [] }
        let recorder = Recorder()
        var host = AgentTabRemoteHost(surface: 9, session: "s-paused", machine: "Cloud machine", hostID: "registry:vm-1", endpoint: { throw CancellationError() })
        host.cloudMachineID = "vm-1"
        host.existing = { nil }
        host.liveTreeLoaded = { false }
        host.restoreCloudCredential = { surface, _, _ in
            await MainActor.run { recorder.surfaces.append(surface) }
            return true
        }
        let handshake = try await host.handshake(sessionId: nil)
        #expect(handshake.sessionId == "s-paused")
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.surfaces.isEmpty)
    }
}
