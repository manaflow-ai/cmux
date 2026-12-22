import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// What an outside accessibility client can do to a helper's mirrored elements (2026-12-21, Codex Computer Use on a
/// SwiftUI helper): it reads the actions each control really takes, finds one by identifier, sets a field's text, and
/// focusing a control brings cmux's keyboard to the pane, so what it types never goes to the terminal beside it.
@MainActor @Suite(.serialized)
struct RemoteLayerAccessibilityElementTests {
    typealias Node = RemoteLayerMessage.AccessibilityNode
    typealias Session = RemoteLayerPaneSessionTests

    private func node(_ id: Int, _ parent: Int = 0, _ role: String = "AXButton", _ actions: [RemoteLayerMessage.AccessibilityVerb] = [.press],
                      label: String = "", at frame: NSRect = NSRect(x: 0, y: 0, width: 10, height: 10)) -> Node {
        Node(id: id, parent: parent, role: role, label: label, x: frame.minX, y: frame.minY, width: frame.width, height: frame.height,
             actions: actions, identifier: "id-\(id)")
    }

    private func mirror(_ nodes: [Node], stableIDs: Bool = true) -> (RemoteLayerPaneView, RemoteLayerAccessibilityMirror) {
        let pane = RemoteLayerPaneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pane.accessibility.update(nodes, stableIDs: stableIDs, in: pane)
        return (pane, pane.accessibility)
    }

    @Test func eachElementListsOnlyWhatItsControlTakes() throws {
        let (pane, mirror) = mirror([
            node(1, -1, "AXGroup", []), node(2, 1), node(3, 1, "AXStaticText", []),
            node(4, 1, "AXTextField", [.focus, .setValue, .showMenu]), node(5, 1, "AXSlider", [.increment, .decrement, .scrollToVisible]),
        ])
        func names(_ id: Int) throws -> [String] { try #require(mirror.element(id)).accessibilityActionNames().map(\.rawValue) }
        #expect(try names(1) == [] && names(3) == [])
        #expect(try names(2) == ["AXPress"])
        #expect(try names(4) == ["AXShowMenu"])
        #expect(try names(5) == ["AXIncrement", "AXDecrement", "AXScrollToVisible"])
        #expect(mirror.element(4)?.accessibilityIdentifier() == "id-4")
        for id in [2, 3, 5] { #expect(mirror.element(id)?.accessibilityIsAttributeSettable(.value) == false) }
        #expect(mirror.element(4)?.accessibilityIsAttributeSettable(.value) == true)
        #expect(mirror.element(4)?.accessibilityIsAttributeSettable(.focused) == true)
        #expect(mirror.element(2)?.accessibilityIsAttributeSettable(.focused) == false)
        #expect(mirror.treeReport.last?["identifier"] as? String == "id-5")
        withExtendedLifetime(pane) {}
    }

    /// macOS tells a client that a press worked whatever `accessibilityPerformPress` answers. Told so of a text field, a
    /// tool typed next, into the terminal that still had the keyboard (2026-12-22). Only an element without the method,
    /// that refuses AppKit's older call too, is answered with an error, as a text field in a window of its own is.
    @Test(arguments: [true, false]) func anActionTheControlDoesNotTakeIsAnErrorToTheClient(stableIDs: Bool) throws {
        let (pane, mirror) = mirror([node(0, -1, "AXGroup", []), node(1, 0),
                                     node(2, 0, "AXTextField", stableIDs ? [.focus, .setValue] : [.press, .increment, .decrement])], stableIDs: stableIDs)
        let button = try #require(mirror.element(1)), field = try #require(mirror.element(2))
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        #expect(button.responds(to: press) && !field.responds(to: press))
        for action in [NSAccessibility.Action.press, .increment, .decrement, .showMenu] {
            #expect(raises { field.accessibilityPerformAction(action) }, "\(action.rawValue) is answered as done")
        }
        // The control left the helper's tree while a client held it.
        mirror.update([node(0, -1, "AXGroup", [])], stableIDs: stableIDs, in: pane)
        #expect(!button.responds(to: press) && raises { button.accessibilityPerformAction(.press) })
    }

    /// Whether `work` raises an Objective-C exception, which is how AppKit's older calls answer with an error. The catch
    /// is Foundation's: an archive reports an exception from `encode(with:)` as an error.
    private func raises(_ work: @escaping () -> Void) -> Bool {
        (try? NSKeyedArchiver.archivedData(withRootObject: RemoteLayerRaisingCoder(work), requiringSecureCoding: false)) == nil
    }

    /// A helper built with an older SDK listed press, increment and decrement for every element.
    @Test func anOlderHelpersActionsFollowEachRole() throws {
        let all: [RemoteLayerMessage.AccessibilityVerb] = [.press, .increment, .decrement]
        let (pane, mirror) = mirror([node(0, -1, "AXGroup", []), node(1, 0, "AXButton", all), node(2, 0, "AXTextField", all),
                                     node(3, 0, "AXStaticText", all), node(4, 0, "AXSlider", all)], stableIDs: false)
        let names = try (1...4).map { try #require(mirror.element($0)).accessibilityActionNames().map(\.rawValue) }
        #expect(names == [["AXPress"], [], [], ["AXIncrement", "AXDecrement"]])
        withExtendedLifetime(pane) {}
    }

    @Test func aPasswordFieldShowsNoValueWhateverTheHelperSends() {
        var secret = node(2, 1, "AXTextField", [.setValue])
        secret.subrole = "AXSecureTextField"
        secret.value = "hunter2"
        let (pane, mirror) = mirror([node(1, -1), secret])
        #expect(mirror.element(2)?.accessibilityValue() == nil)
        #expect(mirror.treeReport.allSatisfy { $0["value"] as? String == "" })
        withExtendedLifetime(pane) {}
    }

    /// An assistive app holds an element while the tree changes: it is the same control or none, never another.
    @Test func aHeldElementEndsWithItsControl() {
        let (pane, mirror) = mirror([node(1, -1), node(2, 1, label: "Delete A"), node(3, 1, label: "Delete B")])
        let a = mirror.element(2), b = mirror.element(3)
        mirror.update([node(1, -1), node(3, 1, label: "Delete B, renamed"), node(4, 1, label: "Delete C")], in: pane)
        #expect(a?.pane == nil && a?.accessibilityParent() == nil && a?.accessibilityActionNames() == [] && a?.accessibilityPerformPress() == false)
        #expect(mirror.element(3) === b && b?.accessibilityLabel() == "Delete B, renamed")
        #expect(mirror.element(4) !== a)
    }

    /// An older helper's ids are places: from the first place that changed on, an id may be another control.
    @Test func aHeldElementOfAnOlderHelperEndsWhereTheTreeChanged() {
        let (pane, mirror) = mirror([node(0, -1), node(1, label: "Add"), node(2, label: "Delete A"), node(3, label: "Delete B")], stableIDs: false)
        let add = mirror.element(1), a = mirror.element(2)
        mirror.update([node(0, -1), node(1, label: "Add"), node(2, label: "Delete B")], stableIDs: false, in: pane)
        #expect(mirror.element(1) === add)
        #expect(mirror.element(2) !== a && a?.accessibilityPerformPress() == false && a?.pane == nil)
        // A value alone moves no control: the field an assistive app holds goes on.
        let second = mirror.element(2)
        var valued = node(2, label: "Delete B")
        valued.value = "typed"
        mirror.update([node(0, -1), node(1, label: "Add"), valued], stableIDs: false, in: pane)
        #expect(mirror.element(2) === second)
    }

    @Test func aPointFindsTheFrontControlThere() {
        let (pane, mirror) = mirror([
            node(1, -1, "AXGroup", [], at: NSRect(x: 0, y: 0, width: 400, height: 300)),
            node(2, 1, at: NSRect(x: 10, y: 10, width: 80, height: 20)),
            node(3, 1, "AXScrollArea", [], at: NSRect(x: 0, y: 100, width: 200, height: 100)),
            node(4, 3, "AXGroup", [], at: NSRect(x: 0, y: -100, width: 200, height: 600)),
            node(5, 4, at: NSRect(x: 0, y: 120, width: 80, height: 20)), node(6, 4, at: NSRect(x: 10, y: 10, width: 80, height: 20)),
            node(7, 1, "AXGroup", [], at: NSRect(x: 0, y: 0, width: 400, height: 90)),
            node(8, 7, at: NSRect(x: 300, y: 10, width: 50, height: 20)),
        ])
        func hit(_ x: CGFloat, _ y: CGFloat) -> Int? { mirror.element(at: NSPoint(x: x, y: y))?.node.id }
        #expect(hit(50, 20) == 2)  // under a later group with nothing of its own there; not row 6, scrolled away
        #expect(hit(320, 20) == 8)
        #expect(hit(40, 130) == 5)
        #expect(hit(150, 180) == 4)
        #expect(hit(250, 250) == nil)
        withExtendedLifetime(pane) {}
    }

    private func sent(_ helper: Session.StandInHelper) -> [RemoteLayerMessage.AccessibilityAction] {
        helper.messages.compactMap { if case .accessibilityAction(let action) = $0 { action } else { nil } }
    }

    @Test func focusBringsTheKeyboardToThePaneAndASetValueDoesNot() async throws {
        let (session, helper, window) = try await Session.running(Session.StandInLauncher())
        defer { window.close() }
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 50))  // the view beside the pane that had the keyboard
        window.contentView?.addSubview(terminal)
        window.makeFirstResponder(terminal)
        var field = node(2, 1, "AXTextField", [.focus, .setValue])
        helper.send(.accessibilityTree(.init(nodes: [node(1, -1, "AXGroup", []), field], stableIDs: true)))
        try await Session.until { session.view.accessibility.element(2) != nil }
        let element = try #require(session.view.accessibility.element(2))

        element.setAccessibilityValue("typed for you")
        element.setAccessibilityValue(String(repeating: "x", count: RemoteLayerAccessibilityElement.maxValue + 1))
        try await Session.until { sent(helper).count == 1 }
        #expect(sent(helper).first?.verb == .setValue && sent(helper).first?.value == "typed for you" && sent(helper).first?.id == 2)
        #expect(window.firstResponder === terminal)

        element.setAccessibilityFocused(true)
        #expect(window.firstResponder === session.view)
        try await Session.until { sent(helper).last?.verb == .focus }
        #expect(sent(helper).count == 2)
        #expect(session.view.accessibilityFocusedUIElement as? RemoteLayerPaneView === session.view)
        field.focused = true
        helper.send(.accessibilityTree(.init(nodes: [node(1, -1, "AXGroup", []), field], stableIDs: true)))
        try await Session.until { element.isAccessibilityFocused() }
        #expect(session.view.accessibilityFocusedUIElement as? RemoteLayerAccessibilityElement === element)
        window.makeFirstResponder(terminal)
        #expect(!element.isAccessibilityFocused())
    }

    @Test func aBuildInPreviewReadsAndTakesNothing() async throws {
        let (session, helper, window) = try await Session.running(Session.StandInLauncher(preview: RemoteLayerPanePreviewTests.build))
        defer { window.close() }
        window.makeFirstResponder(nil)
        helper.send(.accessibilityTree(.init(nodes: [node(1, -1), node(2, 1, "AXTextField", [.press, .focus, .setValue])], stableIDs: true)))
        try await Session.until { session.view.accessibility.element(2) != nil }
        let element = try #require(session.view.accessibility.element(2))
        #expect(element.accessibilityIdentifier() == "id-2")
        #expect(element.accessibilityActionNames() == [] && !element.accessibilityIsAttributeSettable(.value) && !element.accessibilityPerformPress())
        element.setAccessibilityValue("x")
        element.setAccessibilityFocused(true)
        #expect(window.firstResponder !== session.view)
        try await Task.sleep(for: .milliseconds(100)) // test: proves nothing arrives
        #expect(sent(helper).isEmpty)
    }
}

@objc(CmuxNextRemoteLayerRaisingCoder)
nonisolated private final class RemoteLayerRaisingCoder: NSObject, NSCoding {
    private let work: () -> Void

    init(_ work: @escaping () -> Void) { self.work = work }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) { work() }
}
