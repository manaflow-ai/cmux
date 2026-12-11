import XCTest

/// Every scrolling screen has the system's top scroll edge effect under its top bar (Aziz, 2026-12-04:
/// "ensure that all tabs that have a scroll have a scroll edge effect at the top toolbar. I'm noticing
/// that it's not present in places like the GUI agent tab").
///
/// Each screen is scrolled mid-content with real drags, light and dark, and three frames are taken
/// 40 pt apart. What the edge does shows in how much the content changes between them, row by row:
/// at the top of the screen, under the clock and the bar, the effect fades the content into the
/// ground, so the rows there change far less than the rows in the middle of the screen. Without it
/// the content passes under the clock as sharp as anywhere else. The DEBUG edge probe
/// (`-cmux-scroll-edge-probe`, `ScrollEdgeProbe`) adds what UIKit built: each scroll view's top edge effect
/// and the edge effect views on screen.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TopScrollEdgeAuditUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class TopScrollEdgeAuditUITests: XCTestCase {
    override func setUp() {
        // Every screen is its own record: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testA_WorkspaceTabsLight() { workspaceTabs("light") }
    @MainActor func testB_WorkspaceTabsDark() { workspaceTabs("dark") }
    @MainActor func testC_ScreensLight() { screens("light") }
    @MainActor func testD_ScreensDark() { screens("dark") }

    // MARK: A workspace's tabs: the agent chat, the terminal, a web page, Customize Keys

    @MainActor
    private func workspaceTabs(_ a: String) {
        let app = launch(a, ["-cmux-mobile-tab", "workspaces"], env: ["CMUX_MOBILE_MOCK_STRIP": "1"])
        defer { app.terminate() }
        app.passFirstRunSetup()
        let strip = app.buttons["workspace.row.ws-strip"], cmux = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(cmux.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        (strip.exists ? strip : cmux).tap()
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 20), "\(a): the workspace\n\(app.debugDescription)")
        pause(2.5)

        // The agent chat opens at its latest message: up the transcript.
        record(app, a, "chat", towardTop: true, underTabsBar: true)
        if openTab(app, "zsh") {
            pause(2.5)
            // Scrollback to scroll through: 200 rows at once.
            run(app, "historywindow 200 1 0", a)
            record(app, a, "terminal", towardTop: true, underTabsBar: true)
        }
        if openTab(app, "Swift") {
            pause(8)
            record(app, a, "browser", towardTop: false, underTabsBar: true)
        }
        // A sheet with a list: Customize Keys, from the terminal's key row.
        if openTab(app, "zsh") {
            pause(2)
            let customize = app.buttons["terminal.key.customize"]
            if customize.waitForExistence(timeout: 5), !customize.frame.isEmpty {
                customize.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                pause(2)
                record(app, a, "customize-keys", towardTop: false)
            } else {
                XCTFail("\(a): Customize Keys\n\(app.debugDescription)")
            }
        }
    }

    // MARK: The other screens

    @MainActor
    private func screens(_ a: String) {
        let list = ["CMUX_MOBILE_LIST_COUNT": "30", "CMUX_MOBILE_LIST_PASSES": "0"]
        let screens: [(name: String, arguments: [String], env: [String: String], towardTop: Bool, settle: TimeInterval)] = [
            // 40 older lines, so the transcript passes under the header.
            ("chief", ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-long-history"], [:], true, 6),
            ("file-preview", ["-cmux-mobile-demo", "file-preview"], [:], false, 6),
            // The Chief tab's root: the same header over the main Chief's transcript, the tab bar under it.
            ("chief-root", ["-cmux-mobile-tab", "chief", "-cmux-mobile-chief-long-history"], [:], true, 6),
            ("workspaces", ["-cmux-mobile-tab", "workspaces"], list.merging(["CMUX_MOBILE_LIST_SCREEN": "workspaces"]) { $1 }, false, 4),
            ("settings", ["-cmux-mobile-tab", "settings"], [:], false, 4),
            ("new-message", ["-cmux-mobile-demo", "new-message-many"], [:], false, 6),
            ("diff", [], list.merging(["CMUX_MOBILE_LIST_SCREEN": "diff", "CMUX_MOBILE_LIST_COUNT": "6"]) { $1 }, false, 8),
        ]
        for screen in screens {
            let app = launch(a, screen.arguments, env: screen.env)
            pause(screen.settle)
            if screen.name == "new-message" {
                // The demo leaves New Message to a real touch: the Chief header's "…" menu (NewMessageScrollEdgeUITests).
                guard app.openNewMessageFromChief(timeout: 20) else {
                    XCTFail("\(a): the Chief menu's New Message\n\(app.debugDescription)")
                    app.terminate()
                    continue
                }
                guard app.tables["conversation.compose.suggestions"].waitForExistence(timeout: 10) else {
                    XCTFail("\(a): New Message's list\n\(app.debugDescription)")
                    app.terminate()
                    continue
                }
                pause(1.5)
            }
            // A diff's code starts below its pinned file header and never passes under the bar (a hard
            // cut at the header by design, DiffCodeList's `.hard` style): recorded, not asserted.
            // Chief's header (pushed, and the Chief tab's root) ends its soft edge 8 pt under the name
            // capsule, as Messages' bar does (ConversationHeaderView): it reaches past the bar, as
            // asserted, and is not held to a titled bar's depth. New Message: its list, above its message bar and
            // the keyboard. New Message is a page sheet over the Chief tab's root, whose transcript stays
            // in the window under it and is the probe's first scroll view: its room would turn the drags
            // toward the top, so the sheet's list is dragged toward its end by name.
            let sheetDrags: [CGFloat]? = screen.name == "new-message" ? [-app.frame.height * 0.2, -40, -40] : nil
            record(app, a, screen.name, towardTop: screen.towardTop, expectsEdge: screen.name != "diff",
                   coversBar: !["chief", "chief-root"].contains(screen.name), dragAt: screen.name == "new-message" ? 0.35 : 0.55,
                   drags: sheetDrags)
            if screen.name == "file-preview" {
                // Source: the file's text in a SwiftUI scroll view under the same bar.
                let bar = app.navigationBars.firstMatch
                let source = bar.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Source")).firstMatch
                if source.waitForExistence(timeout: 5) {
                    source.tap()
                    pause(2)
                    // A short file (under 300 pt to scroll), whose text any drag carries to its end or
                    // its top: its end, its top, its end again. At its end the text is under the bar;
                    // at its top nothing is, so what changes under the bar is the text alone.
                    record(app, a, "file-source", towardTop: false, drags: [-40, 40, -40])
                } else {
                    XCTFail("\(a): the preview's Source\n\(app.debugDescription)")
                }
            }
            app.terminate()
        }
    }

    // MARK: One screen's record

    /// Its frame as opened, then three places mid-content 40 pt apart. At each, a frame with the
    /// screen's top edge effects and one without (a tap on the probe hides them, the next shows them), each
    /// with the edge probe's report and the bar's bottom. `towardTop`: the screen opens at its end (a
    /// chat), so the drags pull the content down toward its top. `underTabsBar`: a workspace tab's page
    /// under TabsKit's bar, whose edge container and style are checked too. `drags`: the three drags
    /// (points, down positive) in place of those.
    @MainActor
    private func record(_ app: XCUIApplication, _ a: String, _ screen: String, towardTop: Bool, expectsEdge: Bool = true,
                        coversBar: Bool = true, underTabsBar: Bool = false, dragAt: CGFloat = 0.55, drags: [CGFloat]? = nil) {
        let name = "\(a)-\(screen)"
        let (_, opened) = save(app, "\(name)-0-open")
        // Toward the side with room: a chat that opened short of its end (its history still coming)
        // has none above it.
        var up = towardTop
        if let room = EdgeProfile.room(report: opened) {
            if up, room.above < 300, room.below > room.above { up = false }
            if !up, room.below < 300, room.above > room.below { up = true }
        }
        let sign: CGFloat = up ? 1 : -1
        var pairs: [(shown: XCUIScreenshot, hidden: XCUIScreenshot)] = []
        var reports: [String] = []
        for k in 1...3 {
            drag(app, by: drags.map { $0[k - 1] } ?? sign * (k == 1 ? app.frame.height * 0.2 : 40), at: dragAt)
            pause(1.2)
            let (shown, report) = save(app, "\(name)-\(k)-mid")
            reports.append(report)
            let probe = app.descendants(matching: .any)["scroll.edge.probe"]
            guard probe.exists else { continue }
            _ = probe.value
            probe.tap()
            pause(0.8)
            let (hidden, _) = save(app, "\(name)-\(k)-hidden", probe: false)
            probe.tap()
            pause(0.8)
            pairs.append((shown, hidden))
        }
        guard !pairs.isEmpty else { return }
        let profile = EdgeProfile(pairs: pairs, points: app.frame.size)
        let bar = barFrame(app, report: reports.first ?? "")
        let line = profile.summary(barBottom: bar?.maxY)
        print("CMUX_EDGE_PROFILE \(name) \(line)")
        let text = XCTAttachment(string: line)
        text.name = "profile-\(name).txt"
        text.lifetime = .keepAlways
        add(text)
        guard expectsEdge else { return }

        // The system's edge covers the top bar: UIKit's edge effect view on screen reaches past the
        // bar's bottom (on TabsKit's pages it ended above the bar's row: 102 pt on a 17 Pro Max under a
        // bar ending at 112), and under the bar's lower 24 pt, where its controls sit over the content,
        // the content fades as under a titled navigation bar (``EdgeProfile/footLimit``).
        guard let bar else {
            XCTFail("\(name): no top bar found\n\(app.debugDescription)")
            return
        }
        let reach = reports.map { EdgeProfile.topEffectBottom(report: $0, width: app.frame.width, barTop: bar.minY) }
        XCTAssertTrue(reach.contains { ($0 ?? 0) >= bar.maxY + 4 },
                      "\(name): the top edge effect reaches \(reach.map { $0.map { String(format: "%.0f", $0) } ?? "none" }) pt, above the bar's bottom at \(Int(bar.maxY)) pt")
        // Under TabsKit's bar the page's edge container holds an element standing for the bar and the
        // page's top edge takes the automatic style (TopBarEdgeShelf): before the fix it was an empty
        // view over a `.soft` edge.
        if underTabsBar {
            let edges = reports.flatMap { EdgeProfile.servedEdges(report: $0) }.filter { $0.edge == "top" }
            XCTAssertFalse(edges.isEmpty, "\(name): no top edge container serves the page's scroll view")
            for edge in edges {
                XCTAssertGreaterThan(edge.elements, 0, "\(name): the top edge container \(edge.container) holds no element")
                XCTAssertEqual(edge.style, "automatic", "\(name): the page's top edge style under \(edge.container)")
            }
        }
        guard coversBar else { return }
        if let foot = profile.mean(from: bar.maxY - 24, to: bar.maxY) {
            XCTAssertLessThanOrEqual(foot, EdgeProfile.footLimit,
                                     "\(name): \(String(format: "%.2f", foot)) of the content still shows under the top bar's lower 24 pt (\(line))")
        } else {
            XCTFail("\(name): no content moved under the top bar to measure (\(line))")
        }
    }

    /// The top bar's frame: the navigation bar, the row of TabsKit's top bar (its Tabs button), or a
    /// screen's own header (Chief's): the top edge container at the top of the screen in the probe's
    /// report.
    @MainActor
    private func barFrame(_ app: XCUIApplication, report: String) -> CGRect? {
        let bar = app.navigationBars.firstMatch
        if bar.exists, bar.frame.minY < app.frame.height * 0.3 { return bar.frame }
        let tabs = tabsButton(app)
        if tabs.exists, tabs.frame.minY < app.frame.height * 0.3 { return tabs.frame }
        for line in report.split(separator: "\n") where line.hasPrefix("container;top;") {
            let fields = line.split(separator: ";")
            guard fields.count >= 4 else { continue }
            let f = fields[3].split(separator: ",").compactMap { Double($0) }
            if f.count == 4, abs(f[0]) < 1, abs(f[1]) < 1, f[2] > Double(app.frame.width) * 0.5, f[3] < Double(app.frame.height) * 0.3 {
                return CGRect(x: f[0], y: f[1], width: f[2], height: f[3])
            }
        }
        return nil
    }

    /// Types `command` into the terminal's composer and sends it.
    @MainActor
    private func run(_ app: XCUIApplication, _ command: String, _ a: String) {
        let key = app.buttons["terminal.key.keyboard"]
        guard key.waitForExistence(timeout: 5), !key.frame.isEmpty else {
            XCTFail("\(a): the terminal's keyboard key\n\(app.debugDescription)")
            return
        }
        key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("\(a): no keyboard for the terminal")
            return
        }
        app.typeText(command)
        let send = app.buttons["terminal.composer.send"]
        if send.waitForExistence(timeout: 3), send.isEnabled {
            send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            XCTFail("\(a): the composer's send button\n\(app.debugDescription)")
        }
        pause(1.5)
        key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        pause(1.5)
    }

    /// A slow drag through the screen's middle that holds before lifting: the content moves with the
    /// finger and stays there, no fling.
    @MainActor
    private func drag(_ app: XCUIApplication, by dy: CGFloat, at y: CGFloat = 0.55) {
        let mid = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
        let start = mid.withOffset(CGVector(dx: 0, dy: -dy / 2))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                    withVelocity: 500, thenHoldForDuration: 0.5)
    }

    @MainActor @discardableResult
    private func save(_ app: XCUIApplication, _ name: String, probe readProbe: Bool = true) -> (XCUIScreenshot, String) {
        let screenshot = app.screenshot()
        let image = XCTAttachment(data: screenshot.pngRepresentation, uniformTypeIdentifier: "public.png")
        image.name = "audit-\(name).png"
        image.lifetime = .keepAlways
        add(image)
        guard readProbe else { return (screenshot, "") }
        let probe = app.descendants(matching: .any)["scroll.edge.probe"]
        let report = probe.exists ? (probe.value as? String ?? "") : "probe not reachable"
        let tabs = tabsButton(app)
        let bar = app.navigationBars.firstMatch
        let frames = [
            "screen=\(rect(app.frame))",
            "tabs=\(tabs.exists ? rect(tabs.frame) : "none")",
            "navbar=\(bar.exists ? rect(bar.frame) : "none")",
        ].joined(separator: "\n")
        let text = XCTAttachment(string: frames + "\n" + report)
        text.name = "audit-\(name).txt"
        text.lifetime = .keepAlways
        add(text)
        print("CMUX_EDGE_AUDIT \(name) \(frames.replacingOccurrences(of: "\n", with: " "))")
        return (screenshot, report)
    }

    private func rect(_ r: CGRect) -> String {
        String(format: "%.1f,%.1f,%.1f,%.1f", r.minX, r.minY, r.width, r.height)
    }

    // MARK: Helpers (as TopScrollEdgeUITests)

    @MainActor
    private func launch(_ appearance: String, _ arguments: [String], env: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top", "-cmux-scroll-edge-probe"] + arguments
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
    }

    /// Opens the tab whose grid card's title starts with `title`, from the grid.
    @MainActor
    private func openTab(_ app: XCUIApplication, _ title: String) -> Bool {
        let tabs = tabsButton(app)
        guard tabs.waitForExistence(timeout: 10) else {
            XCTFail("Tabs\n\(app.debugDescription)")
            return false
        }
        tabs.tap()
        _ = app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10)
        pause(1.5)
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH ', tab'", title)).firstMatch
        guard card.waitForExistence(timeout: 5) else {
            XCTFail("\(title)'s card\n\(app.debugDescription)")
            return false
        }
        let grid = app.staticTexts["workspace.grid.title"]
        for dy in [0.35, 0.2, 0.5] where grid.exists {
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            _ = grid.waitForNonExistence(timeout: 3)
        }
        pause(1.5)
        XCTAssertFalse(grid.exists, "\(title): the card opened its tab\n\(app.debugDescription)")
        return !grid.exists
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

/// How much of the content still shows at each height under the top of the screen, from frames
/// taken with and without the top edge effect at the same scroll places: per 4 pt band,
/// sum((d - g)(r - g)) / sum((r - g)^2) in luma, `d` the frame with the edge, `r` without it, `g`
/// the screen's ground (the most common luma in its middle). 1: the content shows as it is; 0: it
/// faded into the ground. Pixels that stay put while the content moves (the clock, the bar's
/// glyphs) are left out: they are the same in both frames.
struct EdgeProfile {
    /// (top of the band in points, shown), from the top of the screen down to `through` (240 pt:
    /// under a top bar).
    var bands: [(y: CGFloat, shown: Double?)] = []

    init(pairs: [(shown: XCUIScreenshot, hidden: XCUIScreenshot)], points: CGSize, through: CGFloat = 240) {
        let drawn = pairs.map { Luma($0.shown) }
        let plain = pairs.map { Luma($0.hidden) }
        guard let first = plain.first, first.width > 0 else { return }
        let scale = CGFloat(first.width) / max(1, points.width)
        let ground = first.mode(rows: Int(CGFloat(first.height) * 0.4)..<Int(CGFloat(first.height) * 0.6))
        let band = 4
        for top in stride(from: 0, to: min(Int(through), Int(points.height)), by: band) {
            var numerator = 0.0, denominator = 0.0
            let rows = Int(CGFloat(top) * scale)..<min(first.height, Int(CGFloat(top + band) * scale))
            for y in rows {
                for x in stride(from: 0, to: first.width, by: 2) {
                    // Still while the content moved 40 pt: chrome, not content.
                    var low = 255.0, high = 0.0
                    for r in plain {
                        let v = r.at(x, y)
                        low = min(low, v)
                        high = max(high, v)
                    }
                    if plain.count > 1, high - low < 3 { continue }
                    for (d, r) in zip(drawn, plain) {
                        let rv = r.at(x, y) - ground, dv = d.at(x, y) - ground
                        numerator += dv * rv
                        denominator += rv * rv
                    }
                }
            }
            let enough = denominator > Double(rows.count * first.width / 2) * 4
            bands.append((CGFloat(top), enough ? numerator / denominator : nil))
        }
    }

    /// How far the screen's first scroll view can move toward its top (`above`) and its end
    /// (`below`), in points, from the edge probe's `scroll 0;...;y=;top=;h=;bottom=` line.
    static func room(report: String) -> (above: Double, below: Double)? {
        guard let line = report.split(separator: "\n").first(where: { $0.hasPrefix("scroll 0;") }) else { return nil }
        let fields = line.split(separator: ";")
        func value(_ key: String) -> Double? {
            fields.first { $0.hasPrefix("\(key)=") }.flatMap { Double($0.dropFirst(key.count + 1)) }
        }
        let frame = fields.count > 2 ? fields[2].split(separator: ",").compactMap { Double($0) } : []
        guard let y = value("y"), let top = value("top"), let height = value("h"), frame.count == 4 else { return nil }
        let bottom = value("bottom") ?? 0
        return (y + top, max(0, height + bottom - frame[3] - y))
    }

    /// The most of the content that may show under the top bar's lower 24 pt: midway between an edge
    /// that covers the bar (a titled navigation bar's, Settings, Workspaces, a file preview, and TabsKit's
    /// pages with the fix, light and dark, iPhone 17 Pro Max: 0.06-0.72, the highest the dark agent chat
    /// with a gray bubble under the bar's foot) and one that stops above it (TabsKit's pages before the
    /// fix: 0.93-1.00).
    static let footLimit = 0.82

    /// An edge container on screen serving a scroll view on screen, from the edge probe's report:
    /// `container;EDGE;CLASS;X,Y,W,H;subviews=N;scroll=I` (the view the interaction sits on, its
    /// frame in window points and how many elements it holds), and the style of that scroll view's
    /// edge on that side (`scroll I;...;edge=shown,STYLE;bottom-edge=shown,STYLE`).
    struct ServedEdge {
        let edge: String
        let container: String
        let frame: CGRect
        let elements: Int
        let style: String
    }

    static func servedEdges(report: String) -> [ServedEdge] {
        let lines = report.split(separator: "\n")
        var styles: [Int: (top: String, bottom: String)] = [:]
        for line in lines where line.hasPrefix("scroll ") {
            let fields = line.split(separator: ";")
            guard let index = Int(fields[0].dropFirst(7)) else { continue }
            func style(_ key: String) -> String {
                fields.first { $0.hasPrefix(key) }.flatMap { $0.split(separator: ",").last.map(String.init) } ?? "-"
            }
            styles[index] = (style("edge="), style("bottom-edge="))
        }
        return lines.filter { $0.hasPrefix("container;") }.compactMap { line -> ServedEdge? in
            let fields = line.split(separator: ";")
            guard fields.count >= 6, fields[5].hasPrefix("scroll="), let index = Int(fields[5].dropFirst(7)),
                  let style = styles[index], fields[1] == "top" || fields[1] == "bottom" else { return nil }
            let frame = fields[3].split(separator: ",").compactMap { Double($0) }
            guard frame.count == 4 else { return nil }
            let elements = fields[4].hasPrefix("subviews=") ? Int(fields[4].dropFirst(9)) ?? 0 : 0
            return ServedEdge(edge: String(fields[1]), container: String(fields[2]),
                              frame: CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]),
                              elements: elements, style: fields[1] == "top" ? style.top : style.bottom)
        }
    }

    /// The bottom of the top edge effect view showing over the bar, from the edge probe's report
    /// (`effect;UIKit.ScrollEdgeEffectView;X,Y,W,H;alpha=A;...`): on screen (starting near x 0, not
    /// a page beside it), most of the screen wide, starting at or above the bar's top, alpha over 0.5.
    static func topEffectBottom(report: String, width: CGFloat, barTop: CGFloat) -> CGFloat? {
        var bottom: CGFloat?
        for line in report.split(separator: "\n") where line.hasPrefix("effect;UIKit.ScrollEdgeEffectView;") {
            let fields = line.split(separator: ";")
            guard fields.count >= 4 else { continue }
            let frame = fields[2].split(separator: ",").compactMap { Double($0) }
            let alpha = fields[3].hasPrefix("alpha=") ? Double(fields[3].dropFirst(6)) ?? 0 : 0
            guard frame.count == 4, frame[0] > -1, frame[0] < Double(width) * 0.1, frame[2] > Double(width) * 0.5,
                  frame[1] <= Double(barTop) + 1, alpha > 0.5 else { continue }
            bottom = max(bottom ?? 0, CGFloat(frame[1] + frame[3]))
        }
        return bottom
    }

    /// Mean shown over [from, to) in points, over the bands that had content.
    func mean(from: CGFloat, to: CGFloat) -> Double? {
        let values = bands.filter { $0.y >= from && $0.y + 4 <= to }.compactMap(\.shown)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    func summary(barBottom: CGFloat?) -> String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "-" }
        let bottom = barBottom ?? 0
        return "bar_bottom=\(Int(bottom)) status=\(f(mean(from: 0, to: 48))) bar=\(f(mean(from: 48, to: max(52, bottom)))) "
            + "foot=\(f(mean(from: bottom - 24, to: bottom))) "
            + "below=\(f(mean(from: bottom + 40, to: bottom + 80))) profile="
            + bands.map { "\(Int($0.y)):\(f($0.shown))" }.joined(separator: ",")
    }
}

/// A screenshot as luma (Rec. 709, 0-255).
private struct Luma {
    let values: [Double]
    let width: Int
    let height: Int

    init(_ screenshot: XCUIScreenshot) {
        guard let image = screenshot.image.cgImage else {
            values = []; width = 0; height = 0
            return
        }
        width = image.width
        height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        var out = [Double](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            out[i] = 0.2126 * Double(data[i * 4]) + 0.7152 * Double(data[i * 4 + 1]) + 0.0722 * Double(data[i * 4 + 2])
        }
        values = out
    }

    func at(_ x: Int, _ y: Int) -> Double { values[y * width + x] }

    /// The most common luma (to 4 levels) over `rows`.
    func mode(rows: Range<Int>) -> Double {
        var counts = [Int](repeating: 0, count: 64)
        for y in rows where y < height {
            for x in stride(from: 0, to: width, by: 3) { counts[min(63, Int(at(x, y)) / 4)] += 1 }
        }
        let bucket = counts.indices.max { counts[$0] < counts[$1] } ?? 0
        return Double(bucket * 4 + 2)
    }
}

