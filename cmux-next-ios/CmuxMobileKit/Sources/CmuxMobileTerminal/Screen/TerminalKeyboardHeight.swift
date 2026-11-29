#if os(iOS)
import SwiftUI
import UIKit

/// The software keyboard's height over the bottom of the screen (0: down), for views that lay
/// out against the composer without the keyboard safe area (TabsKit ignores it for its pages).
@MainActor
@Observable
public final class TerminalKeyboardHeight {
    public static let shared = TerminalKeyboardHeight()

    public private(set) var height: CGFloat = 0
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { TerminalKeyboardHeight.shared.update(end) }
        })
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { TerminalKeyboardHeight.shared.update(nil) }
        })
    }

    private func update(_ end: CGRect?) {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first?.bounds
            ?? CGRect(x: 0, y: 0, width: 0, height: 0)
        let next = end.map { max(0, screen.maxY - $0.minY) } ?? 0
        if next != height { height = next }
    }
}
#endif
