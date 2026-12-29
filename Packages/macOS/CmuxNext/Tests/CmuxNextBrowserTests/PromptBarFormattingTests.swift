import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite(.serialized) struct PromptBarFormattingTests {
    @Test func displayOriginStripsHttpSchemeAndDefaultPortsOnly() {
        #expect(PromptBarView.displayOrigin("https://github.com") == "github.com")
        #expect(PromptBarView.displayOrigin("https://accounts.google.com:443") == "accounts.google.com")
        #expect(PromptBarView.displayOrigin("http://example.com:80") == "example.com")
        #expect(PromptBarView.displayOrigin("http://localhost:3000") == "localhost:3000")
        #expect(PromptBarView.displayOrigin("https://localhost:8443") == "localhost:8443")
        #expect(PromptBarView.displayOrigin("meet.example.com") == "meet.example.com")
        #expect(PromptBarView.displayOrigin("file:///tmp/index.html") == "file:///tmp/index.html")
        #expect(PromptBarView.displayOrigin("") == "")
    }

    @Test func externalAppPromptFormatsOriginEmphasizesNamesAndTrailingAlignsButtons() {
        let bar = PromptBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        bar.show(BrowserPrompt(kind: .openExternalApp(app: "Visual Studio Code", scheme: "vscode"),
                               origin: "https://github.com") { _ in })
        bar.layoutSubtreeIfNeeded()

        #expect(bar.messageLabel.stringValue == "github.com wants to open “Visual Studio Code”.")
        #expect(bar.detailLabel.isHidden)
        #expect(!bar.alwaysCheck.isHidden)

        let text = bar.messageLabel.attributedStringValue
        let originRange = (text.string as NSString).range(of: "github.com")
        let appRange = (text.string as NSString).range(of: "Visual Studio Code")
        let verbRange = (text.string as NSString).range(of: "wants to open")
        #expect((text.attribute(.font, at: originRange.location, effectiveRange: nil) as? NSFont) == BrowserMetrics.emphasizedFont)
        #expect((text.attribute(.font, at: appRange.location, effectiveRange: nil) as? NSFont) == BrowserMetrics.emphasizedFont)
        #expect((text.attribute(.font, at: verbRange.location, effectiveRange: nil) as? NSFont) == BrowserMetrics.bodyFont)

        // Buttons sit flush at the trailing edge of their row.
        if let row = bar.buttons.superview {
            #expect(abs(bar.buttons.frame.maxX - row.bounds.maxX) <= 1.0)
        }
    }

    @Test func externalAppPromptWithoutOriginHidesCheckboxAndEmphasizesApp() {
        let bar = PromptBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        bar.show(BrowserPrompt(kind: .openExternalApp(app: "cmux", scheme: "cmux"), origin: "") { _ in })

        #expect(bar.messageLabel.stringValue == "This page wants to open “cmux”.")
        #expect(bar.alwaysCheck.isHidden)
        let text = bar.messageLabel.attributedStringValue
        let appRange = (text.string as NSString).range(of: "cmux")
        #expect((text.attribute(.font, at: appRange.location, effectiveRange: nil) as? NSFont) == BrowserMetrics.emphasizedFont)
    }

    @Test func savePasswordPromptSplitsHeadlineAndUsernameDetail() {
        let bar = PromptBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        bar.show(BrowserPrompt(kind: .savePassword(username: "alice@example.com", update: false),
                               origin: "https://example.com") { _ in })

        #expect(bar.messageLabel.stringValue == "Save password for example.com?")
        #expect(!bar.detailLabel.isHidden)
        #expect(bar.detailLabel.stringValue == "alice@example.com")
        let headlineFont = bar.messageLabel.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let detailFont = bar.detailLabel.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(headlineFont == BrowserMetrics.emphasizedFont)
        #expect(detailFont == BrowserMetrics.bodyFont)
    }

    @Test func helperStepsStillOffSplitsHeadlineFromStepsWhileNeededStaysUnified() {
        let bar = PromptBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 160))
        bar.show(BrowserPrompt(kind: .helperCaptureOff(helper: "cmux NIGHTLY Helper", stage: .needed),
                               origin: "https://meet.example.com") { _ in })
        #expect(bar.detailLabel.isHidden)
        #expect(bar.messageLabel.stringValue.contains("1. In System Settings"))

        bar.show(BrowserPrompt(kind: .helperCaptureOff(helper: "cmux NIGHTLY Helper", stage: .stillOff),
                               origin: "https://meet.example.com") { _ in })
        #expect(bar.messageLabel.stringValue == "cmux NIGHTLY Helper still can’t record the screen.")
        #expect(!bar.detailLabel.isHidden)
        #expect(bar.detailLabel.stringValue.contains("1. In System Settings"))
    }

    @Test func externalAppMatchingSentenceWordEmphasizesInsertedAppNotProse() {
        let bar = PromptBarView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        bar.show(BrowserPrompt(kind: .openExternalApp(app: "page", scheme: "page"), origin: "") { _ in })

        let text = bar.messageLabel.attributedStringValue
        let proseRange = (text.string as NSString).range(of: "This page")
        let quotedRange = (text.string as NSString).range(of: "“page”")
        #expect((text.attribute(.font, at: proseRange.location + 5, effectiveRange: nil) as? NSFont) == BrowserMetrics.bodyFont)
        #expect((text.attribute(.font, at: quotedRange.location + 1, effectiveRange: nil) as? NSFont) == BrowserMetrics.emphasizedFont)
    }

    @Test func attributedMarkedTracksInsertedAppInFrenchGuillemetsWithoutBoldingProse() {
        let text = PromptBarView.attributedMarked(
            { mark in "Cette page veut ouvrir « \(mark("page")) »." },
            baseFont: BrowserMetrics.bodyFont,
            emphasizedFont: BrowserMetrics.emphasizedFont
        )
        #expect(text.string == "Cette page veut ouvrir « page ».")
        let proseRange = (text.string as NSString).range(of: "Cette page")
        let appRange = (text.string as NSString).range(of: "« page »")
        #expect((text.attribute(.font, at: proseRange.location + 6, effectiveRange: nil) as? NSFont) == BrowserMetrics.bodyFont)
        #expect((text.attribute(.font, at: appRange.location + 2, effectiveRange: nil) as? NSFont) == BrowserMetrics.emphasizedFont)
    }

    @Test func attributedMarkedReusesDefaultParagraphStyleAndPreservesCustomSpacing() throws {
        let a = PromptBarView.attributedMarked({ "Allow \($0("a"))" }, baseFont: BrowserMetrics.bodyFont, emphasizedFont: BrowserMetrics.emphasizedFont)
        let b = PromptBarView.attributedMarked({ "Allow \($0("b"))" }, baseFont: BrowserMetrics.bodyFont, emphasizedFont: BrowserMetrics.emphasizedFont)
        let pa = try #require(a.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let pb = try #require(b.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(pa === pb)
        #expect(pa.lineSpacing == 3)

        let custom = PromptBarView.attributedMarked({ "Allow \($0("c"))" }, baseFont: BrowserMetrics.bodyFont, emphasizedFont: BrowserMetrics.emphasizedFont, lineSpacing: 5, paragraphSpacing: 4)
        let pc = try #require(custom.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(pc !== pa)
        #expect(pc.lineSpacing == 5)
        #expect(pc.paragraphSpacing == 4)
    }
}
