import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Testing

/// When assistive apps get the helper's own elements in the pane, and when cmux's copy of them: a build in Preview is
/// read and never acted on, and a helper that hangs must not keep the app that reads cmux waiting.
@MainActor @Suite(.serialized)
struct RemoteLayerOwnElementTests {
    typealias Session = RemoteLayerPaneSessionTests

    /// The stand-in helper runs in this process, so an element of it is one of ours.
    private let view = NSView()

    private func element(of pid: pid_t = getpid()) throws -> RemoteLayerMessage {
        var token = try #require(RemoteLayerRemoteElement.token(for: view))
        withUnsafeBytes(of: pid) { token.replaceSubrange(token.startIndex..<token.startIndex + 4, with: $0) }
        return .accessibilityElement(.init(token: token))
    }

    private func isOwn(_ session: RemoteLayerPaneSession) -> Bool {
        let children = session.view.accessibilityChildren() ?? []
        return children.count == 1 && (children[0] as? NSObject)?.className == "NSAccessibilityRemoteUIElement"
    }

    /// A running helper with one button in the tree it sends.
    private func running(_ launcher: Session.StandInLauncher = .init(), clock: any Clock<Duration> = ContinuousClock())
        async throws -> (RemoteLayerPaneSession, Session.StandInHelper, NSWindow) {
        let (session, helper, window) = try await Session.running(launcher, clock: clock)
        helper.send(.accessibilityTree(.init(nodes: [.init(id: 1, parent: -1, role: "AXGroup", x: 0, y: 0, width: 480, height: 320),
                                                     .init(id: 2, parent: 1, role: "AXButton", label: "Add", x: 0, y: 0, width: 80, height: 30, actions: [.press])],
                                             stableIDs: true)))
        try await Session.until { session.view.accessibility.count == 2 }
        return (session, helper, window)
    }

    private func answer(_ helper: Session.StandInHelper, _ session: RemoteLayerPaneSession) async throws {
        helper.send(.ack(.init(seq: session.sentSeq)))
        try await Session.until { session.ackedSeq == session.sentSeq }
    }

    @Test func aHelperThatGivesItsElementIsReadDirectly() async throws {
        let (session, helper, window) = try await running()
        defer { window.close() }
        try await Session.until { helper.messages.contains { $0.type == "axHost" } }
        let numbers = helper.messages.compactMap {
            switch $0 {
            case .accessibilityHost(let host), .surface(_, .accessibilityHost(let host)): host.windowNumber
            default: nil
            }
        }
        #expect(numbers.last == window.windowNumber, "a client is told the helper's elements are in this window")
        // An older helper never answers: cmux's copy stays.
        #expect(!isOwn(session) && (session.view.accessibilityChildren()?.first as? RemoteLayerAccessibilityElement)?.node.id == 2)
        helper.send(try element())
        try await Session.until { isOwn(session) }
        #expect(session.report["ax_own_elements"] as? Bool == true)
        // `cmux helper tree` reads the copy, which goes on.
        #expect(session.view.accessibility.treeReport.count == 2)
        // The helper's picture goes, and its elements with it.
        helper.send(.context(.init(id: 0)))
        try await Session.until { !isOwn(session) }
    }

    /// A covered or minimized window, or one on another desktop: any app's elements are there to read and act on.
    /// Another tab of the pane is not.
    @Test func aCoveredPaneKeepsItsElementsAndTheirPlace() async throws {
        let (session, helper, window) = try await running()
        defer { window.close() }
        helper.send(try element())
        try await Session.until { isOwn(session) }
        func places() -> [Double] {
            helper.messages.compactMap {
                switch $0 {
                case .geometry(let place), .surface(_, .geometry(let place)): place.screenX
                default: nil
                }
            }
        }
        session.surfaceHidden = true
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 30, y: window.frame.minY))
        let sent = places().count
        #expect(isOwn(session) && isOwn(session))
        try await Session.until { places().count == sent + 1 }
        let left = Double(window.convertToScreen(session.view.convert(session.view.bounds, to: nil)).minX)
        #expect(abs(try #require(places().last) - left) < 0.01)
        session.view.isHidden = true
        #expect(!isOwn(session))
    }

    /// A tool that holds an element asks the helper for its place, and cmux hears nothing: with the window moved, it
    /// got the old place until something read the pane again, and its click pressed another control (2026-12-22).
    @Test(arguments: [false, true]) func aMovedPaneTellsTheHelperItsPlaceWithNobodyReading(covered: Bool) async throws {
        let (session, helper, window) = try await running()
        defer { window.close() }
        helper.send(try element())
        try await Session.until { isOwn(session) }
        // One that owes an answer for 3 s is not responding: it has no element in cmux's tree, and is told no place.
        try await answer(helper, session)
        let box = NSView(frame: window.contentView?.bounds ?? .zero)
        window.contentView?.addSubview(box)
        box.addSubview(session.view)
        session.surfaceHidden = covered
        func told() -> Bool {
            let place = helper.messages.compactMap {
                switch $0 {
                case .hello(let hello), .surface(_, .hello(let hello)): hello.geometry
                case .geometry(let place), .surface(_, .geometry(let place)): place
                default: nil
                }
            }.last
            let now = window.convertToScreen(session.view.convert(session.view.bounds, to: nil))
            return place.map { abs($0.screenX - now.minX) < 0.01 && abs($0.screenY - now.minY) < 0.01 } ?? false
        }
        try await Session.until { told() }  // from `hello`: the pane did not move
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 30, y: window.frame.minY + 20))
        #expect(!told())
        try await Session.until { told() }
        box.setFrameOrigin(NSPoint(x: 40, y: 0))  // as a sidebar that opens moves it, its size the same
        #expect(!told())
        try await Session.until { told() }
    }

    @Test func anElementOfAThirdProcessIsNotShown() async throws {
        let (session, helper, window) = try await running()
        defer { window.close() }
        helper.send(try element(of: getppid()))
        helper.send(.title(.init(text: "after")))
        try await Session.until { session.tabTitle == "after" }
        #expect(session.view.helperElement == nil && !isOwn(session))
    }

    @Test func aBuildInPreviewIsReadAsACopyAndGetsNoKeyboard() async throws {
        let (session, helper, window) = try await running(.init(preview: RemoteLayerPanePreviewTests.build))
        defer { window.close() }
        helper.send(try element())
        helper.send(.accessibilityFocus)
        try await Session.until { session.view.helperElement != nil }
        #expect(!isOwn(session) && window.firstResponder !== session.view)
        session.usePreviewedBuild()
        #expect(isOwn(session))
    }

    @Test func aFocusedElementBringsTheKeyboardToThePane() async throws {
        let (session, helper, window) = try await running()
        defer { window.close() }
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 50))
        window.contentView?.addSubview(terminal)
        window.makeFirstResponder(terminal)
        // Only for elements an assistive app got from this pane.
        helper.send(.accessibilityFocus)
        helper.send(try element())
        try await Session.until { isOwn(session) }
        #expect(window.firstResponder === terminal)
        helper.send(.accessibilityFocus)
        try await Session.until { window.firstResponder === session.view }
        #expect((session.view.accessibilityFocusedUIElement as? NSObject)?.className == "NSAccessibilityRemoteUIElement")
        try await Session.until { helper.messages.contains(.focus(.init(focused: true))) }
    }

    /// A client that asks for the focus first waits on the helper before it reads any children (CuaDriver, 2026-12-22:
    /// cmux noticed a frozen helper only after 7 s).
    @Test func aReadOfTheFocusAsksWhetherTheHelperAnswers() async throws {
        let (session, helper, window) = try await running()
        defer { window.close() }
        helper.send(try element())
        try await Session.until { isOwn(session) }
        window.makeFirstResponder(session.view)
        try await answer(helper, session)
        let sent = session.sentSeq
        #expect((session.view.accessibilityFocusedUIElement as? NSObject)?.className == "NSAccessibilityRemoteUIElement")
        #expect(session.sentSeq == sent + 1)
    }

    /// A client's requests go to the helper, past cmux: only the read of the pane shows cmux that one is coming.
    @Test func aReadFindsAHelperThatHangsAndTheCopyTakesOver() async throws {
        let clock = ManualClock()
        let (session, helper, window) = try await running(clock: clock)
        defer { window.close() }
        helper.send(try element())
        try await Session.until { session.view.helperElement != nil }
        try await Session.until { helper.messages.contains { $0.type == "ping" } }
        try await answer(helper, session)
        let sent = session.sentSeq
        #expect(isOwn(session) && isOwn(session))
        #expect(session.sentSeq == sent + 1, "one ping while the helper owes an answer")
        // It answered and froze right after: the next read asks again at once, or it waits and cmux never hears of it.
        try await answer(helper, session)
        #expect(isOwn(session))
        #expect(session.sentSeq == sent + 2)
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneSession.hangTimeout)
        try await Session.until { session.phase == .notResponding }
        #expect(!isOwn(session) && session.view.accessibilityChildren()?.count == 1)
        helper.send(.ack(.init(seq: session.sentSeq)))
        try await Session.until { isOwn(session) }
    }
}
