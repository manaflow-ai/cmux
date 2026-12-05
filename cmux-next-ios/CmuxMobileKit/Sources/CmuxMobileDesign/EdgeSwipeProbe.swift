// DEBUG and Demo builds only: never compiled into Production.
#if os(iOS) && DEBUG
import UIKit

/// DEBUG (`-cmux-edge-probe`): what a drag on a workspace page did, read by
/// WorkspaceEdgeBackSwipeUITests as one accessibility element in the window (`edge.probe`):
/// how many sideways wheel events the streamed browser sent its Mac, how many touches the
/// streamed simulator sent, how far a full-screen terminal app is panned sideways, and how many
/// back swipes began. Each read is a snapshot the test compares before and after a drag.
@MainActor
public enum EdgeSwipeProbe {
    public static let enabled = CommandLine.arguments.contains("-cmux-edge-probe")

    private static var counts: [String: Int] = [:]
    private static var values: [String: String] = [:]

    /// One more of `name` (a wheel event with sideways travel, a simulator touch down).
    public static func count(_ name: String) {
        guard enabled else { return }
        counts[name, default: 0] += 1
        refresh()
    }

    /// The latest `value` of `name` (a terminal app's sideways pan).
    public static func set(_ name: String, _ value: String) {
        guard enabled, values[name] != value else { return }
        values[name] = value
        refresh()
    }

    /// The probe's line: `name=value` pairs, sorted.
    static var line: String {
        let all = counts.mapValues(String.init).merging(values) { _, value in value }
        return all.keys.sorted().map { "\($0)=\(all[$0] ?? "")" }.joined(separator: " ")
    }

    private static func refresh() {
        let window = UIApplication.shared.connectedScenes.lazy
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        install(in: window)
        probe?.accessibilityValue = line
    }

    private static weak var probe: UIView?

    /// Counts the back swipes `recognizer` begins (`popBegan`), once per recognizer.
    public static func watch(_ recognizer: UIGestureRecognizer) {
        guard enabled, !watched.contains(where: { $0 === recognizer }) else { return }
        watched.append(recognizer)
        recognizer.addTarget(PopWatcher.shared, action: #selector(PopWatcher.changed(_:)))
    }

    private static var watched: [UIGestureRecognizer] = []

    @MainActor
    private final class PopWatcher: NSObject {
        static let shared = PopWatcher()
        @objc func changed(_ recognizer: UIGestureRecognizer) {
            if recognizer.state == .began { EdgeSwipeProbe.count("popBegan") }
        }
    }

    /// The probe in `window` (once).
    public static func install(in window: UIWindow?) {
        guard enabled, let window else { return }
        if let probe, probe.window === window { return }
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "edge.probe"
        view.accessibilityLabel = "Edge probe"
        view.accessibilityTraits = .staticText
        view.accessibilityValue = line
        view.isUserInteractionEnabled = false
        window.addSubview(view)
        probe = view
    }
}
#endif
