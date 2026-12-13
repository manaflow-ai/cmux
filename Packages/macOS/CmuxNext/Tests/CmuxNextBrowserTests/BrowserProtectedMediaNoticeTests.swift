import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Foundation
import Testing

/// T5 review: the learned note ran three lines, its third starting "> Browser", and named a "Sites Moved to WebKit"
/// row the Browser page did not show. Each note is one line at the toast's message width at the Default text size, has
/// no settings path, and the learned note's button opens Settings at the row instead.
@MainActor @Suite struct BrowserProtectedMediaNoticeTests {
    @Test(arguments: [BrowserProtectedMedia.Notice.reopened, .learned])
    func eachNoteIsOneLineAtTheToastsWidth(_ notice: BrowserProtectedMedia.Notice) {
        let width = NSAttributedString(string: notice.text, attributes: [.font: Typography.cardMessage]).size().width
        #expect(width <= CmuxToastTuning().messageWidth, "\(notice): \(width) pt")
        #expect(!notice.text.contains(">"), "no settings path in the note")
    }

    @Test func onlyTheLearnedNoteOpensSettings() {
        #expect(BrowserProtectedMedia.Notice.learned.settingsTitle == "Settings")
        #expect(BrowserProtectedMedia.Notice.reopened.settingsTitle == nil)
    }

    /// No internal names in the note: the engines are named as the Browser settings name them.
    @Test(arguments: [BrowserProtectedMedia.Notice.reopened, .learned])
    func theNoteNamesNoInternalParts(_ notice: BrowserProtectedMedia.Notice) {
        for name in ["Widevine", "CEF", "CDM", "VMP", "DRM"] { #expect(!notice.text.contains(name)) }
    }
}
