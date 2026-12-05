import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// The toast style the person picks in the Toast Playground (Lawrence 2026-11-13: "we need to improve all
/// our toasts/prompts, make a swift playground for me to pick my favorite"): the pick persists, and every
/// toast and prompt the app draws takes it at once, the ones already showing included.
@MainActor
@Suite(.serialized, .closesItsWindows, .inTreePagesOff)
struct CmuxToastStyleTests {
    /// Every kind of toast the app shows: a hint, a notice with Don't Show Again, an Undo, a Details, an
    /// error and a prompt with two actions.
    static let everyKind: [CmuxToast] = [
        CmuxToast(id: "hint", message: "Option or Shift + drag selects text"),
        CmuxToast(id: "notice", message: "Saved the layout", detail: "3 panes, 2 tabs"),
        CmuxToast(id: "undo", message: "Closed “New Tab”", action: .undo()),
        CmuxToast(id: "details", message: "1 agent could not be stopped", detail: "a2: refused", action: .details("Details")),
        CmuxToast(id: CmuxToast.refusalID, message: "No room for another split", tone: .error),
        CmuxToast(id: "update", message: "A server update is ready", action: CmuxToast.Action(title: "Restart"),
                  secondaryAction: CmuxToast.Action(title: "Later"), duration: CmuxToast.untilClosed),
    ]

    private static func defaults() -> UserDefaults {
        let name = "cmux.toastStyleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private static func window() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    }

    private static func close(_ window: NSWindow) {
        let panel = WindowOverlayHost.existingHost(for: window)?.panel
        window.closeAfterTest()
        panel?.close()
    }

    /// The toast views shown over `window`: they live in its overlay panel.
    private static func toastViews(in window: NSWindow) -> [CmuxToastView] {
        var found: [CmuxToastView] = []
        var pending: [NSView] = WindowOverlayHost.host(for: window).panel.contentView.map { [$0] } ?? []
        while let view = pending.popLast() {
            if let toast = view as? CmuxToastView { found.append(toast) } else { pending.append(contentsOf: view.subviews) }
        }
        return found
    }

    // MARK: The pick

    /// Nothing picked: today's look. A pick persists, so the next launch's store reads it back.
    @Test func thePickPersistsAcrossLaunches() {
        let defaults = Self.defaults()
        #expect(CmuxToastStyleStore(defaults: defaults).style == .standard, "the default is today's look until the person picks")
        CmuxToastStyleStore(defaults: defaults).pick(.capsule)
        #expect(CmuxToastStyleStore(defaults: defaults).style == .capsule)
        CmuxToastStyleStore(defaults: defaults).pick(.standard)
        #expect(CmuxToastStyleStore(defaults: defaults).style == .standard)
    }

    /// `notifications.toast.style` (a theme hook) is the style while nothing is picked; a pick wins over it, and
    /// picking the configured style clears the pick.
    @Test func theConfiguredStyleIsTheDefaultUnderAPick() {
        let defaults = Self.defaults()
        let store = CmuxToastStyleStore(defaults: defaults)
        store.configure(.flat)
        #expect(store.style == .flat)
        store.pick(.capsule)
        #expect(store.style == .capsule)
        store.configure(.solid)
        #expect(store.style == .capsule, "the pick wins over cmux.json")
        store.pick(.solid)
        #expect(defaults.string(forKey: CmuxToastStyleStore.key) == nil, "picking the configured style clears the pick")
        store.configure(.standard)
        #expect(store.style == .standard)
    }

    /// Flat: the opaque surface, the button corner, no shadow, no glass rim.
    @Test func flatDrawsOpaqueWithTheButtonCornerAndNoShadow() {
        let view = CmuxToastView(toast: Self.everyKind[0], style: .flat)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        view.layoutSubtreeIfNeeded()
        #expect(view.surface?.material == .opaque)
        #expect(view.surface?.rimView == nil)
        #expect(view.cornerRadius == Metrics.buttonCornerRadius)
        #expect((view.layer?.shadowOpacity ?? 0) == 0)
    }

    /// A style a later build no longer has falls back to today's look, never a crash or an empty toast.
    @Test func anUnknownStoredStyleIsTheDefault() {
        let defaults = Self.defaults()
        defaults.set("removed-style", forKey: CmuxToastStyleStore.key)
        #expect(CmuxToastStyleStore(defaults: defaults).style == .standard)
    }

    /// The playground offers at least eight clearly different designs, each with its own title and
    /// one-line description.
    @Test func thePlaygroundOffersEightOrMoreDesigns() {
        #expect(CmuxToastStyle.allCases.count >= 8)
        #expect(Set(CmuxToastStyle.allCases.map(\.look)).count == CmuxToastStyle.allCases.count, "two styles draw the same")
        #expect(Set(CmuxToastStyle.allCases.map(\.title)).count == CmuxToastStyle.allCases.count)
        for style in CmuxToastStyle.allCases { #expect(!style.summary.isEmpty) }
    }

    /// RFD 0207: the playground's Overlay glass style draws the toast on the glass the other floating surfaces
    /// draw (`.appKitRegular` today), and nothing else changes: the default style and the tuned glass stay.
    @Test func theOverlayGlassStyleMatchesTheOtherOverlays() {
        let look = CmuxToastStyle.overlayGlass.look
        #expect(look.glass?.variant == OverlayGlassVariant.picked)
        #expect(look.glass == .liquid)
        var standard = CmuxToastStyle.standard.look
        #expect(standard.glass == nil, "the default style still follows Debug Settings > Toasts > Glass")
        standard.glass = look.glass
        #expect(standard == look, "only the glass differs from today's toast")
        #expect(CmuxToastTunables.glass.defaultValue == .liquidVeil, "the default toast glass is unchanged")
        #expect(CmuxToastStyleStore(defaults: Self.defaults()).style == .standard)
        for variant in OverlayGlassVariant.allCases { #expect(CmuxToastGlass.matching(variant).variant == variant) }
    }

    // MARK: The playground

    /// The playground shows every style, or one alone (Debug Settings > Toasts > Playground shows), each with
    /// every kind (and the sidebar refusal's copies) in a light and a dark sheet; its choices follow the styles.
    @Test func thePlaygroundShowsEveryStyleOrOne() {
        #expect(CmuxToastPlaygroundFocus.allCases.count == CmuxToastStyle.allCases.count + 1)
        #expect(CmuxToastPlaygroundFocus(rawValue: "removed-style") == nil)
        let center = CmuxToastCenter(clock: ContinuousClock(), styles: CmuxToastStyleStore(defaults: Self.defaults()))
        let themes = CmuxToastPlaygroundThemes(colors: [:])
        let every = CmuxToastPlaygroundView(center: center, themes: themes) { _ in }
        #expect(every.rows.map(\.style) == CmuxToastStyle.allCases)
        for row in every.rows {
            #expect(row.sheets.map(\.isDark) == [false, true])
            for sheet in row.sheets { #expect(sheet.toasts.map(\.toast.id) == CmuxToastPlaygroundSamples.sheet.map(\.id)) }
        }
        let one = CmuxToastPlaygroundView(center: center, themes: themes, focus: .only(.progressRing)) { _ in }
        #expect(one.rows.map(\.style) == [.progressRing])
        // One style alone shows its sheets first: no Corner row above them.
        #expect(every.corners != nil)
        #expect(one.corners == nil)
    }

    // MARK: Every kind takes it

    /// Picking a style restyles every toast already showing, of every kind, in every window, and the next
    /// toast shows in it too.
    @Test(arguments: CmuxToastStyle.allCases)
    func thePickAppliesToEveryKindAtOnce(style: CmuxToastStyle) throws {
        let center = CmuxToastCenter(clock: ContinuousClock(), host: CmuxToastOverlayHost(reduceTransparency: .alwaysOpaque),
                                     styles: CmuxToastStyleStore(defaults: Self.defaults()))
        let first = Self.window(), second = Self.window()
        defer { Self.close(first); Self.close(second) }
        for toast in Self.everyKind.prefix(3) { center.show(toast, in: first) }
        for toast in Self.everyKind.suffix(3) { center.show(toast, in: second) }
        center.pick(style)
        let shown = Self.toastViews(in: first) + Self.toastViews(in: second)
        #expect(shown.count == Self.everyKind.count)
        for view in shown { #expect(view.style == style, "\(view.toast.id) kept \(view.style)") }
        center.show(CmuxToast(id: "later", message: "Copied"), in: first)
        let later = try #require(Self.toastViews(in: first).first { $0.toast.id == "later" })
        #expect(later.style == style)
    }

    /// Each style draws what it promises for every kind: the two actions of a prompt, an icon where the
    /// style has one, a filled primary button, a capsule's round ends, the countdown ring.
    @Test(arguments: CmuxToastStyle.allCases)
    func everyStyleDrawsEveryKind(style: CmuxToastStyle) {
        for toast in Self.everyKind {
            let view = CmuxToastView(toast: toast, reduceTransparency: .alwaysOpaque, style: style)
            view.layoutSubtreeIfNeeded()
            #expect(view.fittingSize.width > 80 && view.fittingSize.height >= 20, "\(style) \(toast.id) drew nothing")
            #expect((view.actionButton != nil) == (toast.action != nil))
            #expect((view.secondaryButton != nil) == (toast.secondaryAction != nil))
            #expect((view.iconView != nil) == (style.look.showsIcon || (style.look.marksTone && toast.tone != .neutral)))
            #expect((view.countdownRing != nil) == (style.look.showsCountdown && toast.duration != CmuxToast.untilClosed))
            if toast.action != nil { #expect(view.actionButton?.isFilled == style.look.fillsAction) }
        }
    }

    /// A capsule's corners are half its height; the others round from their buttons: the button corner plus the
    /// padding (Lawrence 2026-11-15: "all dialogs needs concentric padding with buttons inside").
    @Test func theCapsuleHasRoundEnds() {
        let capsule = CmuxToastView(toast: Self.everyKind[0], reduceTransparency: .alwaysOpaque, style: .capsule)
        capsule.setFrameSize(capsule.fittingSize)
        capsule.layoutSubtreeIfNeeded()
        #expect(abs(capsule.cornerRadius - capsule.bounds.height / 2) < 0.5)
        let standard = CmuxToastView(toast: Self.everyKind[0], reduceTransparency: .alwaysOpaque, style: .standard)
        standard.setFrameSize(standard.fittingSize)
        standard.layoutSubtreeIfNeeded()
        #expect(standard.cornerRadius == standard.geometry.outerRadius(fitting: standard.bounds.size))
        #expect(standard.cornerRadius < standard.bounds.height / 2, "a card, not a capsule")
    }

    /// The Toast Playground's Corner row draws the one-line Undo at a corner on the rectangle scale (Leo,
    /// 2026-11-22: "also the toast is this awkward pill glass. im not sure if it should be that rounded."): a
    /// rounded toast takes the corner it is given, its buttons stay concentric (the corner less the padding,
    /// at least 0), and a capsule keeps its round ends whatever corner it is passed. The default is unchanged.
    @Test(arguments: [CGFloat(12), 8])
    func aRoundedToastTakesTheCornerItIsGiven(points: CGFloat) {
        let undo = CmuxToast(id: "undo", message: "Closed “Background tasks”", action: .undo())
        let view = CmuxToastView(toast: undo, reduceTransparency: .alwaysOpaque, style: .standard, corner: .points(points))
        view.setFrameSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        #expect(view.cornerRadius == Metrics.scale(points))
        #expect(view.geometry.childRadius == max(0, view.cornerRadius - view.geometry.padding))
        #expect(view.cornerRadius < view.bounds.height / 2 - 2, "\(view.cornerRadius) on \(view.bounds.height): reads as a pill")
        let capsule = CmuxToastView(toast: undo, reduceTransparency: .alwaysOpaque, style: .capsule, corner: .points(points))
        capsule.setFrameSize(capsule.fittingSize)
        capsule.layoutSubtreeIfNeeded()
        #expect(abs(capsule.cornerRadius - capsule.bounds.height / 2) < 0.5)
        #expect(CmuxToastStyle.standard.look.corner == .points(12))
        let hint = CmuxToastView(toast: CmuxToast(id: "hint", message: "Option or Shift + drag selects text"), reduceTransparency: .alwaysOpaque, style: .standard)
        hint.setFrameSize(hint.fittingSize)
        hint.layoutSubtreeIfNeeded()
        #expect(hint.cornerRadius < hint.bounds.height / 2 - 2, "the one-line hint reads as a pill")
    }

    /// Every Corner row variant draws, light and dark, with the samples it names.
    @Test func theCornerRowDrawsEveryVariant() {
        let corners = CmuxToastPlaygroundCorners(themes: CmuxToastPlaygroundThemes(colors: [:]), tuning: CmuxToastTuning())
        #expect(CmuxToastPlaygroundCorners.variants.count >= 3)
        #expect(corners.sheets.count == CmuxToastPlaygroundCorners.variants.count * 2)
        #expect(corners.sheets.allSatisfy { $0.toasts.count == CmuxToastPlaygroundCorners.samples.count })
    }

    /// The error tone shows as an error wherever a style marks the tone (the icon), and a refusal is an
    /// error without saying so.
    @Test func aRefusalIsAnError() {
        #expect(CmuxToast(id: CmuxToast.refusalID, message: "No room").tone == .error)
        #expect(CmuxToast(id: "saved", message: "Saved").tone == .neutral)
        let view = CmuxToastView(toast: CmuxToast(id: CmuxToast.refusalID, message: "No room"), reduceTransparency: .alwaysOpaque, style: .iconCard)
        #expect(view.iconSymbol == CmuxToastTone.error.symbolName)
    }

    /// The icon draws in its tone's color, not the default label gray (the cmux-lawrence-2 gallery shot of
    /// 2026-11-14 showed every tone's icon gray: the view never set a tint).
    @Test(arguments: [CmuxToastTone.neutral, .success, .warning, .error])
    func theIconTakesItsTonesColor(tone: CmuxToastTone) throws {
        let window = Self.window()
        defer { Self.close(window) }
        let view = CmuxToastView(toast: CmuxToast(id: "t", message: "Saved", tone: tone), reduceTransparency: .alwaysOpaque, style: .iconCard)
        window.contentView?.addSubview(view)
        let icon = try #require(view.iconView)
        let tint = try #require(icon.contentTintColor, "the icon has no tint: it draws the default gray")
        let expected = icon.performWithTheme { tone.color }
        #expect(tint.usingColorSpace(.sRGB) == expected.usingColorSpace(.sRGB))
    }

    // MARK: Two actions

    /// A prompt's second action runs its own handler and ends the toast; the first runs only its own.
    @Test func thePromptsSecondActionRunsAndEndsIt() {
        let center = CmuxToastCenter(clock: ContinuousClock(), styles: CmuxToastStyleStore(defaults: Self.defaults()))
        let window = Self.window()
        defer { Self.close(window) }
        let handle = center.show(Self.everyKind[5], in: window)
        var ran: [String] = []
        handle.onAction = { ran.append("primary") }
        handle.onSecondaryAction = { ran.append("secondary") }
        var reason: CmuxToastDismissReason?
        handle.onDismiss = { reason = $0 }
        center.personRanSecondaryAction(serial: handle.serial)
        #expect(ran == ["secondary"])
        #expect(reason == .action)
        #expect(center.toasts(in: window).isEmpty)
    }

    /// A prompt asks for an answer: it never offers Don't Show Again.
    @Test func aPromptNeverOffersDontShowAgain() {
        #expect(!Self.everyKind[5].offersNeverShow)
        #expect(!CmuxToast(id: "p", message: "Restart?", action: .init(title: "Restart"), secondaryAction: .init(title: "Later")).offersNeverShow)
    }

    // MARK: Fire it

    /// The playground's Fire it shows one style as a real toast, whatever the pick is: a toast that names
    /// its style keeps it, and the bottom-trailing style rests at the window's trailing edge.
    @Test func aToastThatNamesItsStyleKeepsIt() throws {
        let center = CmuxToastCenter(clock: ContinuousClock(), host: CmuxToastOverlayHost(reduceTransparency: .alwaysOpaque),
                                     styles: CmuxToastStyleStore(defaults: Self.defaults()))
        let window = Self.window()
        defer { Self.close(window) }
        var toast = Self.everyKind[0]
        toast.style = .trailing
        center.show(toast, in: window)
        let view = try #require(Self.toastViews(in: window).first)
        #expect(view.style == .trailing)
        let frame = view.convert(view.bounds, to: nil)
        let bounds = try #require(window.contentView?.bounds)
        #expect(frame.maxX > bounds.maxX - 40, "a trailing toast rests at the trailing edge, not centered")
        #expect(frame.minX > bounds.midX)
        center.pick(.compact)
        #expect(Self.toastViews(in: window).first?.style == .trailing, "the pick does not restyle a toast that names its style")
    }
}
