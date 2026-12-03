#if canImport(CmuxMobileLinkFFI)
import CmuxConnectivityTelemetry
import CmuxMobileLinkFFI
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "catch-up")

/// One-request foreground catch-up over the Mac's `catch-up` link service (cmux#54108): the
/// phone opens that one channel with every cursor it holds and reads one reply, instead of a
/// separate call per surface. Rust (`PhoneCatchUp`) builds the request and reads the reply;
/// Swift opens the channel and hands the bytes over. Leo, 2026-11-24: "the syncing can
/// arguably happen in the background too, so deltas can be sipped and maintained".
///
/// Off by default (`enabledKey`). The terminal's `daemon` channel resumes beside it as
/// before; a Mac without the service gets today's list.
@MainActor
final class MacCatchUps {
    /// Off by default; on, a foreground asks each served Mac by one `catch-up` request.
    nonisolated static let enabledKey = "cmuxMobile.settings.catchUpOneRequest"
    /// The reply carries a whole tree at most (1.7 MB at 1,000 workspaces) and the chats'
    /// budget (at most 256 KiB): past this it is not read.
    nonisolated static let replyLimit = 8 * 1024 * 1024
    nonisolated static let replyTimeout: Duration = .seconds(20)

    nonisolated static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// The Macs a wake catches up, one round each: the served ones, none with the setting off.
    nonisolated static func macsToCatchUp(served: [String], defaults: UserDefaults = .standard) -> [String] {
        guard enabled(defaults) else { return [] }
        var seen = Set<String>()
        return served.filter { seen.insert($0).inserted }
    }

    private let defaults: UserDefaults
    private var cursors: [String: PhoneCatchUp] = [:]
    /// Macs that closed a `catch-up` open with `unknown_service`: asked as today until relaunch.
    private var withoutService: Set<String> = []
    private var running: [String: Task<Void, Never>] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static func cursorKey(_ macID: String) -> String { "cmuxMobile.catchUp.cursors.\(macID)" }
    /// Where the Mac said its relay deltas reached (`PhoneCatchUp.relayEncode`).
    private static func relayFloorsKey(_ macID: String) -> String { "cmuxMobile.catchUp.relayFloors.\(macID)" }

    /// The Mac's kept cursors (read once, then held).
    func cursors(for macID: String) -> PhoneCatchUp {
        if let held = cursors[macID] { return held }
        let opened = PhoneCatchUp.open(kept: defaults.data(forKey: Self.cursorKey(macID)))
        if let floors = defaults.data(forKey: Self.relayFloorsKey(macID)) { opened.relayRestore(kept: floors) }
        cursors[macID] = opened
        return opened
    }

    func keep(_ macID: String) {
        guard let held = cursors[macID] else { return }
        defaults.set(held.encode(), forKey: Self.cursorKey(macID))
        defaults.set(held.relayEncode(), forKey: Self.relayFloorsKey(macID))
    }

    func lacksService(_ macID: String) -> Bool { withoutService.contains(macID) }
    func markWithoutService(_ macID: String) { withoutService.insert(macID) }

    /// The Mac's hostd capabilities were read again (`version`): a refusal of the window keys
    /// ends, so the next round may carry them (`PhoneCatchUp.hostCapabilitiesRead`).
    func hostCapabilitiesRead(_ macID: String) { cursors[macID]?.hostCapabilitiesRead() }

    /// How a round ended.
    enum Round: Equatable {
        /// The reply frame to apply.
        case reply(Data)
        /// The Mac has no `catch-up`: list as today.
        case listAsToday
        /// Today's error path.
        case failed
    }

    /// One catch-up round to `macID`: each request is built by Rust (window keys only where its
    /// gate allows them), `attempt` sends it, and Rust says what comes next (`PhoneCatchUp.decide`):
    /// apply, ask again at once without the window keys (an older hostd refused them, so its
    /// chat pages come in the retry), list as today, or fail as today. A retry carries no window
    /// keys, so Rust never asks for a third attempt; the loop's bound only backs that up.
    static func round(
        _ phone: PhoneCatchUp, macID: String, ask: CatchUpAsk, wake: CatchUpWake,
        attempt: (String) async -> CatchUpOutcome
    ) async -> Round {
        for _ in 0..<2 {
            let args = LiveCoordinator.catchUpArgs(phone, ask: ask, wake: wake)
            let outcome = await attempt(args)
            switch phone.decide(macId: macID, argsJson: args, outcome: outcome) {
            case .apply:
                guard case .reply(let bytes) = outcome else { return .failed }
                return .reply(bytes)
            case .retryWithoutWindowKeys(let line, let refusals):
                log.info("\(line, privacy: .public)")
                ConnectivityTelemetry.shared.record(.link, "catch_up_window_refused", outcome: .failure, fields: [
                    "refusals": .number(Double(refusals)),
                ])
            case .listAsToday:
                log.info("catch-up: \(macID, privacy: .public) has no catch-up service; listing as today")
                return .listAsToday
            case .fail(let code, let reason):
                log.error("catch-up: \(macID, privacy: .public) \(code, privacy: .public): \(reason, privacy: .public)")
                return .failed
            }
        }
        return .failed
    }

    /// Runs `work` for the Mac unless one already runs.
    func run(_ macID: String, _ work: @escaping @MainActor () async -> Void) {
        guard running[macID] == nil else { return }
        running[macID] = Task { [weak self] in
            await work()
            self?.running[macID] = nil
        }
    }

    /// Reads the one reply frame (the channel closes after it).
    nonisolated static func readReply(_ channel: any LinkChannel) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    var bytes = Data()
                    while let chunk = try await channel.receive() {
                        bytes.append(chunk)
                        guard bytes.count <= replyLimit else {
                            throw LinkError(code: "too_large", message: "catch-up reply past \(replyLimit) bytes")
                        }
                    }
                    if bytes.isEmpty, let error = channel.closedBy, error.code != "eof" { throw error }
                    return bytes
                }
                group.addTask {
                    try await Task.sleep(for: replyTimeout)
                    await channel.close(code: "timeout", reason: "catch-up timed out")
                    throw LinkError(code: "timeout", message: "catch-up timed out")
                }
                defer { group.cancelAll() }
                return try await group.next() ?? Data()
            }
        } onCancel: {
            Task { await channel.close(code: "cancelled", reason: "catch-up cancelled") }
        }
    }
}

extension LiveCoordinator {
    /// Foreground: each served Mac catches up by one `catch-up` request (when the setting is
    /// on). The link's resume and its `daemon` channel run beside it, not after it.
    func catchUpOnForeground() {
        catchUpServedMacs(.foreground)
    }

    /// Background: a push or a refresh wake catches each served Mac up by the same one
    /// request, so the chats and list are current before the person opens the app (Leo,
    /// 2026-11-24: "deltas can be sipped and maintained"). Off with the same setting.
    ///
    /// No handler calls this yet: the app has no background-fetch or remote-notification
    /// entry (`UIBackgroundModes` is `audio` only), and the FFI has no background request.
    func catchUpInBackground(pushChat: String?) {
        catchUpServedMacs(.background(pushChat: pushChat))
    }

    private func catchUpServedMacs(_ wake: CatchUpWake) {
        if case .background(let pushChat) = wake {
            // A Mac with no link up (asleep, the phone just woke) catches up from the relay's
            // delta log, when that setting is on, without dialing it.
            for session in sessions.values where session.servedLink == nil {
                catchUps.run(session.macID) { [weak self, weak session] in
                    guard let self, let session else { return }
                    _ = await self.relayCatchUp(session, pushChat: pushChat)
                }
            }
        }
        let served = sessions.values.filter { $0.servedLink != nil }
        let macIDs = Set(MacCatchUps.macsToCatchUp(served: served.map(\.macID)))
        for session in served where macIDs.contains(session.macID) {
            catchUps.run(session.macID) { [weak self, weak session] in
                guard let self, let session else { return }
                await self.catchUp(session, wake: wake)
            }
        }
    }

    /// One `catch-up` round for `session`: the tree it answers is applied as a list would
    /// be; a Mac without the service, a cut tree or one the phone cannot merge lists as today.
    func catchUp(_ session: MacSession, wake: CatchUpWake = .foreground) async {
        let macID = session.macID
        if catchUps.lacksService(macID) {
            await session.workspaces.refresh()
            return
        }
        // A line still setting up lists on its own; nothing to catch up yet.
        guard let start = await session.workspaces.catchUpStart() else { return }
        let phone = catchUps.cursors(for: macID)
        let knownJSON = start.known.flatMap { known in
            (try? JSONSerialization.data(withJSONObject: known.params)).map { String(decoding: $0, as: UTF8.self) }
        }
        let ask = CatchUpAsk(
            onScreenChat: nil,
            knownJson: knownJSON,
            capabilities: WorkspaceSync.clientCapabilities,
            chats: session.acpmux.catchUpChats().map {
                CatchUpChatAsk(sessionId: $0.sessionID, lastSeq: UInt64(clamping: max(0, $0.lastSeq)))
            },
            budgetBytes: 0,
            // No phone list sends its window yet (the paged Workspaces list does, later).
            windowJson: nil,
            hostCapabilities: Array(store.macCapabilities[macID] ?? []))
        let round = await MacCatchUps.round(phone, macID: macID, ask: ask, wake: wake) { [weak self] args in
            guard let self else { return .closed(code: "cancelled", reason: "the app let go of the Mac") }
            return await self.catchUpAttempt(session, args: args)
        }
        let reply: Data
        switch round {
        case .reply(let bytes):
            reply = bytes
        case .listAsToday:
            catchUps.markWithoutService(macID)
            await session.workspaces.refresh()
            return
        case .failed:
            // The Mac did not answer: what the relay holds of it, when that is on.
            if case .background(let pushChat) = wake { _ = await relayCatchUp(session, pushChat: pushChat) }
            return
        }
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let answer: CatchUpAnswer
        do {
            answer = try phone.apply(reply: reply, now: now)
        } catch {
            log.error("catch-up reply: \(String(describing: error), privacy: .public)")
            await session.workspaces.refresh()
            return
        }
        catchUps.keep(macID)
        for cut in answer.cut {
            log.info("catch-up: \(macID, privacy: .public) cut \(cut.name, privacy: .public): \(cut.reason, privacy: .public)")
        }
        // The chat list and chat pages go into the hub as its watch and attaches would put
        // them; a chat already attached on this link keeps its own (`AcpmuxHub+CatchUp.swift`).
        await session.acpmux.applyCatchUp(chatListJSON: answer.chatListJson, chats: answer.chats, cut: answer.cut)
        switch answer.tree {
        case .whole?, .unchanged?:
            let data = Data((answer.workspacesJson ?? "{}").utf8)
            let applied = await session.workspaces.applyCatchUp(
                data, unchanged: answer.tree == .unchanged, coveredThrough: start.coveredThrough, line: start.line)
            if !applied { await session.workspaces.refresh() }
        case .delta?, nil:
            await session.workspaces.refresh()
        }
    }

    /// One `catch-up` open with `args` on the Mac's link, and how it ended.
    private func catchUpAttempt(_ session: MacSession, args: String) async -> CatchUpOutcome {
        do {
            let link = try await pairedLink(session)
            let channel = try await link.openChannel(service: catchUpService(), argsJSON: args)
            return .reply(bytes: try await MacCatchUps.readReply(channel))
        } catch let error as LinkError {
            return .closed(code: error.code, reason: error.message)
        } catch {
            return .closed(code: "error", reason: String(describing: error))
        }
    }

    /// The request's args for the wake.
    static func catchUpArgs(_ phone: PhoneCatchUp, ask: CatchUpAsk, wake: CatchUpWake) -> String {
        switch wake {
        case .foreground:
            return phone.foregroundRequest(ask: ask)
        case .background(let pushChat):
            return phone.backgroundRequest(ask: ask, pushChat: pushChat)
        }
    }
}

/// What woke a catch-up: the app coming forward, or a push / refresh in the background.
enum CatchUpWake: Equatable, Sendable {
    case foreground
    case background(pushChat: String?)
}
#endif
