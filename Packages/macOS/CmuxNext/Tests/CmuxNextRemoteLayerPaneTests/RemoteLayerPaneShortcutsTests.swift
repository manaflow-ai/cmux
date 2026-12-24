import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Foundation
import Testing

/// A helper app takes cmux's shortcuts only on the person's word (PROTOCOL.md, "cmux's shortcuts"): off by default,
/// asked on cmux's card, kept with the helper's entry, theirs to take back, and in force only while that helper runs
/// in a pane whose view has the keyboard. Option-Command-Return always gives them back.
@MainActor @Suite(.serialized)
struct RemoteLayerPaneShortcutsTests {
    typealias Session = RemoteLayerPaneSessionTests
    typealias Card = RemoteLayerControlMethodsTests.Card

    /// Apple's `/bin/sleep`: signed, and sealed as a file on every Mac.
    static let signed = RemoteLayerHelperApprovalTests.signed
    static let key = "local-page:remote-layer:KEYS"

    /// Panes whose list holds `/bin/sleep` as a helper the person added, kept in `storage`.
    static func panes(storage: RemoteLayerHelperApprovals.Storage = .memory()) async throws -> (RemoteLayerPanes, RemoteLayerAddedHelper) {
        let approvals = RemoteLayerHelperApprovals(storage: storage)
        let entry = try await approvals.add(RemoteLayerCode.file(signed).get().signer, name: "Sleep")
        return (RemoteLayerPanes(approvals: approvals), entry)
    }

    /// A view the keyboard can go to instead of the pane.
    final class Elsewhere: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// A pane of `panes`, made as the app makes it, whose stand-in helper runs: `sealed` is what its launch read. The
    /// helper acknowledges cmux's input (`answers`), so it never reads as not responding.
    static func pane(_ panes: RemoteLayerPanes, sealed: RemoteLayerAddedHelper?, preview: RemoteLayerHelperSigner? = nil, key: String = key,
                     answers: Bool = true) async throws -> (RemoteLayerPaneSession, Session.StandInLauncher, NSWindow) {
        let launcher = Session.StandInLauncher(preview: preview, sealed: sealed)
        panes.standInLauncher = launcher
        panes.prepare(key, source: Session.source)
        let session = panes.session(for: key)
        let window = Session.host(session)
        try await Session.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await Session.until { helper.messages.contains { $0.type == "hello" } }
        if answers { helper.send(.ack(.init(seq: 1_000_000))) }
        helper.send(.ready(.init(pid: 42, name: "Sleep")))
        helper.send(.context(.init(id: 77)))
        try await Session.until { session.phase == .running }
        return (session, launcher, window)
    }

    /// The person's Allow on the card for the helper `entry`.
    static func allow(_ panes: RemoteLayerPanes, _ entry: RemoteLayerAddedHelper) async throws {
        let card = Card(panes, answer: .added)
        guard case .allowed(let kept, already: false) = await panes.allowShortcuts(entry.id, requester: .cmuxTerminal) else {
            Issue.record("the person's Allow did not let \(entry.id) take the shortcuts")
            return
        }
        #expect(kept.takesShortcuts == true)
        #expect(card.shown.count == 1)
    }

    // MARK: Off by default

    @Test func cmuxKeepsItsShortcutsUntilThePersonSaysOtherwise() async throws {
        let (panes, entry) = try await Self.panes()
        #expect(entry.takesShortcuts == nil)
        #expect(!panes.approvals.letsTakeShortcuts(entry))
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        #expect(window.makeFirstResponder(session.view))
        #expect(session.shortcutsState == .cmux)
        #expect(!session.takesShortcuts)
        #expect(!session.view.takesShortcuts)
        #expect(session.view.topBar.isHidden)
        #expect(session.report["shortcuts"] as? String == "cmux")
        #expect(session.report["takes_shortcuts"] as? Bool == false)
        #expect(RemoteLayerHelperApprovals.json(entry)["takes_shortcuts"] as? Bool == false)
        window.close()
    }

    /// A session no app list is bound to (none of the app's panes) never hands them over, whatever its launch read.
    @Test func aPaneWithNoWordOfThePersonsNeverTakesThem() async throws {
        var entry = RemoteLayerAddedHelper(signer: try RemoteLayerCode.file(Self.signed).get().signer, name: "Sleep")
        entry.takesShortcuts = true
        let (session, _, window) = try await Session.running(Session.StandInLauncher(sealed: entry))
        #expect(window.makeFirstResponder(session.view))
        #expect(session.shortcutsState == .cmux)
        #expect(!session.takesShortcuts)
        window.close()
    }

    // MARK: Only the person turns it on

    /// Asking is all a program can do: unanswered, declined or timed out, the helper has nothing, and a repeat of a
    /// declined question is refused with no card.
    @Test func askingGivesNothingWithoutThePersonsAllow() async throws {
        let (panes, entry) = try await Self.panes()
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        #expect(window.makeFirstResponder(session.view))
        for said in [RemoteLayerApprovalAnswer.timedOut, .declined] {
            let card = Card(panes, answer: said)
            guard case .refused(_, said) = await panes.allowShortcuts(entry.id, requester: .outsideCmux("node")) else {
                Issue.record("\(said) let the helper take the shortcuts")
                return
            }
            #expect(card.shown.map(\.shortcuts) == [true])
            #expect(!session.takesShortcuts)
        }
        let card = Card(panes, answer: .added)
        guard case .refused(_, .declinedRecently) = await panes.allowShortcuts(entry.id, requester: .outsideCmux("node")) else {
            Issue.record("a program's repeat of a declined question was asked again")
            return
        }
        #expect(card.shown.isEmpty)
        #expect(await panes.approvals.all().first?.takesShortcuts == nil)
        let reply = RemoteLayerControlMethods.shortcutsReply(.refused(entry, .declinedRecently), query: entry.id)
        #expect(reply["code"] as? String == "declined")
        #expect(reply["allowed"] as? Bool == false)
        window.close()
    }

    /// Nothing the helper sends hands it the shortcuts: the protocol has no message for it, and the ones it has
    /// (its name, its title, its text state, an error, an unknown message) leave cmux's shortcuts with cmux.
    @Test func nothingTheHelperSendsTurnsItOn() async throws {
        let (panes, entry) = try await Self.panes()
        let (session, launcher, window) = try await Self.pane(panes, sealed: entry)
        #expect(window.makeFirstResponder(session.view))
        let helper = try #require(launcher.helpers.first)
        helper.send(.ready(.init(pid: 42, name: "takesShortcuts")))
        helper.send(.textState(.init(accepts: true)))
        helper.send(.error(.init(message: "shortcuts", fatal: false)))
        helper.write("{\"type\":\"shortcuts\",\"takes\":true,\"allow\":true}\n")
        helper.send(.title(.init(text: "done")))
        try await Session.until { session.title == "done" || session.phase != .running }
        #expect(session.shortcutsState == .cmux)
        #expect(!session.takesShortcuts)
        #expect(await panes.approvals.all().first?.takesShortcuts == nil)
        window.close()
    }

    /// The card says what changes and how to get out, and only the person's own click answers its Allow.
    @Test func theCardDisclosesWhatChangesAndTheWayBack() async throws {
        let (panes, entry) = try await Self.panes()
        let card = Card(panes, answer: .declined)
        _ = await panes.allowShortcuts(entry.id, requester: .insideCmux("claude"))
        let request = try #require(card.shown.first)
        #expect(request.shortcuts)
        #expect(request.signer.path == Self.signed)
        let spec = RemoteLayerApprovalPrompt.spec(request)
        #expect(spec.title == RemoteLayerStrings.shortcutsTitle("Sleep"))
        #expect(spec.lines == [RemoteLayerStrings.approvalAskedInside("claude"), RemoteLayerStrings.shortcutsChanges("Sleep"),
                               RemoteLayerStrings.shortcutsWayOut(key: "⌥⌘↩")])
        #expect(spec.lines[1].contains("⌘W"))
        #expect(spec.lines[2].contains(RemoteLayerShortcutsReturnKey.symbols))
        let allow = try #require(spec.buttons.first { $0.id == RemoteLayerApprovalPrompt.addID })
        #expect(allow.personOnly)
        #expect(allow.title == RemoteLayerStrings.shortcutsAllow)
        #expect(spec.buttons.contains { $0.id == RemoteLayerApprovalPrompt.notNowID && !$0.personOnly })
    }

    // MARK: Which code

    /// The person's word reaches only a helper they added whose code is sealed.
    @Test func onlyAnAddedSealedHelperCanBeAllowed() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals)
        let signed = RemoteLayerCode.file(Self.signed)
        #expect(launcher.sealedHelper(signed) == nil)  // not added
        let entry = try await approvals.add(signed.get().signer, name: "Sleep")
        #expect(launcher.sealedHelper(signed) == entry)
        #expect(launcher.sealedHelper(.failure(.unsigned("/tmp/x"))) == nil)
        // Added, but macOS does not keep its process to its signer's code: shown on the person's word for one start.
        let plain = try RemoteLayerSealedHelperTests.helper("plain", options: [])
        let unsealed = try await approvals.add(RemoteLayerCode.file(plain).get().signer, name: "Plain")
        #expect(launcher.sealedHelper(RemoteLayerCode.file(plain)) == nil)
        let panes = RemoteLayerPanes(approvals: approvals)
        let card = Card(panes, answer: .added)
        guard case .notSealed = await panes.allowShortcuts(unsealed.id, requester: .cmuxTerminal) else {
            Issue.record("a helper whose code is not sealed was asked about")
            return
        }
        guard case .notAdded = await panes.allowShortcuts("/Applications/No Such Helper.app", requester: .cmuxTerminal) else {
            Issue.record("code the person has not added was asked about")
            return
        }
        #expect(card.shown.isEmpty)
        #expect(RemoteLayerControlMethods.shortcutsReply(.notSealed(unsealed, why: "why"), query: "q")["code"] as? String == "not_sealed")
        #expect(RemoteLayerControlMethods.shortcutsReply(.notAdded, query: "q")["code"] as? String == "not_found")
        // A card withdrawn before the person answered (its asker went away) grants nothing and says so.
        let withdrawn = RemoteLayerControlMethods.shortcutsReply(.refused(unsealed, .withdrawn), query: "q")
        #expect(withdrawn["code"] as? String == "withdrawn" && withdrawn["allowed"] as? Bool == false)
    }

    /// With the person's word kept for the helper, a pane running other code (not sealed: no helper read at its launch;
    /// or a build in Preview) still leaves the shortcuts with cmux.
    @Test func codeThePersonsWordIsNotAboutNeverTakesThem() async throws {
        let (panes, entry) = try await Self.panes()
        try await Self.allow(panes, entry)
        let (unsealed, _, first) = try await Self.pane(panes, sealed: nil, key: Self.key + "1")
        #expect(first.makeFirstResponder(unsealed.view))
        #expect(!unsealed.takesShortcuts)
        let (previewed, _, second) = try await Self.pane(panes, sealed: entry, preview: RemoteLayerPanePreviewTests.build, key: Self.key + "2")
        #expect(second.makeFirstResponder(previewed.view))
        #expect(previewed.shortcutsState == .cmux)
        #expect(!previewed.takesShortcuts)
        first.close()
        second.close()
    }

    // MARK: In force only with the keyboard, in a running helper

    @Test func theHelperHasThemOnlyWhileItsPaneHasTheKeyboard() async throws {
        let (panes, entry) = try await Self.panes()
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        try await Self.allow(panes, entry)
        #expect(session.shortcutsState == .helper)
        #expect(!session.view.topBar.isHidden, "the bar shows while the helper may take them")
        #expect(!session.takesShortcuts, "the pane does not have the keyboard")
        #expect(window.makeFirstResponder(session.view))
        #expect(session.takesShortcuts)
        #expect(session.view.takesShortcuts)
        #expect(session.report["takes_shortcuts"] as? Bool == true)
        #expect(session.report["shortcuts"] as? String == "helper")
        // The keyboard goes elsewhere in the window (another pane, a field).
        let other = Elsewhere(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
        window.contentView?.addSubview(other)
        #expect(window.makeFirstResponder(other))
        #expect(!session.takesShortcuts)
        #expect(window.makeFirstResponder(session.view))
        #expect(session.takesShortcuts)
        // The tab's view leaves the window (its tab closed or moved away).
        session.view.removeFromSuperview()
        #expect(!session.takesShortcuts)
        window.close()
    }

    @Test func aCrashAnExitAHangOrAClosedTabGivesThemBack() async throws {
        let (panes, entry) = try await Self.panes()
        try await Self.allow(panes, entry)
        // A crash.
        let (crashed, crashLauncher, first) = try await Self.pane(panes, sealed: entry, key: Self.key + "1")
        #expect(first.makeFirstResponder(crashed.view))
        #expect(crashed.takesShortcuts)
        crashLauncher.exit(.signaled(SIGSEGV))
        try await Session.until { if case .ended(_, true) = crashed.phase { true } else { false } }
        #expect(!crashed.takesShortcuts)
        #expect(crashed.shortcutsState == .cmux)
        #expect(crashed.view.topBar.isHidden)
        // A clean exit.
        let (quit, quitLauncher, second) = try await Self.pane(panes, sealed: entry, key: Self.key + "2")
        #expect(second.makeFirstResponder(quit.view))
        #expect(quit.takesShortcuts)
        quitLauncher.exit(.exited(0))
        try await Session.until { if case .ended(_, false) = quit.phase { true } else { false } }
        #expect(!quit.takesShortcuts)
        // The tab closes.
        let (closed, _, third) = try await Self.pane(panes, sealed: entry, key: Self.key + "3")
        #expect(third.makeFirstResponder(closed.view))
        #expect(closed.takesShortcuts)
        panes.close(Self.key + "3")
        #expect(!closed.takesShortcuts)
        #expect(closed.shortcutsState == .cmux)
        for window in [first, second, third] { window.close() }
    }

    /// A helper that stops answering has a picture but takes no key: cmux's shortcuts work, so the person can close it.
    @Test func aHelperThatIsNotRespondingGivesThemBack() async throws {
        let (panes, entry) = try await Self.panes()
        try await Self.allow(panes, entry)
        let (session, launcher, window) = try await Self.pane(panes, sealed: entry, answers: false)
        #expect(window.makeFirstResponder(session.view))
        let helper = try #require(launcher.helpers.first)
        // The stand-in acknowledges nothing, so the first ping's hang check ends unanswered.
        try await Session.until { session.phase == .notResponding }
        #expect(!session.takesShortcuts)
        #expect(session.view.topBar.isHidden)
        helper.send(.ack(.init(seq: session.sentSeq)))
        try await Session.until { session.phase == .running }
        #expect(session.takesShortcuts)
        window.close()
    }

    // MARK: The way back

    @Test func theReturnKeyIsOptionCommandReturnAlone() {
        typealias Key = RemoteLayerShortcutsReturnKey
        #expect(Key.matches(keyCode: 36, modifiers: [.option, .command]))
        #expect(Key.matches(keyCode: 36, modifiers: [.option, .command, .capsLock]))
        #expect(!Key.matches(keyCode: 36, modifiers: [.command]))
        #expect(!Key.matches(keyCode: 36, modifiers: [.option]))
        #expect(!Key.matches(keyCode: 36, modifiers: [.option, .command, .shift]))
        #expect(!Key.matches(keyCode: 36, modifiers: [.option, .command, .control]))
        #expect(!Key.matches(keyCode: 13, modifiers: [.option, .command]))
    }

    @Test func takingThemBackHoldsUntilTheKeyboardNextComesOrResume() async throws {
        let (panes, entry) = try await Self.panes()
        try await Self.allow(panes, entry)
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        let bar = try #require(session.view.topBar as? RemoteLayerShortcutsBar)
        #expect(window.makeFirstResponder(session.view))
        #expect(bar.state == .helper)
        #expect(bar.resume.isHidden)
        #expect(bar.label.stringValue.contains(RemoteLayerShortcutsReturnKey.symbols))
        #expect(session.view.returnShortcuts())
        #expect(!session.takesShortcuts)
        #expect(session.shortcutsState == .returned)
        #expect(session.report["shortcuts"] as? String == "returned")
        #expect(bar.state == .returned)
        #expect(!bar.isHidden)
        #expect(!bar.resume.isHidden)
        #expect(session.view.returnShortcuts(), "a second press is cmux's too, never the helper's")
        #expect(session.shortcutsState == .returned)
        // Typing and clicking in the pane keeps them with cmux; the person's word is still kept.
        #expect(!session.takesShortcuts)
        #expect(panes.approvals.letsTakeShortcuts(entry))
        // Resume on the bar.
        bar.resume.performClick(nil)
        #expect(session.takesShortcuts)
        // Taken back again, then the keyboard leaves and comes back.
        #expect(session.returnShortcuts())
        #expect(window.makeFirstResponder(nil))
        #expect(!session.takesShortcuts)
        #expect(window.makeFirstResponder(session.view))
        #expect(session.takesShortcuts)
        window.close()
    }

    // MARK: Kept, and taken back

    @Test func thePersonsWordIsKeptAcrossRelaunchesAndTakenBack() async throws {
        let storage = RemoteLayerHelperApprovals.Storage.memory()
        let (panes, entry) = try await Self.panes(storage: storage)
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        #expect(window.makeFirstResponder(session.view))
        try await Self.allow(panes, entry)
        #expect(session.takesShortcuts)
        panes.approvals.waitForSaves()
        // A relaunch reads the list again.
        let relaunched = RemoteLayerHelperApprovals(storage: storage)
        let kept = try #require(await relaunched.all().first)
        #expect(kept.takesShortcuts == true)
        #expect(relaunched.letsTakeShortcuts(entry))
        #expect(RemoteLayerHelperApprovals.json(kept)["takes_shortcuts"] as? Bool == true)
        // Allowed already: no second card.
        let card = Card(panes, answer: nil)
        guard case .allowed(_, already: true) = await panes.allowShortcuts(entry.id, requester: .cmuxTerminal) else {
            Issue.record("an allowed helper was asked about again")
            return
        }
        #expect(card.shown.isEmpty)
        // Taken back: cmux has its shortcuts at once, the bar goes, and the list says so after a relaunch.
        let revoked = try #require(await panes.revokeShortcuts(entry.id))
        #expect(revoked.revoked)
        #expect(revoked.helper.takesShortcuts == nil)
        #expect(!session.takesShortcuts)
        #expect(session.shortcutsState == .cmux)
        #expect(session.view.topBar.isHidden)
        panes.approvals.waitForSaves()
        #expect(await RemoteLayerHelperApprovals(storage: storage).all().first?.takesShortcuts == nil)
        #expect(try #require(await panes.revokeShortcuts(entry.id)).revoked == false)
        #expect(await panes.revokeShortcuts("no such helper") == nil)
        window.close()
    }

    @Test func stopAllowingOnTheBarTakesThePersonsWordBack() async throws {
        let (panes, entry) = try await Self.panes()
        try await Self.allow(panes, entry)
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        let bar = try #require(session.view.topBar as? RemoteLayerShortcutsBar)
        #expect(window.makeFirstResponder(session.view))
        #expect(session.takesShortcuts)
        bar.stop.performClick(nil)
        try await Session.until { !session.takesShortcuts }
        try await Session.until { bar.isHidden }
        #expect(await panes.approvals.all().first?.takesShortcuts == nil)
        window.close()
    }

    /// Removing the helper, or adding or using other code of it, leaves nothing of the person's word: it was for the
    /// code they had then.
    @Test func removingOrChangingTheHelperDropsThePersonsWord() async throws {
        let (panes, entry) = try await Self.panes()
        try await Self.allow(panes, entry)
        let (session, _, window) = try await Self.pane(panes, sealed: entry)
        #expect(window.makeFirstResponder(session.view))
        #expect(session.takesShortcuts)
        // Removed: the running pane loses them at the next key, before its tab restarts.
        #expect(await panes.approvals.remove(entry.id) != nil)
        #expect(!session.takesShortcuts)
        // Added again: a new entry, without their word.
        let signer = try RemoteLayerCode.file(Self.signed).get().signer
        let again = await panes.approvals.add(signer, name: "Sleep")
        #expect(again.takesShortcuts == nil)
        #expect(!session.takesShortcuts)
        // A rebuild the person chose to use (a helper built on this Mac): their word does not move to it.
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let built = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "a", count: 40), path: "/tmp/stand-in")
        let first = await approvals.add(built, name: "Stand In")
        #expect(await approvals.setTakesShortcuts(true, id: first.id)?.takesShortcuts == true)
        #expect(approvals.letsTakeShortcuts(first))
        var rebuilt = built
        rebuilt.cdhash = String(repeating: "b", count: 40)
        rebuilt.cdhashes = [rebuilt.cdhash]
        let moved = try #require(await approvals.retrust(rebuilt))
        #expect(moved.takesShortcuts == nil)
        #expect(!approvals.letsTakeShortcuts(first))
        // And were it allowed again, a pane still running the old build is not the code the word is about.
        #expect(await approvals.setTakesShortcuts(true, id: moved.id) != nil)
        #expect(!approvals.letsTakeShortcuts(first))
        #expect(approvals.letsTakeShortcuts(try #require(await approvals.all().first)))
        #expect(await approvals.setTakesShortcuts(true, id: "no.such.helper") == nil)
        // A card answered after the helper moved to another build keeps nothing: the Allow was about the build asked.
        #expect(await approvals.setTakesShortcuts(false, id: moved.id)?.takesShortcuts == nil)
        #expect(await approvals.setTakesShortcuts(true, id: moved.id, asked: first) == nil)
        #expect(!approvals.letsTakeShortcuts(try #require(await approvals.all().first)))
        #expect(await approvals.setTakesShortcuts(true, id: moved.id, asked: moved)?.takesShortcuts == true)
        window.close()
    }

    // MARK: The bar

    /// No height while cmux has its shortcuts as in every pane; shown, its notice wraps beside its buttons at any width.
    @Test(arguments: [CGFloat(300), 520, 1100])
    func theBarShowsWholeAtEveryWidth(width: CGFloat) throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        let bar = RemoteLayerShortcutsBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: host.leadingAnchor), bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                                     bar.topAnchor.constraint(equalTo: host.topAnchor)])
        host.layoutSubtreeIfNeeded()
        #expect(bar.isHidden)
        #expect(bar.frame.height == 0)
        for state in [RemoteLayerShortcutsState.helper, .returned] {
            bar.show(state, name: "A Helper App With A Long Name")
            host.layoutSubtreeIfNeeded()
            #expect(!bar.isHidden)
            #expect(bar.frame.height >= 20)
            let label = bar.label
            let needed = try #require(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 10_000)).height
            #expect(label.frame.height + 0.5 >= needed, "\(state) at \(width)")
            #expect(bar.stop.frame.width + 0.5 >= bar.stop.intrinsicContentSize.width)
            #expect(bar.stop.frame.maxX <= width + 0.5)
            #expect(bar.resume.isHidden == (state == .helper))
        }
        bar.show(.cmux, name: "A Helper")
        host.layoutSubtreeIfNeeded()
        #expect(bar.isHidden)
        #expect(bar.frame.height == 0)
    }
}
