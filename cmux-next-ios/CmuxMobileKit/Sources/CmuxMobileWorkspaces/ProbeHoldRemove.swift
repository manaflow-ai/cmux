import CmuxMobileModel
import Foundation
import os
#if os(iOS)
import UIKit
#endif

/// PROBE (scratch, not for merge): each list's menu ask and every row opened, logged; with `CMUX_PROBE_REMOVE_HELD=1`
/// the held row's workspace is removed 0.25 s after the ask, as a live update from its Mac would.
@MainActor enum ProbeHoldRemove {
    static let log = Logger(subsystem: "dev.cmux.mobile", category: "metal-hold")
    static weak var store: AppStore?

    static func asked(_ id: String, list: String) {
        log.notice("MENU-ASK list=\(list, privacy: .public) id=\(id, privacy: .public) now=\(ProcessInfo.processInfo.systemUptime, privacy: .public)")
        guard ProcessInfo.processInfo.environment["CMUX_PROBE_REMOVE_HELD"] == "1", id.hasPrefix("ws.") else { return }
        let workspaceID = String(id.dropFirst(3))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard let store, let held = store.workspace(id: workspaceID) else {
                log.notice("PROBE-REMOVED none id=\(workspaceID, privacy: .public)")
                return
            }
            let next = store.workspaces.filter { $0.macID == held.macID && $0.id != workspaceID }
                .sorted { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
            store.replaceWorkspaces(macID: held.macID, with: next)
            log.notice("PROBE-REMOVED id=\(workspaceID, privacy: .public) gone=\(store.workspace(id: workspaceID) == nil, privacy: .public)")
        }
    }

    static func opened(_ id: String) {
        log.notice("ROW-OPEN id=\(id, privacy: .public) now=\(ProcessInfo.processInfo.systemUptime, privacy: .public)")
    }
}

#if os(iOS)
/// PROBE (scratch): every touch on the window, down and up, with the system's touch time and the time it reached the
/// app; at each touch-down every gesture recognizer from the touched view up is watched, its state changes logged.
@MainActor final class ProbeTouchLog: UIGestureRecognizer {
    static var installed = false
    private var watched = Set<ObjectIdentifier>()

    static func install() {
        guard !installed else { return }
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
        guard let window else {
            DispatchQueue.main.async { install() }
            return
        }
        installed = true
        window.addGestureRecognizer(ProbeTouchLog())
    }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        note("TOUCH-DOWN", touches)
        var view = touches.first?.view
        while let current = view {
            for recognizer in current.gestureRecognizers ?? [] where recognizer !== self {
                guard watched.insert(ObjectIdentifier(recognizer)).inserted else { continue }
                recognizer.addTarget(self, action: #selector(changed(_:)))
            }
            view = current.superview
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        note("TOUCH-UP", touches)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        note("TOUCH-CANCEL", touches)
        state = .failed
    }

    private func note(_ what: String, _ touches: Set<UITouch>) {
        let at = touches.first?.timestamp ?? 0
        let now = ProcessInfo.processInfo.systemUptime
        ProbeHoldRemove.log.notice("\(what, privacy: .public) touch=\(at, privacy: .public) now=\(now, privacy: .public) view=\(String(describing: type(of: touches.first?.view ?? UIView())), privacy: .public)")
    }

    @objc private func changed(_ recognizer: UIGestureRecognizer) {
        let now = ProcessInfo.processInfo.systemUptime
        ProbeHoldRemove.log.notice("GR \(String(describing: type(of: recognizer)), privacy: .public) on=\(String(describing: type(of: recognizer.view ?? UIView())), privacy: .public) state=\(recognizer.state.rawValue, privacy: .public) now=\(now, privacy: .public)")
    }
}
#endif
