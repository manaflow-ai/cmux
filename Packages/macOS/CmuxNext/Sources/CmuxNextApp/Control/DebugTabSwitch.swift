import AppKit
import CmuxNextControl
import CmuxNextDesign
import CmuxNextSettings
import os

/// `debug.tab_switch`: the app's own time per tab switch (`SwitchFrameTimer`), apart from the socket
/// reply, which also waits for the daemon's confirm: intent (`PaneController.select`) to shown
/// selection (`applySelection`) to the Core Animation commit (cx-8w027.25, scripts/cmux-next/perf-gate.py).
/// Every switch is also an `OSSignposter` interval (subsystem `com.cmuxterm.app.next`, category
/// `tab-switch`, name `switch`) with one event per stage, for Instruments, recording or not.
@MainActor
enum DebugTabSwitch {
    static let timer = SwitchFrameTimer(owner: "debug.tab_switch")
    private static let signposter = OSSignposter(subsystem: "com.cmuxterm.app.next", category: "tab-switch")
    private static var intervals: [ObjectIdentifier: (id: OSSignpostID, state: OSSignpostIntervalState)] = [:]
    /// The timestamp of the key whose binding runs now (a synthetic key never becomes `NSApp.currentEvent`).
    private static var input: TimeInterval?
    /// Panes whose switch went cold (`cold(_:)`): it ends when `showSelected` swaps the new content in
    /// (`contentShown`), not at the selection's commit, which still draws the old tab (cmux#24569).
    private static var awaitingContent: Set<ObjectIdentifier> = []
    static var isRecording: Bool { timer.isRecording }

    /// Runs `body` with `input` (an `NSEvent.timestamp`) as the start of any switch it begins.
    static func handling(input timestamp: TimeInterval, _ body: () -> Void) {
        let previous = input
        input = timestamp
        defer { input = previous }
        body()
    }

    static func began(_ owner: AnyObject) {
        let key = ObjectIdentifier(owner)
        awaitingContent.remove(key) // a newer intent: the earlier cold switch never showed its content
        if signposter.isEnabled {
            if let open = intervals.removeValue(forKey: key) { signposter.endInterval("switch", open.state, "superseded") }
            let id = signposter.makeSignpostID()
            intervals[key] = (id, signposter.beginInterval("switch", id: id))
        }
        guard timer.isRecording else { return }
        // A key binding or click being handled now: its age is the input stage.
        let event = NSApp.currentEvent
        let click = event.flatMap { [.leftMouseDown, .leftMouseUp].contains($0.type) ? $0.timestamp : nil }
        timer.began(key, inputTimestamp: input ?? click)
    }

    /// The switch of `owner` reached `stage`.
    static func mark(_ owner: AnyObject, _ stage: StaticString) {
        if let open = intervals[ObjectIdentifier(owner)] {
            signposter.emitEvent(stage, id: open.id)
        }
        if timer.isRecording { timer.mark(ObjectIdentifier(owner), "\(stage)") }
    }

    static func kind(_ owner: AnyObject, _ kind: String) {
        if timer.isRecording { timer.setKind(ObjectIdentifier(owner), kind) }
    }

    /// The switch of `owner` shows content that is not alive yet: the old tab stays drawn until `showSelected`
    /// makes the new one, and the switch is timed to that frame, filed under the kind it then shows with `cold_ms`.
    static func cold(_ owner: AnyObject) {
        kind(owner, "cold") // the kind until its content is known (none came: it stays `cold`)
        if timer.isRecording { awaitingContent.insert(ObjectIdentifier(owner)) }
    }

    /// `owner`'s selection is applied: a warm switch is shown now; a cold one only marks `held` (its old tab's commit).
    static func applied(_ owner: AnyObject, in window: NSWindow?) {
        if awaitingContent.contains(ObjectIdentifier(owner)) { mark(owner, "held"); return }
        shown(owner, in: window)
    }

    /// `owner` showed its selected content (`showSelected`): a cold switch it began ends here.
    static func contentShown(_ owner: AnyObject, in window: NSWindow?) {
        guard awaitingContent.remove(ObjectIdentifier(owner)) != nil else { return }
        shown(owner, in: window, extra: ["cold": 1])
    }

    static func shown(_ owner: AnyObject, in window: NSWindow?, extra: [String: Double] = [:]) {
        if let open = intervals.removeValue(forKey: ObjectIdentifier(owner)) { signposter.endInterval("switch", open.state) }
        timer.shown(ObjectIdentifier(owner), in: window, extra: extra)
    }

    /// `owner` (a pane) goes away: a switch it began and never showed ends here.
    static func forget(_ owner: AnyObject) {
        awaitingContent.remove(ObjectIdentifier(owner))
        if let open = intervals.removeValue(forKey: ObjectIdentifier(owner)) { signposter.endInterval("switch", open.state, "gone") }
    }

    /// A window record write requested at `requested` (`CACurrentMediaTime`) was stored by the daemon.
    static func confirmed(requestedAt requested: CFTimeInterval) {
        timer.confirmed(requestedAt: requested)
    }
}

extension SwitchFrameTimer {
    /// A debug socket method over this timer (`debug.tab_switch`, `debug.new_workspace`): `action`
    /// `start` or `stop` (else a read), then whether it records and its samples under `key`, each
    /// with its content `kind` when one was set, and `confirms_ms` (the daemon's asynchronous confirms).
    /// `key_changes: true` at `start`: the rows of the `stop` answer have their key window changes (`SwitchKeyChanges`) from the recording's `BenchSpans`.
    func handle(_ params: [String: JSONValue], key: String) -> JSONValue {
        let action = params["action"]?.stringValue
        if action == "start" { start(); if params["key_changes"]?.boolValue == true { placeRows(); BenchSpans.begin() } }
        if action == "stop" { if placesRows { count(SwitchKeyChanges(spans: BenchSpans.end().map { (name: $0.name, start: $0.start) }, capacity: BenchSpans.capacity)) }; stop() }
        let rows = samples.enumerated().map { index, values -> JSONValue in
            var row = values.mapValues { JSONValue.number($0) }
            if index < kinds.count, kinds[index] != "unknown" { row["kind"] = .string(kinds[index]) }
            return .object(row)
        }
        return ["recording": .bool(isRecording), key: .array(rows), "confirms_ms": .array(confirms.map { .number($0) })]
    }
}
