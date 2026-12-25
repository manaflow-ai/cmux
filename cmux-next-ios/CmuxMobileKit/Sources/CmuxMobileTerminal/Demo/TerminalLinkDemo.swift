#if os(iOS) && DEBUG
import UIKit

/// DEBUG only. `-CmuxMobileLinkDemo SCENARIO` runs the mock shell's `links` command, selects
/// one fixture's text the way a person would (a fragment, a whole URL, a row) and opens the
/// selection's edit menu, so a UI test or a screenshot shows what the menu offers there. With
/// `-CmuxMobileLinkDemoPress` it selects nothing and only says where the fixture's cell is,
/// for a UI test's real long press. A window element (`terminal.linkdemo.probe`) carries
/// `ready SCENARIO link=URL|none point=X,Y`, then ` copied=TEXT` once the app copies
/// something (a UI test runner cannot read the app's pasteboard), and ` opened=URL` once the
/// menu's Open Link or a tap opens one.
@MainActor
enum TerminalLinkDemo {
    /// A fixture row (found by `row`), then `text` on it (or `columns` of the row `below`
    /// rows under it, for the rows a long link continues on).
    struct Scenario {
        var row: String
        var text: String?
        var below = 0
        var columns: ClosedRange<Int>?
        /// The text's characters to select, inside `text` (nil: all of it).
        var part: ClosedRange<Int>?
    }

    static let scenarios: [String: Scenario] = [
        "plain-fragment": Scenario(row: "1 plain", text: "docs"),
        "plain-whole": Scenario(row: "1 plain", text: "https://cmux.com/docs/ios"),
        "plain-row": Scenario(row: "1 plain", text: "1 plain   https://cmux.com/docs/ios (docs)"),
        "wrapped-tail": Scenario(row: "2 wrapped", below: 1, columns: 2...7),
        "wrapped-head": Scenario(row: "2 wrapped", text: "github"),
        "broken-tail": Scenario(row: "3 broken", below: 1, columns: 3...7),
        "osc8-word": Scenario(row: "4 osc8", text: "blog"),
        "osc8-whole": Scenario(row: "4 osc8", text: "cmux blog: terminal links"),
        "localhost": Scenario(row: "5 local", text: "5173"),
        "file": Scenario(row: "6 file", text: "App.swift"),
        "punct": Scenario(row: "7 punct", text: "blog"),
        "prose": Scenario(row: "8 prose", text: "nothing to open here"),
        "two-links": Scenario(row: "9 two", text: "https://a.test and https://b.test"),
        // A path Codex wrapped after a `/` short of the edge: its first row's home folder,
        // and its file's name on the last row.
        "codex-head": Scenario(row: "10 codex", text: "Users"),
        "codex-tail": Scenario(row: "proof.html", text: "proof.html", part: 0...4),
        // T124: a path under the Mac's home folder, and a press on the blank end of the row
        // above one (a finger's touch reads a little high).
        "home-path": Scenario(row: "11 home", text: "reports"),
        "home-near": Scenario(row: "12 near", columns: 32...32),
    ]

    static func start(on page: TerminalViewController) {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-CmuxMobileLinkDemo"), flag + 1 < arguments.count,
              !started.contains(ObjectIdentifier(page)) else { return }
        started.insert(ObjectIdentifier(page))
        let name = arguments[flag + 1]
        let pressOnly = arguments.contains("-CmuxMobileLinkDemoPress")
        Probe.install(in: page.view.window)
        Task { @MainActor [weak page] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let page else { return }
            page.model.session.send(Data("links\r".utf8))
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(250))
                if find("9 two", in: page) != nil { break }
            }
            try? await Task.sleep(for: .milliseconds(600))
            run(name, on: page, pressOnly: pressOnly)
        }
    }

    private static var started = Set<ObjectIdentifier>()

    /// The document row whose text contains `needle`, and the column it starts at.
    private static func find(_ needle: String, in page: TerminalViewController) -> (row: Int, column: Int)? {
        let selection = page.selection
        for row in selection.documentRows().reversed() {
            guard let text = selection.rowText(row), let range = text.range(of: needle) else { continue }
            return (row, text.distance(from: text.startIndex, to: range.lowerBound))
        }
        return nil
    }

    private static func run(_ name: String, on page: TerminalViewController, pressOnly: Bool) {
        guard let scenario = scenarios[name], let anchor = find(scenario.row, in: page) else {
            Probe.value = "missing \(name)"
            return
        }
        let start: TerminalCellPoint, end: TerminalCellPoint
        if let columns = scenario.columns {
            start = TerminalCellPoint(row: anchor.row + scenario.below, column: columns.lowerBound)
            end = TerminalCellPoint(row: anchor.row + scenario.below, column: columns.upperBound)
        } else if let text = scenario.text, let hit = page.selection.rowText(anchor.row)?.range(of: text) {
            let line = page.selection.rowText(anchor.row) ?? ""
            let first = line.distance(from: line.startIndex, to: hit.lowerBound)
            let part = scenario.part ?? 0...(text.count - 1)
            start = TerminalCellPoint(row: anchor.row, column: first + part.lowerBound)
            end = TerminalCellPoint(row: anchor.row, column: first + part.upperBound)
        } else {
            Probe.value = "missing text \(name)"
            return
        }
        // Open Link still opens; the probe also says what it opened.
        let open = page.selection.openLink
        page.selection.openLink = { url, action in
            Probe.opened = url.absoluteString
            open?(url, action)
        }
        let rect = page.selection.debugWindowRect(of: start)
        let point = "point=\(Int(rect.midX)),\(Int(rect.midY))"
        if pressOnly {
            Probe.value = "ready \(name) \(point)"
            return
        }
        page.selection.debugSelect(TerminalTextSelection(anchor: start, head: end))
        let link = page.selection.debugMenuLink?.absoluteString ?? "none"
        Probe.value = "ready \(name) link=\(link) \(point)"
    }

    /// The window element UI tests read.
    final class Probe: UIView {
        static var value = "waiting"
        /// The text the app last put on the pasteboard while the demo ran.
        static var copied: String?
        /// The link the menu's Open Link or a tap last opened.
        static var opened: String?
        private static var observer: NSObjectProtocol?

        static func install(in window: UIWindow?) {
            guard let window, !window.subviews.contains(where: { $0 is Probe }) else { return }
            let probe = Probe(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            probe.isAccessibilityElement = true
            probe.accessibilityIdentifier = "terminal.linkdemo.probe"
            probe.accessibilityLabel = "Link demo probe"
            probe.accessibilityTraits = .staticText
            probe.isUserInteractionEnabled = false
            window.addSubview(probe)
            observer = observer ?? NotificationCenter.default.addObserver(
                forName: UIPasteboard.changedNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { copied = UIPasteboard.general.string }
            }
        }

        override var accessibilityValue: String? {
            get { Self.value + (Self.opened.map { " opened=\($0)" } ?? "") + (Self.copied.map { " copied=\($0)" } ?? "") }
            set {}
        }
    }
}
#endif
