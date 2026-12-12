import UIKit
import XCTest

/// The runner's one test: it serves PROTOCOL.md until the Mac sends `stop` (or xcodebuild ends it). The Mac starts
/// it with `xcodebuild test-without-building -only-testing:CmuxPhoneDriverRunner/DriverRunnerTests/testServe`.
final class DriverRunnerTests: XCTestCase {
    /// The phone-side port. CMUX_PHONE_DRIVER_PORT overrides it.
    static let defaultPort: UInt16 = 47_391

    /// Environment the Mac sets through xcodebuild's TEST_RUNNER_ prefix:
    /// - CMUX_PHONE_DRIVER_BIND: comma-separated addresses to listen on besides 127.0.0.1 (usbmuxd's way in). The Mac
    ///   passes the phone's CoreDevice tunnel address, which only the paired Mac at the tunnel's other end reaches.
    /// - CMUX_PHONE_DRIVER_TOKEN: a secret each connection's first frame (`hello`) must carry.
    func testServe() throws {
        continueAfterFailure = true
        let env = ProcessInfo.processInfo.environment
        let waitsOff = PDPrivate.disableQuiescenceEverywhere()
        let port = env["CMUX_PHONE_DRIVER_PORT"].flatMap(UInt16.init) ?? Self.defaultPort
        let extra = (env["CMUX_PHONE_DRIVER_BIND"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        let driver = PhoneDriver(quiescenceWaitsOff: waitsOff)
        let server = DriverServer(port: port, addresses: ["127.0.0.1"] + extra, token: env["CMUX_PHONE_DRIVER_TOKEN"] ?? "") { request in
            driver.handle(request)
        }
        try server.start()
        NSLog("cmux-phone-driver: serving on %@ port %d (waits off: %d)", (["127.0.0.1"] + extra).joined(separator: ","), Int(port), waitsOff)
        while !driver.stopRequested {
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.5))
        }
    }

    /// XCTest reports a failed UI step (a screenshot of an off display, an app that went away) as a test failure,
    /// which can end the test and with it the driver. The runner keeps serving: the issue becomes the failing
    /// command's error instead.
    override func record(_ issue: XCTIssue) {
        IssueSink.shared.put(issue.compactDescription)
        NSLog("cmux-phone-driver: issue kept from XCTest: %@", issue.compactDescription)
    }
}

/// The last issue XCTest raised while a command ran, so that command can answer with it.
final class IssueSink: @unchecked Sendable {
    static let shared = IssueSink()
    private let lock = NSLock()
    private var last: String?

    func put(_ message: String) {
        lock.lock(); last = message; lock.unlock()
    }

    func take() -> String? {
        lock.lock(); defer { last = nil; lock.unlock() }
        return last
    }
}

/// What each command does on the phone. Commands arrive on connection threads; anything that touches XCUI*
/// element APIs hops to the main thread (the test's run loop keeps it serviced).
final class PhoneDriver: @unchecked Sendable {
    private(set) var stopRequested = false
    private let quiescenceWaitsOff: Int
    private var apps: [String: XCUIApplication] = [:]
    private let lock = NSLock()

    init(quiescenceWaitsOff: Int) { self.quiescenceWaitsOff = quiescenceWaitsOff }

    func handle(_ request: [String: Any]) -> DriverReply {
        let command = request["cmd"] as? String ?? ""
        _ = IssueSink.shared.take()
        let reply = perform(command, request)
        if reply.json["ok"] as? Bool == true, let issue = IssueSink.shared.take() {
            return .failure(issue, code: "xctest_issue")
        }
        return reply
    }

    private func perform(_ command: String, _ request: [String: Any]) -> DriverReply {
        do {
            switch command {
            case "hello": return .success(onMain { self.hello() })
            case "size": return .success(onMain { self.size() })
            case "screenshot": return try screenshot(request)
            case "tap", "doubleTap", "longPress", "drag", "swipe": return try touch(command, request)
            case "type":
                guard let text = request["text"] as? String else { return .failure("type needs text", code: "bad_request") }
                let speed = (request["cps"] as? NSNumber)?.uintValue ?? 120
                try PDPrivate.typeText(text, charactersPerSecond: speed)
                return .success()
            case "key": return try key(request)
            case "button": return try button(request)
            case "tree": return try onMainThrowing { try self.tree(request) }
            case "openURL":
                guard let string = request["url"] as? String, let url = URL(string: string) else {
                    return .failure("openURL needs a url", code: "bad_request")
                }
                try onMainThrowing { XCUIDevice.shared.system.open(url) }
                return .success()
            case "launch":
                guard let bundle = request["bundleId"] as? String else { return .failure("launch needs bundleId", code: "bad_request") }
                onMain { self.app(bundle).activate() }
                return .success()
            case "frontApp": return .success(["bundleId": onMain { self.frontBundleID() } ?? NSNull()])
            case "ping": return .success()
            case "display":
                PDPrivate.setDisplayID((request["id"] as? NSNumber)?.int64Value ?? -1)
                return .success()
            case "diagnostics": return .success(onMain { PDPrivate.diagnostics() })
            case "stop":
                stopRequested = true
                return .success()
            default: return .failure("unknown command \(command)", code: "unknown_command")
            }
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    // MARK: seeing

    private func hello() -> [String: Any] {
        var fields = size()
        fields["version"] = 1
        fields["synthesis"] = PDPrivate.canSynthesize()
        fields["quiescenceWaitsOff"] = quiescenceWaitsOff
        fields["system"] = UIDevice.current.systemVersion
        fields["model"] = UIDevice.current.model
        return fields
    }

    /// The screen in points in the current interface orientation. On a foldable this follows whichever display
    /// is on (outer or inner), because it is the main screen's bounds at the moment of the call.
    private func size() -> [String: Any] {
        // XCUIScreen's bounds are the display's native (portrait) pixels; on a foldable, whichever display is on.
        // The runner's own UIScreen bounds are not used: a small app on the big display runs scaled.
        let scale = (XCUIScreen.main.value(forKey: "scale") as? NSNumber)?.doubleValue ?? UIScreen.main.scale
        let bounds = (XCUIScreen.main.value(forKey: "bounds") as? NSValue)?.cgRectValue
            ?? CGRect(origin: .zero, size: CGSize(width: UIScreen.main.nativeBounds.width, height: UIScreen.main.nativeBounds.height))
        let orientation = interfaceOrientation()
        let landscape = orientation == 3 || orientation == 4
        let (w, h) = (bounds.width / scale, bounds.height / scale)
        return ["width": landscape ? h : w, "height": landscape ? w : h, "scale": scale, "orientation": orientation]
    }

    private func screenshot(_ request: [String: Any]) throws -> DriverReply {
        let format = request["format"] as? String ?? "png"
        let quality = (request["quality"] as? NSNumber)?.doubleValue ?? 0.8
        // The orientation first: it makes XCTest track the front app, whose orientation the screenshot is turned to.
        let display = (request["display"] as? NSNumber)?.int64Value
        let (orientation, shot) = onMain {
            let screen = display.flatMap { id in
                XCUIScreen.screens.first { ($0.value(forKey: "displayID") as? NSNumber)?.int64Value == id }
            } ?? XCUIScreen.main
            return (self.interfaceOrientation(), screen.screenshot())
        }
        let data: Data?
        switch format {
        case "jpeg": data = shot.image.jpegData(compressionQuality: quality)
        default: data = shot.pngRepresentation
        }
        guard let data else { return .failure("the screenshot could not be encoded") }
        // The image is the display's native (portrait) buffer; "orientation" says how the Mac turns it upright.
        return .success(["format": format, "bytes": data.count, "orientation": orientation], payload: data)
    }

    private func tree(_ request: [String: Any]) throws -> DriverReply {
        let maxDepth = (request["maxDepth"] as? NSNumber)?.intValue ?? 60
        let bundle = request["bundleId"] as? String ?? frontBundleID() ?? "com.apple.springboard"
        let snapshot = try app(bundle).snapshot()
        return .success(["bundleId": bundle, "root": encode(snapshot, depth: maxDepth)])
    }

    private func encode(_ element: any XCUIElementSnapshot, depth: Int) -> [String: Any] {
        let frame = element.frame
        var node: [String: Any] = [
            "type": Self.typeName(element.elementType),
            "frame": [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height],
        ]
        if !element.label.isEmpty { node["label"] = element.label }
        if !element.identifier.isEmpty { node["identifier"] = element.identifier }
        if let value = element.value.map({ "\($0)" }), !value.isEmpty { node["value"] = value }
        if !element.title.isEmpty { node["title"] = element.title }
        if !element.isEnabled { node["enabled"] = false }
        if element.isSelected { node["selected"] = true }
        if depth > 0, !element.children.isEmpty {
            node["children"] = element.children.map { encode($0, depth: depth - 1) }
        }
        return node
    }

    private func frontBundleID() -> String? {
        for pid in PDPrivate.activeApplicationPIDs() {
            if let bundle = PDPrivate.bundleID(forPID: pid.int32Value), !bundle.isEmpty { return bundle }
        }
        return nil
    }

    private func app(_ bundle: String) -> XCUIApplication {
        lock.lock(); defer { lock.unlock() }
        if let app = apps[bundle] { return app }
        let app = XCUIApplication(bundleIdentifier: bundle)
        PDPrivate.disableQuiescence(app)
        apps[bundle] = app
        return app
    }

    /// The front app's interface orientation (UIInterfaceOrientation raw value: 1 portrait, 2 upside down,
    /// 3 landscape left, 4 landscape right). Screenshots are rotated to it on the Mac, touches are sent in it, and
    /// the tree's frames are already in it, so one point means the same spot in all three.
    private func interfaceOrientation() -> Int {
        guard let bundle = frontBundleID() else { return 1 }
        let value = (app(bundle).value(forKey: "interfaceOrientation") as? NSNumber)?.intValue ?? 1
        return (1...4).contains(value) ? value : 1
    }

    // MARK: acting

    private func touch(_ command: String, _ request: [String: Any]) throws -> DriverReply {
        func number(_ key: String) -> Double? { (request[key] as? NSNumber)?.doubleValue }
        let orientation = (request["orientation"] as? NSNumber)?.intValue ?? onMain { self.interfaceOrientation() }
        if request["via"] as? String == "coordinate", command == "tap", let x = number("x"), let y = number("y") {
            // XCTest's public path (slower: it waits and checks): the reference the fast path is measured against.
            onMain {
                let bundle = self.frontBundleID() ?? "com.apple.springboard"
                self.app(bundle).coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
            }
            return .success(["orientation": orientation])
        }
        if request["via"] as? String == "element", let label = request["label"] as? String {
            // XCTest's element path, for diagnosing a phone where coordinate taps do not land.
            onMain {
                let bundle = self.frontBundleID() ?? "com.apple.springboard"
                self.app(bundle).descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch.tap()
            }
            return .success(["orientation": orientation])
        }
        var steps: [PDTouchStep] = []
        switch command {
        case "tap", "doubleTap", "longPress":
            guard let x = number("x"), let y = number("y") else { return .failure("\(command) needs x and y", code: "bad_request") }
            let p = CGPoint(x: x, y: y)
            let hold = command == "longPress" ? (number("seconds") ?? 1.0) : 0.05
            steps = [.down(p, at: 0), .up(p, at: hold)]
            if command == "doubleTap" { steps += [.down(p, at: 0.15), .up(p, at: 0.2)] }
        case "drag", "swipe":
            guard let fx = number("from_x"), let fy = number("from_y"), let tx = number("to_x"), let ty = number("to_y") else {
                return .failure("\(command) needs from_x, from_y, to_x, to_y", code: "bad_request")
            }
            let seconds = max(number("seconds") ?? (command == "swipe" ? 0.3 : 0.5), 0.05)
            let hold = number("hold") ?? (command == "drag" ? 0.6 : 0)
            let from = CGPoint(x: fx, y: fy), to = CGPoint(x: tx, y: ty)
            steps = [.down(from, at: 0)]
            // Intermediate moves every ~16 ms so apps see a real gesture, not a jump.
            let moves = max(Int(seconds / 0.016), 2)
            for i in 1...moves {
                let t = Double(i) / Double(moves)
                steps.append(.move(CGPoint(x: fx + (tx - fx) * t, y: fy + (ty - fy) * t), at: hold + seconds * t))
            }
            steps.append(.up(to, at: hold + seconds + 0.02))
        default: break
        }
        // Events go in the display's native (portrait) points with the interface orientation alongside, as
        // XCTest's own element taps send them (seen on iOS 27: a landscape app's point is turned to portrait
        // first; points sent unturned land somewhere else). Callers speak the interface's points.
        let native = onMain { self.nativeSize() }
        for step in steps { step.point = Self.toNative(step.point, orientation: orientation, native: native) }
        PDPrivate.setDisplayID(onMain { self.mainDisplayID() })
        try PDPrivate.synthesizeTouchPaths([steps], orientation: orientation)
        return .success(["orientation": orientation])
    }

    private func key(_ request: [String: Any]) throws -> DriverReply {
        guard let name = request["key"] as? String else { return .failure("key needs key", code: "bad_request") }
        let keys: [String: String] = [
            "return": XCUIKeyboardKey.return.rawValue, "delete": XCUIKeyboardKey.delete.rawValue,
            "escape": XCUIKeyboardKey.escape.rawValue, "tab": XCUIKeyboardKey.tab.rawValue, "space": XCUIKeyboardKey.space.rawValue,
            "up": XCUIKeyboardKey.upArrow.rawValue, "down": XCUIKeyboardKey.downArrow.rawValue,
            "left": XCUIKeyboardKey.leftArrow.rawValue, "right": XCUIKeyboardKey.rightArrow.rawValue,
            "home": XCUIKeyboardKey.home.rawValue, "end": XCUIKeyboardKey.end.rawValue,
        ]
        let key = keys[name] ?? (name.count == 1 ? name : nil)
        guard let key else { return .failure("unknown key \(name)", code: "bad_request") }
        var flags: UInt = 0
        for modifier in request["modifiers"] as? [String] ?? [] {
            switch modifier {
            case "shift": flags |= XCUIElement.KeyModifierFlags.shift.rawValue
            case "control": flags |= XCUIElement.KeyModifierFlags.control.rawValue
            case "option": flags |= XCUIElement.KeyModifierFlags.option.rawValue
            case "command": flags |= XCUIElement.KeyModifierFlags.command.rawValue
            default: return .failure("unknown modifier \(modifier)", code: "bad_request")
            }
        }
        let count = max((request["repeat"] as? NSNumber)?.uintValue ?? 1, 1)
        if flags == 0 {
            // A plain key is typed as text: on iOS 27 the key path drops delete and return without a modifier,
            // while typed text carries them (seen on the foldable: "\b" deletes, typeKey(delete) does nothing).
            try PDPrivate.typeText(String(repeating: key, count: Int(count)), charactersPerSecond: 60)
        } else {
            try PDPrivate.typeKey(key, modifiers: flags, count: count)
        }
        return .success()
    }

    private func button(_ request: [String: Any]) throws -> DriverReply {
        let name = request["button"] as? String ?? ""
        switch name {
        case "home": onMain { XCUIDevice.shared.press(.home) }
        case "volume-up": onMain { XCUIDevice.shared.press(.volumeUp) }
        case "volume-down": onMain { XCUIDevice.shared.press(.volumeDown) }
        case "lock":
            guard onMain({ PDPrivate.pressLock() }) else { return .failure("this XCTest cannot press the side button", code: "unsupported") }
        case "app-switch":
            // Face ID phones: swipe up from the bottom edge and hold, the app switcher gesture.
            let size = onMain { self.size() }
            let w = size["width"] as? Double ?? 390, h = size["height"] as? Double ?? 844
            return try touch("drag", ["from_x": w / 2, "from_y": h - 2, "to_x": w / 2, "to_y": h * 0.6, "seconds": 0.35, "hold": 0.0])
        case "siri":
            return .failure("Siri needs the side button held, which XCTest cannot do on this phone", code: "unsupported")
        default: return .failure("unknown button \(name)", code: "bad_request")
        }
        return .success()
    }

    // MARK: helpers

    /// The main display's size in its native (portrait) points.
    private func nativeSize() -> CGSize {
        let scale = (XCUIScreen.main.value(forKey: "scale") as? NSNumber)?.doubleValue ?? UIScreen.main.scale
        let pixels = (XCUIScreen.main.value(forKey: "bounds") as? NSValue)?.cgRectValue.size ?? UIScreen.main.nativeBounds.size
        return CGSize(width: pixels.width / scale, height: pixels.height / scale)
    }

    private func mainDisplayID() -> Int64 {
        (XCUIScreen.main.value(forKey: "displayID") as? NSNumber)?.int64Value ?? -1
    }

    /// A point in the interface's orientation turned into the display's native portrait points.
    static func toNative(_ p: CGPoint, orientation: Int, native: CGSize) -> CGPoint {
        switch orientation {
        case 2: CGPoint(x: native.width - p.x, y: native.height - p.y)
        case 3: CGPoint(x: native.width - p.y, y: p.x)
        case 4: CGPoint(x: p.y, y: native.height - p.x)
        default: p
        }
    }

    private func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }

    private func onMainThrowing<T>(_ body: () throws -> T) throws -> T {
        try onMain { Result(catching: body) }.get()
    }

    static func typeName(_ type: XCUIElement.ElementType) -> String {
        let names: [XCUIElement.ElementType: String] = [
            .any: "Any", .other: "Other", .application: "Application", .group: "Group", .window: "Window",
            .sheet: "Sheet", .drawer: "Drawer", .alert: "Alert", .dialog: "Dialog", .button: "Button",
            .radioButton: "RadioButton", .radioGroup: "RadioGroup", .checkBox: "CheckBox", .disclosureTriangle: "DisclosureTriangle",
            .popUpButton: "PopUpButton", .comboBox: "ComboBox", .menuButton: "MenuButton", .toolbarButton: "ToolbarButton",
            .popover: "Popover", .keyboard: "Keyboard", .key: "Key", .navigationBar: "NavigationBar", .tabBar: "TabBar",
            .tabGroup: "TabGroup", .toolbar: "Toolbar", .statusBar: "StatusBar", .table: "Table", .tableRow: "TableRow",
            .tableColumn: "TableColumn", .outline: "Outline", .outlineRow: "OutlineRow", .browser: "Browser",
            .collectionView: "CollectionView", .slider: "Slider", .pageIndicator: "PageIndicator",
            .progressIndicator: "ProgressIndicator", .activityIndicator: "ActivityIndicator",
            .segmentedControl: "SegmentedControl", .picker: "Picker", .pickerWheel: "PickerWheel", .switch: "Switch",
            .toggle: "Toggle", .link: "Link", .image: "Image", .icon: "Icon", .searchField: "SearchField",
            .scrollView: "ScrollView", .scrollBar: "ScrollBar", .staticText: "StaticText", .textField: "TextField",
            .secureTextField: "SecureTextField", .datePicker: "DatePicker", .textView: "TextView", .menu: "Menu",
            .menuItem: "MenuItem", .menuBar: "MenuBar", .menuBarItem: "MenuBarItem", .map: "Map", .webView: "WebView",
            .incrementArrow: "IncrementArrow", .decrementArrow: "DecrementArrow", .timeline: "Timeline",
            .ratingIndicator: "RatingIndicator", .valueIndicator: "ValueIndicator", .splitGroup: "SplitGroup",
            .splitter: "Splitter", .relevanceIndicator: "RelevanceIndicator", .colorWell: "ColorWell",
            .helpTag: "HelpTag", .matte: "Matte", .dockItem: "DockItem", .ruler: "Ruler", .rulerMarker: "RulerMarker",
            .grid: "Grid", .levelIndicator: "LevelIndicator", .cell: "Cell", .layoutArea: "LayoutArea",
            .layoutItem: "LayoutItem", .handle: "Handle", .stepper: "Stepper", .tab: "Tab", .touchBar: "TouchBar",
            .statusItem: "StatusItem",
        ]
        return names[type] ?? "Other"
    }
}
