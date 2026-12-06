#if os(iOS) && DEBUG
import CmuxAgentQuestion
import CmuxMobileAgentChat
import Foundation

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report
/// (cmuxterm-hq `reports/ios-states`, `InActionChiefCaptureUITests`).
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }

    /// `hang` never returns (until cancelled); `slow=N` waits N s; `fail` throws `message`.
    static func run(_ key: String, fail message: String) async throws {
        switch mode(key) {
        case "hang"?:
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            throw CancellationError()
        case let mode? where mode.hasPrefix("slow="):
            try? await Task.sleep(for: .seconds(Double(mode.dropFirst(5)) ?? 0))
        case "fail"?:
            throw MockFaultError(errorDescription: message)
        default: break
        }
    }
}

struct MockFaultError: LocalizedError {
    var errorDescription: String?
}

/// The mock account's Feed under the report's faults: a Mac behind the Feed that answers as a
/// dropped or slow one does (``FeedActions``), and the Feed's first state (`feed.load`).
/// Nothing without `CMUX_MOBILE_FAULTS`.
/// - `feed.load=empty|hang`: no events yet, live (`empty`) or waiting for the Mac (`hang`);
/// - `feed.refresh=fail|hang|slow=N`: pull to refresh (and Retry) re-reads the Mac;
/// - `feed.respond=fail|hang`: an Allow or answer on its way to the Mac;
/// - `feed.terminalReply=fail|hang`, `feed.clearAll=fail`, `feed.markAllRead=fail`: the shell's routes.
@MainActor
public enum MockFeedFaults {
    private static var actions: MockFeedActions?

    public static func applyIfConfigured(store: FeedStore = .shared) {
        switch MockFaults.mode("feed.load") {
        case "empty"?:
            store.replaceAll([])
            store.syncState = .live
        case "hang"?:
            store.replaceAll([])
            store.syncState = .connecting
        default: break
        }
        if ["feed.refresh", "feed.respond"].contains(where: { MockFaults.mode($0) != nil }) {
            let mock = MockFeedActions()
            actions = mock
            store.actions = mock
        }
    }

    /// The shell's Feed routes for a mock account (nil without their fault, as before).
    public static func installRouting(_ routing: FeedRouting = .shared) {
        if MockFaults.mode("feed.terminalReply") != nil {
            routing.replyToTerminal = { _, _ in
                do {
                    try await MockFaults.run("feed.terminalReply", fail: "Not connected to that Mac. Nothing was typed.")
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
        }
        if MockFaults.mode("feed.clearAll") != nil {
            routing.clearAllNotifications = {
                try await MockFaults.run("feed.clearAll", fail: "Can't reach your Mac right now.")
            }
        }
        if MockFaults.mode("feed.markAllRead") != nil {
            routing.markAllNotificationsRead = {
                try await MockFaults.run("feed.markAllRead", fail: "Can't reach your Mac right now.")
                return 0
            }
        }
    }
}

/// A Mac behind the Feed whose answers fail or never come (``MockFeedFaults``).
@MainActor
final class MockFeedActions: FeedActions {
    func refresh() async throws {
        try await MockFaults.run("feed.refresh", fail: FeedStore.notConnectedRefreshMessage)
    }

    func answer(_ item: FeedItem, question: AgentQuestion, with answer: AgentQuestionAnswer) async throws {
        try await MockFaults.run("feed.respond", fail: FeedStore.notConnectedMessage)
    }

    func respond(_ item: FeedItem, request: ACPPermissionRequest, option: ACPPermissionOption) async throws {
        try await MockFaults.run("feed.respond", fail: FeedStore.notConnectedMessage)
    }

    func decline(_ item: FeedItem, question: AgentQuestion) async throws {
        try await MockFaults.run("feed.respond", fail: FeedStore.notConnectedMessage)
    }

    func message(for error: any Error) -> String { error.localizedDescription }
}
#endif
