#if os(iOS) && DEBUG
import UIKit

/// DEBUG only. `-cmux-mobile-terminal-text-probe`: the rows the terminal page shows, as text, on an
/// accessibility element `debug.terminal.screenText` (its label and its value), so a script outside the
/// app can read what the phone drew (pair-e2e's terminal leg, `scripts/ci/cmux_next_pair_e2e.py`: a line
/// typed on the phone must come back from the Mac onto the phone's screen).
///
/// The text is the surface's active area (`TerminalSurfaceView.activeAreaText`: the rows on screen, the
/// alternate screen in a full-screen app), read after a presented frame. Reading takes the surface's
/// lock, so it is never done per frame: `drawn()` only arms one read `interval` later, and frames
/// presented in between ride that read. Without the flag no probe exists (`make` returns nil), and the
/// page's present path pays one nil check; Release builds have none of this.
@MainActor
final class TerminalTextProbe {
    static let flag = "-cmux-mobile-terminal-text-probe"
    static let identifier = "debug.terminal.screenText"
    /// The longest a presented frame waits to be read.
    static let interval: Duration = .milliseconds(200)

    static func isRequested(_ arguments: [String] = CommandLine.arguments) -> Bool { arguments.contains(flag) }

    /// The probe when the launch asked for one, else nil.
    static func make(host: UIView, arguments: [String] = CommandLine.arguments, read: @escaping @MainActor () -> String?) -> TerminalTextProbe? {
        isRequested(arguments) ? TerminalTextProbe(host: host, read: read) : nil
    }

    let element = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    /// Reads of the surface so far (the tests' count of the throttle).
    private(set) var reads = 0
    private let read: @MainActor () -> String?
    private weak var host: UIView?
    private var pending: Task<Void, Never>?

    init(host: UIView, read: @escaping @MainActor () -> String?) {
        self.host = host
        self.read = read
        element.isUserInteractionEnabled = false
        element.alpha = 0.02
        element.isAccessibilityElement = true
        element.accessibilityIdentifier = Self.identifier
        element.accessibilityLabel = ""
        host.addSubview(element)
    }

    isolated deinit {
        pending?.cancel()
        element.removeFromSuperview()
    }

    /// A frame was presented: read the rows once, `interval` from the first frame not read yet.
    func drawn() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.refresh()
        }
    }

    /// Reads the rows now.
    func refresh() {
        reads += 1
        let text = Self.shown(read() ?? "")
        guard text != element.accessibilityLabel else { return }
        element.accessibilityLabel = text
        element.accessibilityValue = text
    }

    /// The rows as the element carries them: no spaces at a row's end, no blank rows after the last one
    /// with text (an accessibility read of a mostly empty screen stays small).
    nonisolated static func shown(_ text: String) -> String {
        var rows = text.split(separator: "\n", omittingEmptySubsequences: false).map { row -> Substring in
            var row = row
            while row.last == " " { row.removeLast() }
            return row
        }
        while rows.last?.isEmpty == true { rows.removeLast() }
        return rows.joined(separator: "\n")
    }
}
#endif
