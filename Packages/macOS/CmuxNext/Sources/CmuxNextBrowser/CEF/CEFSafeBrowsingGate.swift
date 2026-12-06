import Foundation
import os

/// Chromium's side of Safe Browsing: every main-frame and subframe request of
/// a tab to a web address waits in the shim (SAFE_BROWSING_CHECK) until this
/// answers it, once: a verdict from `SafeBrowsingService`'s cache goes back
/// in the same turn; a lookup answers when the server does (at most the
/// service's timeout, then the page loads). A refused main frame ends with a
/// load error, which the tab shows as the Safe Browsing warning
/// (`SafeBrowsingWarning`).
@MainActor
final class CEFSafeBrowsingGate {
    /// The shim's answer (`cmux_shim_safe_browsing_answer`); tests pass a fake.
    var answer: (_ token: Int32, _ refuse: Bool) -> Void
    /// Turns the shim's hold on or off (`cmux_shim_safe_browsing_set_enabled`).
    var setHolding: (Bool) -> Void
    let service: SafeBrowsingService
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cef.safe-browsing")

    init(service: SafeBrowsingService, answer: @escaping (Int32, Bool) -> Void = { _, _ in },
         setHolding: @escaping (Bool) -> Void = { _ in }) {
        self.service = service
        self.answer = answer
        self.setHolding = setHolding
    }

    /// The shim holds requests only while lookups can run.
    func sync() {
        setHolding(service.isActive)
    }

    func check(token: Int32, mainFrame: Bool, url: String) {
        guard let address = URL(string: url) else { return answer(token, false) }
        if let now = service.immediateVerdict(address, isMainFrame: mainFrame) {
            return finish(token, now, mainFrame: mainFrame)
        }
        // task-owner: one lookup per held request; it always answers (the service's timeout bounds it).
        Task { [weak self] in
            guard let self else { return }
            finish(token, await service.verdict(address, isMainFrame: mainFrame), mainFrame: mainFrame)
        }
    }

    private func finish(_ token: Int32, _ verdict: SafeBrowsingService.Verdict, mainFrame: Bool) {
        switch verdict {
        case .safe:
            answer(token, false)
        case .unsafe(let threat):
            answer(token, true)
            logger.notice("refused a \(mainFrame ? "page" : "frame", privacy: .public): \(threat.rawValue, privacy: .public)")
        }
    }
}

extension CEFRuntime {
    /// Safe Browsing for Chromium tabs: one gate, on the shim this runtime loaded.
    var safeBrowsing: CEFSafeBrowsingGate { CEFSafeBrowsingGate.shared }
}

extension CEFSafeBrowsingGate {
    // lint:allow singleton - CefInitialize runs once per process, so CEFRuntime.shared is process-wide and so is its gate
    static let shared = CEFSafeBrowsingGate(
        service: .shared,
        answer: { token, refuse in _ = CEFRuntime.shared.shim?.safeBrowsingAnswer(token, refuse ? 1 : 0) },
        setHolding: { on in CEFRuntime.shared.shim?.safeBrowsingSetEnabled(on ? 1 : 0) }
    )
}
