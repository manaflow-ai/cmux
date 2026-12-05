import AppKit
import CmuxHomeCore
@testable import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextTestSupport
import Testing

/// The user, 2026-10-29: "invite to cmux-next dialog after cmd shift p is laggy". Home's sheets
/// were AppKit sheets (`beginSheet`): the slide-in runs a nested modal run loop on the main thread
/// (`NSSheetMoveHelper _doAnimation`, ~100 ms in a profile of a fresh app, more with a busy window),
/// and every frame of it re-renders the parent's dimming mask (`NSSheetEffectDimmingView
/// _rebuildMask`, a `cacheDisplayInRect` of the window and its child windows). Keys typed while it
/// slides wait in the queue, and the email field takes the keyboard only after it (`viewDidAppear`).
/// A Home sheet is the window's dialog overlay now, as the Share dialog is: it shows in the frame
/// of the call and its field has the keyboard at once.
@MainActor @Suite(.serialized, .closesItsWindows, .inTreePagesOff) struct HomeSheetOpensInstantlyTests {
    @Test func inviteShowsInTheCallsFrameAndItsFieldTakesTheFirstKey() throws {
        let window = Self.window()
        defer { Self.close(window) }
        let sheet = HomeInviteSheet(pending: [])
        var finished: [ConversationID?] = []
        sheet.onFinish = { finished.append($0) }

        HomeSheetPresenter().present(sheet, over: window)

        #expect(window.attachedSheet == nil, "an AppKit sheet: its slide-in holds every key in a modal loop")
        let editor = sheet.view.window?.firstResponder as? NSText
        #expect(editor != nil && editor?.delegate === sheet.email, "the email field does not have the keyboard")
        #expect(sheet.view.window?.isVisible == true)

        sheet.cancel(nil)
        #expect(finished.count == 1)
        #expect(finished.first == .some(nil))
        #expect(WindowOverlayHost.existingHost(for: window)?.presentedHandles.isEmpty ?? true, "Cancel left the dialog up")
    }

    /// The main thread is free again within 50 ms of the click. Measured on the main thread: the overlay path
    /// costs a few ms on a dev Mac; an AppKit sheet's animation alone ~100 ms.
    @Test(.disabled("Quarantined: CI Macs measure 82-192 ms here, cold, in 4 of 7 tip runs; the cost needs a measurement on an idle Mac, https://github.com/manaflow-ai/cmux/issues/31550"))
    func invitePresentsWithin50msOfTheMainThread() throws {
        let window = Self.window()
        defer { Self.close(window) }
        let sheet = HomeInviteSheet(pending: [])
        let held = ContinuousClock().measure { HomeSheetPresenter().present(sheet, over: window) }
        #expect(held < .milliseconds(50), "presenting held the main thread for \(held)")
        sheet.cancel(nil)
    }

    @Test func newChiefTakesTheKeyboardInItsNameField() throws {
        let window = Self.window()
        defer { Self.close(window) }
        let sheet = HomeNewChiefSheet()
        HomeSheetPresenter().present(sheet, over: window)
        #expect(window.attachedSheet == nil)
        let editor = sheet.view.window?.firstResponder as? NSText
        #expect(editor != nil && editor?.delegate === sheet.name, "the name field does not have the keyboard")
        // The card's glass is the sheet, no taller: a taller glass showed as an empty band above the title (the user,
        // 2026-12-04: "empty top gap"). The title sits one padding from the top.
        sheet.view.layoutSubtreeIfNeeded()
        #expect(sheet.surface.frame == sheet.view.bounds, "the glass \(sheet.surface.frame) is not the sheet \(sheet.view.bounds)")
        let title = sheet.view.convert(sheet.titleLabel.bounds, from: sheet.titleLabel)
        let gap = sheet.view.isFlipped ? title.minY : sheet.view.bounds.maxY - title.maxY
        #expect(abs(gap - HomeSheetController.padding) <= 2, "the title is \(gap) pt below the sheet's top edge")
        sheet.cancel(nil)
    }

    /// The user, 2026-12-04: "the New Chief modal gets stuck: can't cancel (esc/Cancel) or create a Chief". The app
    /// keeps no reference to a sheet it presents (`TopHomePageView.presentNewChief`): the overlay held it weakly, so the
    /// controller was gone as the dialog showed, and Cancel, Escape and Create reached nothing. Each of the three, on a
    /// sheet only the presentation holds, ends it: the dialog leaves, `onFinish` runs once, and Create's opened Chief
    /// is the one `onFinish` hears (it opens).
    @Test(arguments: ["cancel", "escape", "create"])
    func aSheetOnlyItsPresentationHoldsAnswersCancelEscapeAndCreate(_ press: String) async throws {
        let window = Self.window()
        defer { Self.close(window) }
        let created = ConversationID("conv_scout")
        var finished: [ConversationID?] = []
        weak var shown: HomeNewChiefSheet?
        // As in the app, where the run loop drains the pool after the click that presented it: only what holds the
        // sheet keeps it.
        autoreleasepool {
            let sheet = HomeNewChiefSheet()
            sheet.onCreate = { _, _ in .opened(created) }
            sheet.onFinish = { finished.append($0) }
            HomeSheetPresenter().present(sheet, over: window)
            shown = sheet
        }
        #expect(shown != nil, "the dialog shows while its controller is gone")
        let host = try #require(WindowOverlayHost.existingHost(for: window))
        #expect(host.presentedHandles.count == 1)
        let content = try #require(host.presentedHandles.first?.content)
        let buttons = AANestedGroupsGalleryTests.all(content).compactMap { $0 as? ThemedBezelButton }
        switch press {
        case "cancel":
            try #require(buttons.first { $0.keyHint == .escape }).performClick(nil)
        case "escape":
            let escape = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: host.panel.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            #expect(host.panel.performKeyEquivalent(with: escape), "Escape found no Cancel")
        default:
            let editor = try #require(host.panel.firstResponder as? NSTextView, "the name field does not have the keyboard")
            editor.insertText("Scout", replacementRange: editor.selectedRange())
            let create = try #require(buttons.first { $0 is ThemedDefaultButton })
            #expect(create.isEnabled, "Create stays off with a name typed")
            create.performClick(nil)
            for _ in 0..<200 where finished.isEmpty { await Task.yield() }
        }
        #expect(host.presentedHandles.isEmpty, "\(press) left the dialog up")
        #expect(finished == [press == "create" ? created : nil], "\(press): onFinish heard \(finished)")
    }

    private static func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 300, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        return window
    }

    private static func close(_ window: NSWindow) {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        let panel = WindowOverlayHost.existingHost(for: window)?.panel
        window.close()
        panel?.close()
    }
}
