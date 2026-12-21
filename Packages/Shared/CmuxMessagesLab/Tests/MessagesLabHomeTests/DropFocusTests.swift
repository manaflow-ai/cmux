import AppKit
import CmuxHomeCore
import CmuxHomeRender
import Testing
@testable import MessagesLabHome

/// A file or picture dropped on Home (the pane or the field) puts the
/// keyboard in the message box with the caret at the end of the draft, and
/// the window becomes key (Lawrence 2026-10-19: "when i drop in an image or
/// attachment to imessage, i expect to be focused in text input area").
/// Drives a real `ChatController` over a loaded conversation in an
/// offscreen window; the window is never ordered front.
@MainActor @Suite(.serialized) struct DropFocusTests {
    final class NoWake: ChatWakeScheduler {
        func schedule(after seconds: Double, _ action: @escaping @MainActor @Sendable () -> Void) {}
        func cancel() {}
    }

    /// The host's intake: takes what `takes` says and records each board.
    final class Intake: ChatIntents {
        var takes = true
        var taken: [NSPasteboard] = []
        var picks = 0
        func threadMovedByUser() {}
        func messageLink(_ id: ID) -> String? { nil }
        func send() -> String? { nil }
        func react(_ ref: MessagesLabHome.PartRef, _ kind: MessagesLabHome.Reaction.Kind) {}
        var canReact: Bool { false }
        var canReply: Bool { false }
        func pickAttachments() { picks += 1 }
        func takeAttachments(from pasteboard: NSPasteboard) -> Bool {
            guard takes else { return false }
            taken.append(pasteboard)
            return true
        }
        func acceptsAttachments(from pasteboard: NSPasteboard) -> Bool { takes }
        func statusLineClicked(_ rect: CGRect, in view: NSView) {}
        func draftChanged() {}
        func linkTapped(_ ref: MessagesLabHome.PartRef, url: String) {}
        func canCancelSend(_ message: ID) -> Bool { false }
        func cancelSend(_ message: ID) {}
        func canRetrySend(_ message: ID) -> Bool { false }
        func retrySend(_ message: ID) {}
        func deleteFailedSend(_ message: ID) {}
        func openAttachment(_ message: ID, _ attachment: ID) {}
        func toggleVideo(_ ref: MessagesLabHome.PartRef, _ attachment: ID) {}
        func videoState(_ ref: MessagesLabHome.PartRef) -> HomeVideoState { .poster }
        func scrolled() {}
        func rowsPlaced() {}
    }

    struct Pane {
        let window: NSWindow
        let controller: ChatController
        let intake: Intake
        var field: FieldTextView { controller.demo!.compose.textView.view }
        var host: HostView { controller.host }
    }

    static let me = ParticipantID("user_me")
    static let them = ParticipantID("agent_chief")

    /// The pane; `forward` counts the times it asked for its window to become key.
    private func pane(forward: @escaping (NSWindow) -> Void = { _ in }) -> Pane {
        let people = [CmuxHomeCore.Participant(id: Self.me, kind: .human, displayName: "Me"),
                      CmuxHomeCore.Participant(id: Self.them, kind: .agent, displayName: "Chief", agentClass: .chief)]
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let items = (1...4).map { i in
            TranscriptItem(key: IdempotencyKey("k\(i)"), seq: Seq(i), author: i % 2 == 0 ? Self.me : Self.them,
                           parts: [.text("Message number \(i)")], createdAt: base.addingTimeInterval(Double(i)),
                           delivery: .committed, messageID: MessageID("msg_\(i)"))
        }
        let summary = ConversationSummary(id: ConversationID("conv_drop"), title: "Chief", participants: people, lastSeq: 4,
                                          createdAt: base, updatedAt: base, readCursors: [:], readCursorTimes: [:])
        var core = ProjectionCore(me: Self.me)
        let (conv, w) = core.install(ConversationID("conv_drop"), items: items, summary: summary)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let controller = ChatController(host: HostView(frame: NSRect(x: 0, y: 0, width: 600, height: 700)), wake: NoWake())
        window.contentView = controller.host
        controller.install(conv, windowStart: w.start, total: w.total)
        controller.host.layoutSubtreeIfNeeded()
        let intake = Intake()
        controller.intents = intake
        controller.bringWindowForward = forward
        return Pane(window: window, controller: controller, intake: intake)
    }

    private func board() -> NSPasteboard {
        let pb = NSPasteboard.withUniqueName()
        pb.clearContents()
        pb.writeObjects([URL(fileURLWithPath: "/tmp/drop-focus.png") as NSURL])
        return pb
    }

    /// Types `text` into the field as the person would (the draft follows).
    private func type(_ text: String, in p: Pane) {
        p.window.makeFirstResponder(p.field)
        p.field.insertText(text, replacementRange: p.field.selectedRange())
    }

    @Test(arguments: ["transcript", "nothing"])
    func aDropOnThePaneFocusesTheBoxAtTheEndOfTheDraft(from place: String) {
        var forwarded: [NSWindow] = []
        let p = pane { forwarded.append($0) }
        type("Look at this", in: p)
        p.field.setSelectedRange(NSRange(location: 0, length: 0))
        switch place {
        case "transcript": p.window.makeFirstResponder(p.host.scrollView.document)
        default: p.window.makeFirstResponder(nil)
        }
        #expect(p.window.firstResponder !== p.field)
        let pb = board()
        defer { pb.releaseGlobally() }

        #expect(p.controller.takeDrop(pb))

        #expect(p.intake.taken.count == 1 && p.intake.taken.first === pb)
        #expect(p.window.firstResponder === p.field)
        #expect(p.field.string == "Look at this")
        #expect(p.field.selectedRange() == NSRange(location: ("Look at this" as NSString).length, length: 0))
        // The offscreen window is not key: the drop asks for it to come forward.
        #expect(forwarded.count == 1 && forwarded.first === p.window)
    }

    @Test func aDropOnTheFieldGoesToTheIntakeNotIntoTheText() {
        let p = pane()
        type("Draft", in: p)
        let pb = board()
        defer { pb.releaseGlobally() }

        #expect(p.field.onDropPasteboard(pb))

        #expect(p.intake.taken.count == 1)
        #expect(p.field.string == "Draft")
        #expect(p.window.firstResponder === p.field)
    }

    /// The person was typing in the box: a drop keeps their caret where it is.
    @Test func aFocusedBoxKeepsItsCaret() {
        let p = pane()
        type("Hello world", in: p)
        p.field.setSelectedRange(NSRange(location: 5, length: 0))
        let pb = board()
        defer { pb.releaseGlobally() }

        #expect(p.controller.takeDrop(pb))

        #expect(p.window.firstResponder === p.field)
        #expect(p.field.selectedRange() == NSRange(location: 5, length: 0))
        #expect(p.field.string == "Hello world")
    }

    /// The box holds the keyboard by the time the window is asked to come forward. A host whose window,
    /// when it becomes key with no click, gives the keys back to its own last focus target reads the
    /// first responder there: cmux's `ChildPageFocus.keysReturned` gave them to a browser page in another
    /// pane, whose page window took them, and the box stayed first responder of a window that was not
    /// key (Lawrence 2026-11-19: "i just put image here, and i had to click; it did not auto focus on
    /// the text input area"). With the box first, the host's focus already follows it: no page takes
    /// the keys back.
    @Test func theBoxHoldsTheKeyboardBeforeTheWindowComesForward() {
        var heldAtForward: [Bool] = []
        var field: FieldTextView?
        let p = pane { window in heldAtForward.append(field != nil && window.firstResponder === field) }
        field = p.field
        p.window.makeFirstResponder(p.host.scrollView.document)
        let pb = board()
        defer { pb.releaseGlobally() }

        #expect(p.controller.takeDrop(pb))

        #expect(heldAtForward == [true], "the window came forward before the box held the keyboard: \(heldAtForward)")
        #expect(p.window.firstResponder === p.field)
    }

    /// A drop the intake refuses moves nothing: no focus, no window.
    @Test func aRefusedDropLeavesFocusAlone() {
        var forwarded = 0
        let p = pane { _ in forwarded += 1 }
        p.intake.takes = false
        p.window.makeFirstResponder(p.host.scrollView.document)
        let pb = board()
        defer { pb.releaseGlobally() }

        #expect(!p.controller.takeDrop(pb))

        #expect(p.window.firstResponder === p.host.scrollView.document)
        #expect(forwarded == 0)
    }

    /// The file picker's close (chosen or cancelled) uses the same step.
    @Test func afterThePickerTheBoxTakesTheKeyboard() {
        let p = pane()
        p.window.makeFirstResponder(nil)
        p.controller.focusComposeForTyping()
        #expect(p.window.firstResponder === p.field)
        #expect(p.field.selectedRange().location == (p.field.string as NSString).length)
    }

    /// The "+" asks the host through `plusClicked(anchor:)`; a host with no + menu (this one)
    /// gets the file picker, as before.
    @Test func thePlusButtonFallsBackToThePicker() {
        let p = pane()
        p.host.fieldChrome.onPlus()
        #expect(p.intake.picks == 1)
    }

    /// A + menu text row goes in at the caret, replacing the selection, exactly as copied (no
    /// smart quotes), and the draft follows.
    @Test func insertedTextReplacesTheSelectionVerbatim() {
        let p = pane()
        type("Hello world", in: p)
        p.field.setSelectedRange(NSRange(location: 6, length: 5))
        // Typing would curl these quotes and join the dashes; an inserted copy keeps them.
        p.field.isAutomaticQuoteSubstitutionEnabled = true
        p.field.isAutomaticDashSubstitutionEnabled = true
        p.controller.insertIntoCompose("\"there\" -- ok")
        #expect(p.field.string == "Hello \"there\" -- ok")
        #expect(p.controller.store?.state.ui.draft.text == "Hello \"there\" -- ok")
        #expect(p.field.selectedRange() == NSRange(location: (p.field.string as NSString).length, length: 0))
        #expect(p.window.firstResponder === p.field)
    }

    @Test func chiefKeepsShellPunctuationWhenTypingAndRestoresLocalPreferences() async throws {
        let rig = try await HomeChatRig()
        defer { rig.stop() }
        let projection = rig.view.projection
        let field = try #require(rig.view.controller.demo?.compose.textView.view)
        let chief = try #require(projection.shownSummary)
        #expect(chief.kind(me: rig.me) == .chief)
        #expect(!field.isAutomaticQuoteSubstitutionEnabled)
        #expect(!field.isAutomaticDashSubstitutionEnabled)

        var person = chief
        person.declaredKind = .direct
        person.participants = chief.participants.filter { $0.id == rig.me }
        person.participants.append(Participant(id: ParticipantID("user_peer"), kind: .human, displayName: "Peer"))
        #expect(person.kind(me: rig.me) == .direct)
        projection.apply(items: projection.shown, summary: person, typing: [], hasOlder: false)
        field.isAutomaticQuoteSubstitutionEnabled = true
        field.isAutomaticDashSubstitutionEnabled = true
        projection.apply(items: projection.shown, summary: chief, typing: [], hasOlder: false)
        #expect(!field.isAutomaticQuoteSubstitutionEnabled)
        #expect(!field.isAutomaticDashSubstitutionEnabled)

        rig.window.makeFirstResponder(field)
        let command = #"printf 'ELM-867 '; git log --format="%h" -1"#
        for character in command {
            field.insertText(String(character), replacementRange: field.selectedRange())
        }
        #expect(field.string == command)
        #expect(rig.view.controller.store?.state.ui.draft.text == command)
        projection.apply(items: projection.shown, summary: person, typing: [], hasOlder: false)
        #expect(field.isAutomaticQuoteSubstitutionEnabled)
        #expect(field.isAutomaticDashSubstitutionEnabled)
        #expect(field.string == command)
    }

    @Test(arguments: [true, false])
    func hostedChiefKeepsLiteralCommandsBeforeItsFirstSnapshot(cached: Bool) async throws {
        let rig = try await HomeChatRig()
        defer { rig.stop() }
        let projection = rig.view.projection
        let field = try #require(rig.view.controller.demo?.compose.textView.view)
        let chief = try #require(projection.shownSummary)
        var group = chief
        group.declaredKind = .group
        projection.apply(items: projection.shown, summary: group, typing: [], hasOlder: false)
        field.isAutomaticQuoteSubstitutionEnabled = true
        field.isAutomaticDashSubstitutionEnabled = true

        if cached { rig.store.rememberChief(chief.id) }
        projection.apply(items: projection.shown, summary: nil, typing: [], hasOlder: false)
        if !cached { #expect(rig.store.cachedChief != chief.id) }
        #expect(!field.isAutomaticQuoteSubstitutionEnabled)
        #expect(!field.isAutomaticDashSubstitutionEnabled)
        rig.window.makeFirstResponder(field)
        let prefix = "printf 'ok' "
        for character in prefix {
            field.insertText(String(character), replacementRange: field.selectedRange())
        }
        #expect(field.string == prefix)
        if !cached { rig.store.rememberChief(chief.id) }
        var inbox = chief
        inbox.declaredKind = .chief
        inbox.participants = chief.participants.filter { $0.id == rig.me }
        projection.apply(items: projection.shown, summary: inbox, typing: [], hasOlder: false)
        #expect(!field.isAutomaticQuoteSubstitutionEnabled)
        inbox.participants.append(Participant(id: rig.chief, kind: .agent, displayName: "", agentClass: .agent))
        projection.apply(items: projection.shown, summary: inbox, typing: [], hasOlder: false)
        #expect(!field.isAutomaticDashSubstitutionEnabled)
        let suffix = #"--format="%h""#
        for character in suffix {
            field.insertText(String(character), replacementRange: field.selectedRange())
        }
        projection.apply(items: projection.shown, summary: chief, typing: [], hasOlder: false)
        #expect(field.string == prefix + suffix)
        projection.apply(items: projection.shown, summary: group, typing: [], hasOlder: false)
        #expect(field.isAutomaticQuoteSubstitutionEnabled)
        #expect(field.isAutomaticDashSubstitutionEnabled)
    }
}
