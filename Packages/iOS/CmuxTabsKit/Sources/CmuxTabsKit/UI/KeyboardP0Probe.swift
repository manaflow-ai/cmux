#if os(iOS) && DEBUG
import OSLog
import QuartzCore
import SwiftUI
import UIKit

private let keyboardP0Log = Logger(subsystem: "dev.cmux.mobile", category: "kbd-p0")

/// DEBUG only, with `-cmux-kbd-p0-probe` (TerminalKeyboardP0UITests): what decides whether a tap
/// on a page can raise the keyboard, as one accessibility label, `kbd.p0.probe`, and one log line
/// per change. The strip's flags that turn every page's input off (`chrome.swiping`, `menuOpen`,
/// `editing`, the zoom's `pageInteractive`), each live page's `isInteractive` as TabsKit hands it
/// out, the first responder and the first of its superviews that takes no touches, the view a tap
/// at the page's middle reaches, whether the keyboard is up, and the last characters a mock
/// terminal received from typing (`typedNotification`). Nothing runs without the argument.
@MainActor
@Observable
final class KeyboardP0Probe {
    static let shared: KeyboardP0Probe? = ProcessInfo.processInfo.arguments.contains("-cmux-kbd-p0-probe") ? KeyboardP0Probe() : nil
    /// Posted with `userInfo["text"]`: bytes a mock terminal session received from the keyboard.
    static let typedNotification = Notification.Name("cmux.kbdP0.typed")

    private(set) var text = "{}"
    @ObservationIgnored private var flags = "-"
    @ObservationIgnored private var typed = ""
    @ObservationIgnored private var keyboardUp = false
    @ObservationIgnored private var history: [String] = []
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var lastState = ""
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var timer: Timer?

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.shared?.keyboard(true) }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.shared?.keyboard(false) }
        })
        observers.append(center.addObserver(forName: Self.typedNotification, object: nil, queue: .main) { note in
            let text = note.userInfo?["text"] as? String ?? ""
            MainActor.assumeIsolated { Self.shared?.received(text) }
        })
        // The responder and the tap target change with no TabsKit state change: read them 4 times a second.
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { Self.shared?.refresh() }
        }
    }

    /// TabsKit's flags and pages (`TabsScreen.keyboardP0Flags`), on each change.
    func set(flags: String) {
        guard flags != self.flags else { return }
        self.flags = flags
        refresh()
    }

    private func keyboard(_ up: Bool) {
        keyboardUp = up
        refresh()
    }

    private func received(_ text: String) {
        typed = String((typed + text).suffix(48))
        refresh()
    }

    private func refresh() {
        let responder = Self.firstResponder()
        let blocked = responder.flatMap { ($0 as? UIView).flatMap(Self.firstBlockedAncestor) } ?? "-"
        let state = "\(flags) kb=\(keyboardUp ? 1 : 0) fr=\(responder.map { Self.name(of: $0) } ?? "-") frBlocked=\(blocked) hit=\(Self.tapTarget())"
        if state != lastState {
            lastState = state
            seq += 1
            let line = "#\(seq) t=\(String(format: "%.3f", CACurrentMediaTime())) \(state)"
            history.append(line)
            if history.count > 24 { history.removeFirst(history.count - 24) }
            keyboardP0Log.notice("kbd-p0 \(line, privacy: .public)")
        }
        let json: [String: Any] = ["seq": seq, "state": state, "typed": typed, "history": history]
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
           let string = String(data: data, encoding: .utf8), string != text {
            text = string
        }
    }

    private static func firstResponder() -> UIResponder? {
        KeyboardP0Responder.found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.cmuxKeyboardP0Find(_:)), to: nil, from: nil, for: nil)
        return KeyboardP0Responder.found
    }

    private static func name(of responder: UIResponder) -> String {
        let kind = String(describing: Swift.type(of: responder))
        guard let view = responder as? UIView, let id = view.accessibilityIdentifier, !id.isEmpty else { return kind }
        return "\(kind)(\(id))"
    }

    /// The first view from `view` up that takes no touches (UIKit resigns a first responder in it).
    private static func firstBlockedAncestor(_ view: UIView) -> String? {
        var current: UIView? = view
        while let v = current {
            if !v.isUserInteractionEnabled { return String(describing: type(of: v)) }
            current = v.superview
        }
        return nil
    }

    /// The view a tap on the page (35% down, where TerminalKeyboardP0UITests taps) reaches.
    private static func tapTarget() -> String {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { return "-" }
        let point = CGPoint(x: window.bounds.midX, y: window.bounds.height * 0.35)
        return window.hitTest(point, with: nil).map { String(describing: type(of: $0)) } ?? "-"
    }
}

/// The first responder, found by an action sent to nil (UIKit has no public getter).
@MainActor
private enum KeyboardP0Responder {
    static weak var found: UIResponder?
}

extension UIResponder {
    @objc fileprivate func cmuxKeyboardP0Find(_ sender: Any?) {
        KeyboardP0Responder.found = self
    }
}

/// The probe's label (invisible, for UI tests).
struct KeyboardP0ProbeLabel: View {
    var body: some View {
        if let probe = KeyboardP0Probe.shared {
            Text(probe.text)
                .lineLimit(1)
                .frame(width: 4, height: 4)
                .clipped()
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityIdentifier("kbd.p0.probe")
                .accessibilityLabel(probe.text)
        }
    }
}
#endif
