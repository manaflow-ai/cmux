import AppKit
import CmuxNextDesign
@testable import CmuxNextBrowser
import Testing

/// The prompt bar asking to open another app (Leo 2026-12-10, of the one asking to open Slack: "this is ugly and the
/// layout is bad"): "Open Slack?" over the asking site's host, "Always allow on this site" on its own row, Cancel and
/// Open at the trailing edge, Open last. Return opens (always, when checked), Escape cancels, and no wrapped line runs
/// into the row under it at any width.
@MainActor @Suite(.serialized) struct ExternalAppPromptBarTests {
    static let origin = "https://acme-team.slack.com"
    static let longOrigin = "https://a-very-long-enterprise-grid-workspace-name-for-the-whole-company.enterprise.slack.com"

    /// A bar placed as a tab places it (centered, the overlay inset from the edges) over a page `width` wide.
    static func bar(origin: String = origin, width: CGFloat = 760, answered: @escaping (BrowserPromptResponse) -> Void = { _ in })
        -> (bar: PromptBarView, window: NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        window.contentView = page
        let bar = PromptBarView()
        page.addSubview(bar)
        let inset = BrowserMetrics.overlayInset
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: page.topAnchor, constant: inset),
            bar.centerXAnchor.constraint(equalTo: page.centerXAnchor),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: page.leadingAnchor, constant: inset),
        ])
        bar.show(BrowserPrompt(kind: .openExternalApp(app: "Slack", scheme: "slack"), origin: origin, completion: answered))
        page.layoutSubtreeIfNeeded()
        return (bar, window)
    }

    static func labels(in view: NSView) -> [ChromeLabel] {
        view.subviews.flatMap { subview -> [ChromeLabel] in
            guard !subview.isHidden else { return [] }
            return (subview as? ChromeLabel).map { [$0] } ?? labels(in: subview)
        }
    }

    static func checkbox(in view: NSView) -> ThemedCheckbox? {
        for subview in view.subviews {
            if let box = subview as? ThemedCheckbox { return box }
            if let box = checkbox(in: subview) { return box }
        }
        return nil
    }

    static func key(_ code: UInt16, _ characters: String) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    @Test func theTitleNamesTheAppAndTheMessageTheHostNotTheURL() {
        let (bar, window) = Self.bar()
        defer { window.close() }
        let texts = Self.labels(in: bar).map(\.stringValue)
        #expect(texts.first == Strings.externalAppTitle(app: "Slack"))
        #expect(texts.contains(Strings.externalAppPrompt(origin: "acme-team.slack.com", app: "Slack")))
        #expect(!texts.contains { $0.contains("https://") })
    }

    @Test func cancelThenOpenAtTheTrailingEdge() {
        let (bar, window) = Self.bar()
        defer { window.close() }
        let buttons = PasswordPromptBarTests.responseButtons(in: bar)
        #expect(buttons.map(\.title) == [Strings.cancel, Strings.externalAppOpen])
        let frames = buttons.map { bar.convert($0.bounds, from: $0) }
        #expect(abs(frames[1].maxX - (bar.bounds.maxX - BrowserMetrics.overlayPadding)) < 1)
        #expect(frames[0].maxX <= frames[1].minX)
        #expect(buttons.map(\.keyHint) == [.escape, .return])
    }

    /// Every visible row of the bar sits under the one before it, at every width the pane may give, and each label is
    /// as tall as its lines at its width: the title's wrapped line never runs into "Always allow on this site".
    @Test(arguments: [760, 460, 380, 300] as [CGFloat])
    func noRowRunsIntoTheNext(width: CGFloat) {
        for origin in [Self.origin, Self.longOrigin] {
            let (bar, window) = Self.bar(origin: origin, width: width)
            defer { window.close() }
            #expect(bar.frame.width <= width - BrowserMetrics.overlayInset * 2 + 0.5)
            var rows: [NSView] = Self.labels(in: bar)
            if let box = Self.checkbox(in: bar), !box.isHidden { rows.append(box) }
            rows.append(contentsOf: PasswordPromptBarTests.responseButtons(in: bar).prefix(1))
            let frames = rows.map { bar.convert($0.bounds, from: $0) }
            for (above, below) in zip(frames, frames.dropFirst()) {
                // Flipped or not, consecutive rows never overlap vertically.
                #expect(above.intersection(below).height < 0.5, "width \(width): \(above) overlaps \(below)")
            }
            for label in Self.labels(in: bar) {
                #expect(label.frame.height + 0.5 >= label.size(forWidth: label.frame.width).height,
                        "width \(width): \(label.stringValue) is cut")
                #expect(bar.convert(label.frame, from: label.superview).maxX <= bar.bounds.maxX)
            }
        }
    }

    @Test func aVeryLongHostIsCutInTheMiddleOnOneLine() {
        let (bar, window) = Self.bar(origin: Self.longOrigin, width: 460)
        defer { window.close() }
        let message = Self.labels(in: bar)[1].stringValue
        #expect(message.contains("…"))
        #expect(message.contains("slack.com wants to open") || message.contains("slack.com"))
        let host = String(message.prefix { $0 != " " })
        let font = BrowserMetrics.bodyFont
        let width = Self.labels(in: bar)[1].alignmentRect(forFrame: Self.labels(in: bar)[1].frame).width
        #expect((host as NSString).size(withAttributes: [.font: font]).width <= width + 0.5)
    }

    @Test func middleTruncationKeepsTheDomain() {
        let font = BrowserMetrics.bodyFont
        let cut = PromptBarView.middleTruncated("a-very-long-enterprise-grid-workspace-name.enterprise.slack.com", toFit: 160, font: font)
        #expect(cut.contains("…"))
        #expect(cut.hasSuffix("slack.com"))
        #expect((cut as NSString).size(withAttributes: [.font: font]).width <= 160)
        #expect(PromptBarView.middleTruncated("slack.com", toFit: 160, font: font) == "slack.com")
    }

    @Test func theHostOfAnOrigin() {
        #expect(PromptBarView.host(of: "https://acme-team.slack.com") == "acme-team.slack.com")
        #expect(PromptBarView.host(of: "acme-team.slack.com") == "acme-team.slack.com")
        #expect(PromptBarView.host(of: "") == "")
    }

    @Test func returnOpensOnceAndCheckedAlwaysAllows() {
        var answered: [BrowserPromptResponse] = []
        let (bar, window) = Self.bar { answered.append($0) }
        defer { window.close() }
        bar.keyDown(with: Self.key(PromptBarView.returnKeyCode, "\r"))
        #expect(answered == [.allowOnce])

        var always: [BrowserPromptResponse] = []
        let (checked, other) = Self.bar { always.append($0) }
        defer { other.close() }
        let box = Self.checkbox(in: checked)
        #expect(box?.isHidden == false)
        box?.state = .on
        checked.keyDown(with: Self.key(PromptBarView.enterKeyCode, "\u{3}"))
        #expect(always == [.allow])
    }

    @Test func escapeCancels() {
        var answered: [BrowserPromptResponse] = []
        let (bar, window) = Self.bar { answered.append($0) }
        defer { window.close() }
        bar.keyDown(with: Self.key(PromptBarView.escapeKeyCode, "\u{1b}"))
        #expect(answered == [.cancel])

        var dotted: [BrowserPromptResponse] = []
        let (other, otherWindow) = Self.bar { dotted.append($0) }
        defer { otherWindow.close() }
        other.cancelOperation(nil)
        #expect(dotted == [.cancel])
    }

    @Test func theBarTakesTheKeysAndGivesThemBack() {
        let (bar, window) = Self.bar()
        defer { window.close() }
        #expect(bar.acceptsFirstResponder)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        window.contentView?.addSubview(field)
        bar.isHidden = true
        window.makeFirstResponder(field)
        bar.isHidden = false
        #expect(window.firstResponder === bar)
        bar.isHidden = true
        #expect(window.firstResponder !== bar)
    }

    @Test func noSiteNoAlwaysAllow() {
        let (bar, window) = Self.bar(origin: "")
        defer { window.close() }
        #expect(Self.checkbox(in: bar)?.isHidden == true)
        #expect(Self.labels(in: bar).map(\.stringValue).contains(Strings.externalAppPrompt(origin: "", app: "Slack")))
    }

    /// Other prompts keep no keys: a permission question never takes the page's keyboard.
    @Test func aPermissionPromptTakesNoKeys() {
        let bar = PromptBarView(frame: NSRect(x: 0, y: 0, width: 600, height: 80))
        bar.show(BrowserPrompt(kind: .permission(.camera), origin: Self.origin) { _ in })
        #expect(!bar.acceptsFirstResponder)
        #expect(PasswordPromptBarTests.responseButtons(in: bar).allSatisfy { $0.keyHint == nil })
    }
}
