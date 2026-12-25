import AppKit
import CmuxNextTestSupport
import Testing

/// Field hang hq#40963 (7d24674eca): 6-16 s in `-[NSISEngine optimize]` from the window's display-cycle
/// `updateConstraintsIfNeeded`. Hypothesis: hidden parked tab content keeps its constraints in the window's one
/// engine, so a single pin change re-optimizes all of them. This times one pass after one change with N parked
/// chrome-like views (about 100 constraints each), hidden in place vs out of the window.
@MainActor @Suite(.closesItsWindows) struct ParkedConstraintEngineCostTests {
    /// A view the size of a browser chrome's constraint set: rows of labels, fields and buttons in stacks.
    static func chrome() -> NSView {
        let root = NSView()
        let column = NSStackView()
        column.orientation = .vertical
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            column.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor),
        ])
        for row in 0..<6 {
            let line = NSStackView(views: [
                NSTextField(labelWithString: "Row \(row) title that is long"),
                NSTextField(string: "https://example.com/\(row)"),
                NSButton(title: "Go", target: nil, action: nil),
                NSButton(title: "More", target: nil, action: nil),
            ])
            line.orientation = .horizontal
            column.addArrangedSubview(line)
        }
        return root
    }

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Average ms of one constraint pass after one pin change, with `parked` hidden views in or out of the window.
    static func pass(parked: Int, inWindow: Bool) -> (ms: Double, constraints: Int) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        window.contentView = root
        let sidebar = NSView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)
        root.addSubview(host)
        let gutter = sidebar.widthAnchor.constraint(equalToConstant: 240)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor), sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor), gutter,
            host.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.topAnchor.constraint(equalTo: root.topAnchor), host.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        var held: [NSView] = []
        for i in 0..<parked {
            let view = chrome()
            view.frame = NSRect(x: 0, y: 0, width: 960, height: 800)
            view.autoresizingMask = i == parked - 1 ? [.width, .height] : []
            held.append(view)
            if inWindow || i == parked - 1 { host.addSubview(view) }
            if i != parked - 1 { view.isHidden = true }
        }
        window.updateConstraintsIfNeeded()
        window.layoutIfNeeded()
        let constraints = countConstraints(root)
        var total = Duration.zero
        for step in 0..<20 {
            gutter.constant = step % 2 == 0 ? 260 : 240
            let start = ContinuousClock.now
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()
            total += ContinuousClock.now - start
        }
        withExtendedLifetime(held) {}
        return (ms(total) / 20, constraints)
    }

    static func countConstraints(_ view: NSView) -> Int {
        view.constraints.count + view.subviews.reduce(0) { $0 + countConstraints($1) }
    }

    @Test func parkedViewsInTheWindowCostEveryPass() {
        for n in [10, 100, 300] {
            let parked = Self.pass(parked: n, inWindow: true)
            let out = Self.pass(parked: n, inWindow: false)
            print(String(format: "PARKED-ENGINE-BENCH parked=%d in_window_ms=%.2f constraints=%d out_of_window_ms=%.2f constraints=%d",
                         n, parked.ms, parked.constraints, out.ms, out.constraints))
        }
    }
}
