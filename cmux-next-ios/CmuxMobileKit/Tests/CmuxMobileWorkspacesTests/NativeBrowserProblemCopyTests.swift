#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A Mac file's card on the phone says the reason it failed, names the Mac once, and offers the
/// action that helps (Aziz's proof.html card, 2026-12-19: the Mac named three times, "isn't on the
/// Mac anymore" beside "the mirrored page can show it").
@MainActor
struct NativeBrowserProblemCopyTests {
    let mac = "Aziz's MacBook Pro (NIGHTLY)"
    let file = URL(string: "file:///Users/aziz/Desktop/proof.html")!

    func copy(_ failure: MacFileFailure, canMirror: Bool = true) -> NativeBrowserProblemCopy {
        let problem = BrowserTabModel.Problem(url: file, isMacOnly: true, isPrivateNetwork: false, message: "", macFile: failure)
        return NativeBrowserProblemCopy(problem, macName: mac, canMirror: canMirror)
    }

    nonisolated static let all: [MacFileFailure] = [.missing, .unreadable, .offline, .macOutdated, .stalled, .notText, .other("")]

    @Test(arguments: all)
    func namesTheMacOnceAndNeverContradictsItself(_ failure: MacFileFailure) {
        let card = copy(failure)
        let text = card.title + " " + card.message
        #expect(text.components(separatedBy: mac).count - 1 <= 1, "\(failure): \(text)")
        #expect(!text.contains("mirrored page can show"), "\(failure): \(text)")
        #expect(card.primary != nil, "\(failure): an action")
    }

    @Test func eachReasonHasItsOwnTitle() {
        let titles = Self.all.map { copy($0).title }
        #expect(Set(titles).count == titles.count, "\(titles)")
    }

    @Test func aFileTheMacCantReadIsNotCalledGone() {
        let card = copy(.unreadable)
        #expect(!card.message.contains("anymore") && !card.title.contains("not found"))
        #expect(card.message.contains("permission"))
        #expect(card.primary == .mirror && card.secondary == .retry, "the Mac's own browser can read it")
    }

    @Test func aMissingFileTriesAgainFirst() {
        let card = copy(.missing)
        #expect(card.title == "File not found")
        #expect(card.primary == .retry && card.secondary == .mirror)
    }

    @Test func offlineOffersNoMirror() {
        let card = copy(.offline, canMirror: false)
        #expect(card.primary == .retry && card.secondary == nil)
    }

    @Test func withoutALinkTheOtherActionTakesTheCapsule() {
        let card = copy(.unreadable, canMirror: false)
        #expect(card.primary == .retry && card.secondary == nil)
        #expect(copy(.notText, canMirror: false).primary == nil)
    }

    @Test func theMacsOwnSentenceShowsForAnyOtherFailure() {
        #expect(copy(.other("The file changed while downloading. Try again.")).message == "The file changed while downloading. Try again.")
        #expect(copy(.other("")).message == "Something went wrong reading proof.html from \(mac).")
    }

    @Test func loadingSaysWhereItComesFromAndOffersMirrorAsText() {
        let card = NativeBrowserProblemCopy.loading(file: file, macName: mac, canMirror: true)
        #expect(card.title == "Opening proof.html" && card.message == "From \(mac)")
        #expect(card.primary == nil && card.secondary == .mirror)
    }

    @Test func errorsClassify() {
        #expect(MacFileFailure(MacFileReadError(.missing)) == .missing)
        #expect(MacFileFailure(MacHTMLUnavailable()) == .offline)
        #expect(MacFileFailure(CancellationError()) == .offline, "the link went away during the read")
        struct Said: LocalizedError { var errorDescription: String? { "Nope." } }
        #expect(MacFileFailure(Said()) == .other("Nope."))
    }

    /// The tab's model keeps the reader's reason (not a sentence) for its card, and says it is
    /// reading while the Mac's file is on its way.
    @Test func theModelKeepsTheReasonAndTheReadingState() async {
        let model = BrowserTabModel(url: nil, guardsMacAddresses: true)
        model.readMacHTML = { _ in
            try await Task.sleep(for: .milliseconds(20))
            throw MacFileReadError(.unreadable, message: "cmux on this Mac can't read this file")
        }
        model.load(file)
        #expect(model.readingMacFile == file, "reading at once, before the Mac answers")
        for _ in 0..<400 where model.problem == nil { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.problem?.macFile == .unreadable)
        #expect(model.readingMacFile == nil)
    }
}

extension MacFileFailure: CustomTestStringConvertible {
    public var testDescription: String { "\(self)" }
}
#endif
