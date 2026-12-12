import XCTest

extension XCUIApplication {
    /// The device name stays the same when the window narrows.
    @MainActor var expectedDeviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    /// The floating iPad bar exposes its tabs as individual buttons. Use a tab
    /// with a unique label while waiting for the shell to finish launching.
    @MainActor var shellMarker: XCUIElement {
        UIDevice.current.userInterfaceIdiom == .pad ? buttons["Workspaces"].firstMatch : tabBars.firstMatch
    }

    @MainActor func shellTab(_ name: String) -> XCUIElement {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return tabBars.buttons[name] }
        // Chief also has a button in the conversation header.
        if name == "Chief", let tab = rootTabBar()?.button(name) { return tab }
        return buttons[name].firstMatch
    }

    /// The root tab bar as the tests read it: XCUITest's tab bar where there is one (every
    /// iPhone's bar along the bottom). iPhone Duo's displays put a side bar down the trailing
    /// edge that is no tab bar to the accessibility tree: there the shell's probe gives its frame
    /// from UIKit (`shell.tabbar.probe`), and its buttons are the app's buttons inside that frame,
    /// top to bottom. The floating iPad bar is ordered left to right.
    struct RootTabBar {
        let frame: CGRect
        let buttons: [XCUIElement]

        @MainActor
        func button(_ label: String) -> XCUIElement? { buttons.first { $0.label == label } }
    }

    /// The root tab bar now, or nil while none is drawn.
    @MainActor
    func rootTabBar() -> RootTabBar? {
        let bar = tabBars.firstMatch
        if bar.exists {
            return RootTabBar(frame: bar.frame, buttons: bar.buttons.allElementsBoundByIndex.filter(\.exists))
        }
        if UIDevice.current.userInterfaceIdiom == .pad, let tree = try? snapshot() {
            // The floating bar has no UITabBar in the window. Its buttons
            // share a container, each with a duplicate button as a child.
            // Read only siblings, including any unexpected tabs in the row.
            var nodes = [tree]
            while let node = nodes.popLast() {
                let row = node.children.filter { $0.elementType == .button }
                if row.contains(where: { $0.label == "Workspaces" }),
                   row.contains(where: { $0.label == "Settings" }) {
                    let tabs = row.sorted { $0.frame.midX < $1.frame.midX }.map { item in
                        buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                     item.identifier, item.label)).firstMatch
                    }
                    return RootTabBar(frame: node.frame, buttons: tabs)
                }
                nodes += node.children
            }
        }
        guard let frame = shellTabBarFrame(), let tree = try? snapshot() else { return nil }
        var inside: [(label: String, identifier: String, frame: CGRect)] = []
        var stack = [tree]
        while let node = stack.popLast() {
            if node.elementType == .button, frame.contains(CGPoint(x: node.frame.midX, y: node.frame.midY)) {
                inside.append((node.label, node.identifier, node.frame))
            }
            stack += node.children
        }
        let ordered = inside.sorted {
            frame.width > frame.height ? $0.frame.midX < $1.frame.midX : $0.frame.midY < $1.frame.midY
        }
        let buttons = ordered.map { found -> XCUIElement in
            // By label: the side bar laid out again (the device turned) gives its buttons their
            // identifiers a moment later, so the identifier in `tree` may already be another one.
            let matches = self.buttons.matching(NSPredicate(format: "label == %@", found.label))
            // The one in the bar, should the label name another button too (the header's "Chief").
            // `snapshot()` throws for a button gone since the count, where reading `frame` fails the test.
            for index in 0..<matches.count {
                let element = matches.element(boundBy: index)
                guard let shot = try? element.snapshot(),
                      frame.contains(CGPoint(x: shot.frame.midX, y: shot.frame.midY)) else { continue }
                if shot.identifier.isEmpty { return element }
                return self.buttons.matching(NSPredicate(format: "label == %@ AND identifier == %@", found.label, shot.identifier)).firstMatch
            }
            return matches.firstMatch
        }
        return RootTabBar(frame: frame, buttons: buttons)
    }

    /// The root tab bar's frame in the app's coordinates, as the shell's probe reads it from UIKit
    /// (`shell.tabbar.probe`, "drawn ... frame=(x,y,w,h)" in the window), while it is drawn.
    @MainActor
    private func shellTabBarFrame() -> CGRect? {
        let probe = descendants(matching: .any)["shell.tabbar.probe"].firstMatch
        guard probe.exists, let value = probe.value as? String, value.hasPrefix("drawn"),
              let open = value.range(of: "frame=("), let close = value[open.upperBound...].firstIndex(of: ")") else { return nil }
        let numbers = value[open.upperBound..<close].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 4 else { return nil }
        let window = windows.firstMatch.frame
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]).offsetBy(dx: window.minX, dy: window.minY)
    }
}
