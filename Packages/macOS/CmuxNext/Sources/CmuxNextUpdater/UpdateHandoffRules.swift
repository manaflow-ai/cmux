#if canImport(CCmuxUpdateHandoffFFI)
internal import CCmuxUpdateHandoffFFI
#endif
import Foundation

/// The make-before-break update relaunch's rules in Rust (RFD 0082 path 1; cmux-tui/crates/cmux-update-handoff-core,
/// `cmux_update_handoff.h`, src/ops.rs): whether a relaunch tries the hand-off, when the new copy is ready, and each
/// copy's state machine, and when the new copy's windows take the old ones' place (every visible pane drew). Swift reads the clock, posts the notes and moves the windows (``UpdateBesideHandoff``,
/// ``UpdateHandoffArrival``). Until the pinned app FFI release carries the header, the mirror below answers, and
/// `tests` hold it to the Rust crate's cases.
nonisolated enum UpdateHandoffRules {
    /// The argument the old copy opens the installed build with: `--cmux-handoff-from <old pid>`.
    static let argument = "--cmux-handoff-from"
    /// The old copy falls back to the plain relaunch when the new one is not ready within this.
    static let readyDeadline: Duration = .milliseconds(10_000)
    /// The old copy leaves once the new one says its windows are on screen, or after this: past ``drawnCap``, so the
    /// old windows never leave while the new ones still wait for a pane's first frame.
    static let shownDeadline: Duration = .milliseconds(5_500)
    /// The new copy says `shown` once every visible pane drew a frame (``drawn(_:elapsed:)``), or after this.
    static let drawnCap: Duration = .milliseconds(5_000)
    /// The new copy exits when the old one says nothing for this long.
    static let newGiveUp: Duration = .milliseconds(15_000)

    struct PlanInput: Equatable {
        var disabled = false, hasBundle = true, sparkleStaged = false, unsavedDocuments = false, automatic = false
    }

    struct Plan: Equatable {
        var beside: Bool
        var reason: String
    }

    enum RestorePhase: String { case restoring, waitingLaunch = "waiting_launch", restored, gaveUp = "gave_up" }

    enum OldState: String { case waitingReady = "waiting_ready", waitingShown = "waiting_shown", quitting, fellBack = "fell_back" }
    enum OldEvent: String { case ready, shown, newExited = "new_exited", tick }
    enum OldAction: Equatable { case wait, postLeaving, hideAndQuit, fallBack(String) }

    enum NewState: String { case restoring, readySent = "ready_sent", shown, owner, gone }
    enum NewEvent: String { case ready, leaving, abort, oldExited = "old_exited", tick }
    enum NewAction: Equatable { case wait, postReady, show, claim, showAndClaim, exit(String) }

    /// One visible pane of the new copy's shown windows: drawn once it shows a still of its last frame or its live content.
    struct PaneFact: Equatable {
        var name: String
        var still = false
        var painted = false
    }

    enum Drawn: Equatable {
        case wait, show
        /// ``drawnCap`` passed with these panes still empty.
        case showOnTimeout([String])
    }

    /// Whether the new copy says `shown` now (`new.drawn`): once every visible pane drew, live or a still, at most
    /// ``drawnCap`` after its windows came up see-through.
    static func drawn(_ panes: [PaneFact], elapsed: Duration) -> Drawn {
        #if canImport(CCmuxUpdateHandoffFFI)
        let request: [String: Any] = ["panes": panes.map { ["name": $0.name, "still": $0.still, "painted": $0.painted] },
                                      "elapsed_ms": milliseconds(elapsed)]
        // An app FFI release older than the op answers nothing: the mirror decides.
        guard let reply = call("new.drawn", request) as? [String: Any] else { return mirrorDrawn(panes, elapsed: elapsed) }
        switch reply["verdict"] as? String {
        case "wait": return .wait
        case "show": return .show
        default: return .showOnTimeout(reply["pending"] as? [String] ?? [])
        }
        #else
        return mirrorDrawn(panes, elapsed: elapsed)
        #endif
    }

    private static func mirrorDrawn(_ panes: [PaneFact], elapsed: Duration) -> Drawn {
        let pending = panes.filter { !$0.still && !$0.painted }.map(\.name)
        if pending.isEmpty { return .show }
        return milliseconds(elapsed) >= milliseconds(drawnCap) ? .showOnTimeout(pending) : .wait
    }

    /// Whether this relaunch opens the installed build beside this copy first (`handoff.plan`).
    static func plan(_ input: PlanInput) -> Plan {
        #if canImport(CCmuxUpdateHandoffFFI)
        let request: [String: Any] = ["disabled": input.disabled, "has_bundle": input.hasBundle, "sparkle_staged": input.sparkleStaged,
                                      "unsaved_documents": input.unsavedDocuments, "automatic": input.automatic]
        if let reply = call("handoff.plan", request) as? [String: Any], let beside = reply["beside"] as? Bool {
            return Plan(beside: beside, reason: reply["reason"] as? String ?? "")
        }
        return Plan(beside: false, reason: "no_reply")
        #else
        let reasons: [(Bool, String)] = [(input.disabled, "disabled"), (!input.hasBundle, "no_bundle"), (input.sparkleStaged, "sparkle_staged"),
                                         (input.unsavedDocuments, "unsaved_documents"), (input.automatic, "automatic")]
        if let reason = reasons.first(where: \.0)?.1 { return Plan(beside: false, reason: reason) }
        return Plan(beside: true, reason: "beside")
        #endif
    }

    /// Whether the new copy is ready to take over (`handoff.ready`), and what it still waits on.
    static func ready(daemonLoaded: Bool, restore: RestorePhase, windows: Int) -> (ready: Bool, reason: String) {
        #if canImport(CCmuxUpdateHandoffFFI)
        let request: [String: Any] = ["daemon_loaded": daemonLoaded, "restore": restore.rawValue, "windows": max(0, windows)]
        guard let reply = call("handoff.ready", request) as? [String: Any] else { return (false, "no_reply") }
        return (reply["ready"] as? Bool ?? false, reply["reason"] as? String ?? "")
        #else
        if !daemonLoaded { return (false, "daemon") }
        if restore == .restoring { return (false, "restore") }
        if windows <= 0 { return (false, "windows") }
        return (true, "ready")
        #endif
    }

    /// The old copy's next state and action (`old.next`).
    static func oldNext(_ state: OldState, _ event: OldEvent, elapsed: Duration) -> (OldState, OldAction) {
        #if canImport(CCmuxUpdateHandoffFFI)
        guard let reply = call("old.next", ["state": state.rawValue, "event": event.rawValue, "elapsed_ms": milliseconds(elapsed)]) as? [String: Any],
              let next = (reply["state"] as? String).flatMap(OldState.init(rawValue:)) else { return (.fellBack, .fallBack("no_reply")) }
        switch reply["action"] as? String {
        case "post_leaving": return (next, .postLeaving)
        case "hide_and_quit": return (next, .hideAndQuit)
        case "fall_back": return (next, .fallBack(reply["reason"] as? String ?? ""))
        default: return (next, .wait)
        }
        #else
        let ms = milliseconds(elapsed)
        switch (state, event) {
        case (.waitingReady, .ready): return (.waitingShown, .postLeaving)
        case (.waitingReady, .newExited): return (.fellBack, .fallBack("new_exited"))
        case (.waitingReady, .tick) where ms >= milliseconds(readyDeadline): return (.fellBack, .fallBack("ready_timeout"))
        case (.waitingShown, .shown): return (.quitting, .hideAndQuit)
        case (.waitingShown, .tick) where ms >= milliseconds(shownDeadline): return (.quitting, .hideAndQuit)
        case (.waitingShown, .newExited): return (.fellBack, .fallBack("new_exited"))
        default: return (state, .wait)
        }
        #endif
    }

    /// The new copy's next state and action (`new.next`).
    static func newNext(_ state: NewState, _ event: NewEvent, elapsed: Duration) -> (NewState, NewAction) {
        #if canImport(CCmuxUpdateHandoffFFI)
        guard let reply = call("new.next", ["state": state.rawValue, "event": event.rawValue, "elapsed_ms": milliseconds(elapsed)]) as? [String: Any],
              let next = (reply["state"] as? String).flatMap(NewState.init(rawValue:)) else { return (.gone, .exit("no_reply")) }
        switch reply["action"] as? String {
        case "post_ready": return (next, .postReady)
        case "show": return (next, .show)
        case "claim": return (next, .claim)
        case "show_and_claim": return (next, .showAndClaim)
        case "exit": return (next, .exit(reply["reason"] as? String ?? ""))
        default: return (next, .wait)
        }
        #else
        let ms = milliseconds(elapsed)
        switch (state, event) {
        case (.restoring, .abort), (.readySent, .abort): return (.gone, .exit("abort"))
        case (.restoring, .oldExited), (.readySent, .oldExited): return (.owner, .showAndClaim)
        case (.restoring, .ready): return (.readySent, .postReady)
        case (.restoring, .tick) where ms >= milliseconds(newGiveUp), (.readySent, .tick) where ms >= milliseconds(newGiveUp):
            return (.gone, .exit("old_silent"))
        case (.readySent, .leaving): return (.shown, .show)
        case (.shown, .oldExited): return (.owner, .claim)
        case (.shown, .abort): return (.gone, .exit("quit_refused"))
        default: return (state, .wait)
        }
        #endif
    }

    static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return max(0, seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }

    #if canImport(CCmuxUpdateHandoffFFI)
    /// One op (`cmux_update_handoff_call`) on a JSON object: its reply, or nil when the op refused it.
    private static func call(_ op: String, _ request: [String: Any]) -> Any? {
        guard let json = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxUpdateHandoffBytes(ptr: nil, len: 0)
        let code = op.withCString { op in
            json.withUnsafeBytes { bytes in
                cmux_update_handoff_call(op, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, &out)
            }
        }
        defer { cmux_update_handoff_bytes_free(out) }
        guard code == CMUX_UPDATE_HANDOFF_OK, let pointer = out.ptr else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(bytes: pointer, count: out.len), options: .fragmentsAllowed)
    }
    #endif
}
