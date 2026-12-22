#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A Mac file's card on the phone says the reason it failed, names the Mac once, and offers the
/// action that helps (Aziz's proof.html card, 2026-12-19: the Mac named three times, "isn't on the
/// Mac anymore" beside "the mirrored page can show it", for a file macOS kept cmux from reading).
@MainActor
struct NativeBrowserProblemCopyTests {
    let mac = "Aziz's MacBook Pro (NIGHTLY)"
    let file = URL(string: "file:///Users/aziz/Desktop/proof.html")!
    static let privacySaid = "macOS protects Desktop; allow cmux to access Desktop on this Mac (System Settings > Privacy & Security > Files & Folders) to see it"

    func copy(_ failure: MacFileFailure, canMirror: Bool = true) -> NativeBrowserProblemCopy {
        let problem = BrowserTabModel.Problem(url: file, isMacOnly: true, isPrivateNetwork: false, message: "", macFile: failure)
        return NativeBrowserProblemCopy(problem, macName: mac, canMirror: canMirror)
    }

    nonisolated static let all: [MacFileFailure] = [.missing, .unreadable, .privacy(privacySaid), .notShared, .offline,
                                                    .macOutdated, .stalled, .other("")]

    @Test(arguments: all)
    func namesTheMacOnceAndNeverContradictsItself(_ failure: MacFileFailure) {
        let card = copy(failure)
        let text = card.title + " " + card.message
        #expect(text.components(separatedBy: mac).count - 1 <= 1, "\(failure): \(text)")
        #expect(!text.contains("mirrored page can show"), "\(failure): \(text)")
        #expect(!text.contains("this Mac"), "\(failure): the Mac by its name: \(text)")
        // The card reads the file again by itself: it never asks the person to.
        #expect(card.primary != .retry && card.secondary != .retry, "\(failure): no Try Again")
        #expect(!text.lowercased().contains("try again"), "\(failure): \(text)")
        #expect(card.message.hasSuffix("."), "\(failure): one finished sentence: \(card.message)")
    }

    @Test func eachReasonHasItsOwnTitle() {
        let titles = Self.all.map { copy($0).title }
        #expect(Set(titles).count == titles.count, "\(titles)")
    }

    @Test func aFileTheMacCantReadIsNotCalledGone() {
        let card = copy(.unreadable)
        #expect(card.title == "cmux can't open this file")
        #expect(!card.message.contains("anymore") && !card.title.contains("not found"))
        #expect(card.message.contains("permission") && card.message.contains("Full Disk Access"), "the next step: \(card.message)")
        #expect(card.primary == .mirror && card.secondary == nil, "the Mac's own browser can read it")
    }

    @Test func aPrivacyDenialSaysTheMacsExactSetting() {
        let card = copy(.privacy(Self.privacySaid))
        #expect(card.title == "macOS is protecting this file")
        #expect(card.message == "macOS protects Desktop; allow cmux to access Desktop on \(mac) (System Settings › Privacy & Security › Files & Folders) to see it.")
        #expect(card.primary == .mirror)
        #expect(copy(.privacy("")).message.contains("System Settings › Privacy & Security"), "an older Mac's empty refusal still says where")
    }

    @Test func aMissingFileSaysItOpensWhenItComesBack() {
        let card = copy(.missing)
        #expect(card.title == "File not found")
        #expect(card.message.hasSuffix("It opens here if it comes back."))
        #expect(card.primary == .mirror && card.secondary == nil)
    }

    @Test func offlineOffersNoMirror() {
        let card = copy(.offline, canMirror: false)
        #expect(card.title == "Mac is offline")
        #expect(card.primary == nil && card.secondary == nil)
        #expect(card.message == "Wake \(mac) and open cmux. proof.html opens here when it's back.")
    }

    @Test func withoutALinkTheOtherActionTakesTheCapsule() {
        #expect(copy(.unreadable, canMirror: false).primary == nil)
        // A page of the web keeps its Try Again (the person starts the server, the network comes back).
        let web = BrowserTabModel.Problem(url: URL(string: "https://example.com")!, isMacOnly: false, isPrivateNetwork: false, message: "x")
        #expect(NativeBrowserProblemCopy(web, macName: mac, canMirror: false).primary == .retry)
        #expect(NativeBrowserProblemCopy(web, macName: mac, canMirror: true).secondary == .mirror)
    }

    @Test func theMacsOwnSentenceShowsForAnyOtherFailure() {
        #expect(copy(.other("proof.html isn't a regular file.")).message == "proof.html isn't a regular file.")
        #expect(copy(.other("path is outside the workspace roots")).message == "Path is outside the workspace roots.")
        #expect(copy(.other("")).message == "Something went wrong reading proof.html from \(mac).")
    }

    @Test func loadingSaysWhereItComesFromAndOffersMirrorAsText() {
        let card = NativeBrowserProblemCopy.loading(file: file, macName: mac, canMirror: true)
        #expect(card.title == "Opening proof.html" && card.message == "From \(mac)")
        #expect(card.primary == nil && card.secondary == .mirror)
        #expect(NativeBrowserProblemCopy.loading(file: file, macName: mac, canMirror: false).secondary == nil)
    }

    @Test func theCardsOwnRetryBacksOffToAMinute() {
        let first = NativeBrowserPage.autoRetryDelay(after: 1), second = NativeBrowserPage.autoRetryDelay(after: 2)
        let later = NativeBrowserPage.autoRetryDelay(after: 30), huge = NativeBrowserPage.autoRetryDelay(after: 10_000)
        #expect(first >= .milliseconds(1600) && first <= .milliseconds(2400))
        #expect(second >= .milliseconds(3200) && second <= .milliseconds(4800))
        #expect(later >= .seconds(48) && later <= .seconds(72))
        #expect(huge <= .seconds(72))
    }
}

/// The Mac's refusal codes (PROTOCOL.md `file`/`file-preview`) as the card's reasons, and the
/// same through the error a failed page's navigation carries.
struct MacFileFailureTests {
    @Test(arguments: [
        ("not_found", MacFileFailure.missing), ("not_a_folder", .missing),
        ("unreadable", .unreadable), ("privacy", .privacy("said")), ("forbidden", .notShared),
        ("no_link", .offline), ("no-link", .offline), ("unknown_service", .macOutdated),
        ("stalled", .stalled), ("timeout", .stalled), ("dropped", .stalled), ("closed", .stalled),
        ("bad_request", .other("said")), ("changed", .other("said")), ("io", .other("said")),
    ])
    func eachRefusalCodeIsItsReason(code: String, failure: MacFileFailure) {
        #expect(MacFileFailure(refusal: MacFileRefusal(code: code, message: "said")) == failure, "\(code)")
    }

    @Test @MainActor func thePagesNavigationErrorCarriesTheCode() {
        let error = MacFileSchemeHandler.pageError(MacFileRefusal(code: "unreadable", message: "cmux on this Mac can't read this file"), url: nil)
        #expect(MacFileFailure(error) == .unreadable)
        #expect(MacFileFailure(MacFileRefusal(code: "not_found", message: "")) == .missing)
        struct Said: LocalizedError { var errorDescription: String? { "Nope." } }
        #expect(MacFileFailure(Said()) == .other("Nope."))
    }
}

extension MacFileFailure: CustomTestStringConvertible {
    public var testDescription: String { "\(self)" }
}
#endif
