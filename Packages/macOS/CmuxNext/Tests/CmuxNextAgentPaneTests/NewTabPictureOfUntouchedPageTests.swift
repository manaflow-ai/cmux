import AppKit
@testable import CmuxNextAgentPane
import Testing

/// A New Tab page that a pane shows gives the app's kept picture 400 ms after it painted
/// (``AgentPaneNewTabFrame/capture(_:in:)``), and nothing asked whether a person had used the page by then: letters
/// typed in those 400 ms were in the picture, and the next New Tab page of that screen stood over them until it
/// painted. Since a page under its address row finds its kept picture, that picture is drawn.
///
/// A page a person used gives no picture, asked when the capture starts and when its snapshot is back; and a
/// picture taken from a shown page goes when that page then says it was used with no mark of the host before it.
/// Counts only: no page, no daemon.
@MainActor @Suite
struct NewTabPictureOfUntouchedPageTests {
    private static let pane = CGSize(width: 907, height: 643), other = CGSize(width: 451, height: 643)
    private static let place = CGRect(x: 0, y: 40, width: 907, height: 603)

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func page(in folder: String) -> AgentPaneNewTab { AgentPaneNewTab(kind: .agent, cwd: folder) }

    private func model(in folder: String) -> AgentPaneModel { AgentPaneModel(host: NoHost(), newTab: page(in: folder)) }

    private func picture(of pane: CGSize = NewTabPictureOfUntouchedPageTests.pane) -> AgentPagePicture {
        AgentPagePicture(image: NSImage(size: Self.place.size), page: Self.place, pane: pane)
    }

    @Test func aPageNobodyUsedGivesItsPicture() {
        let frames = AgentPaneNewTabFrame()
        #expect(frames.givesPicture(model(in: "/work/here")))
        #expect(frames.report["capture_touched"] == 0)
    }

    @Test func aPageThatGotAKeyGivesNoPicture() {
        let frames = AgentPaneNewTabFrame(), shown = model(in: "/work/here")
        shown.hostTouch.mark("key")
        #expect(!frames.givesPicture(shown), "a page the host marked as typed in was pictured")
        #expect(frames.report["capture_touched"] == 1)
        // The snapshot's return asks again, and is counted again.
        #expect(!frames.givesPicture(shown))
        #expect(frames.report["capture_touched"] == 2)
    }

    @Test func aPageThatGotAClickAScrollAPasteOrADropGivesNoPicture() {
        for input in ["mouse", "scroll", "paste", "drop", "dictation", "type-ahead", "held-key"] {
            let frames = AgentPaneNewTabFrame(), shown = model(in: "/work/here")
            shown.hostTouch.mark(input)
            #expect(!frames.givesPicture(shown), "a page marked by \(input) was pictured")
            #expect(frames.report["capture_touched"] == 1, "\(input)")
        }
    }

    @Test func aPageThatReportedTextInItsFieldGivesNoPicture() async {
        let frames = AgentPaneNewTabFrame(), shown = model(in: "/work/here")
        _ = await shown.respond(to: .unsentDraft("typed"))
        #expect(shown.userTouched, "fixture: the page's draft report did not count as a use")
        #expect(!frames.givesPicture(shown), "a page that reported text in its field was pictured")
        #expect(frames.report["capture_touched"] == 1)
    }

    @Test func aPictureGoesWhenItsShownPageSaysItWasUsedUnseen() {
        let frames = AgentPaneNewTabFrame()
        let shown = model(in: "/work/here"), beside = model(in: "/work/there")
        let (ofShown, ofBeside, ofParked) = (picture(), picture(), picture(of: Self.other))
        frames.store(ofShown, appearance: .darkAqua, generation: frames.generation, screen: page(in: "/work/here"), from: shown)
        frames.store(ofBeside, appearance: .darkAqua, generation: frames.generation, screen: page(in: "/work/there"), from: beside)
        // A parked page's picture names no page: nobody can use a page that is parked.
        frames.store(ofParked, appearance: .darkAqua, generation: frames.generation, screen: page(in: "/work/here"))
        #expect(frames.report["kept"] == 3)

        // The page says it was used and the host saw no input go to it: what it shows may be in its picture.
        frames.pageReportedTouch(shown)
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: page(in: "/work/here")) == nil,
                "the picture of a page that was used unseen is still kept")
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: page(in: "/work/there"))?.image === ofBeside.image,
                "another page's picture went with it")
        #expect(frames.picture(size: Self.other, appearance: .darkAqua, screen: page(in: "/work/here"))?.image === ofParked.image,
                "a parked page's picture went with it")
        #expect(frames.report["dropped_touched"] == 1)
        #expect(frames.report["kept"] == 2)
        // Said again, nothing more goes.
        frames.pageReportedTouch(shown)
        #expect(frames.report["dropped_touched"] == 1)
    }

    @Test func aPictureTakenBeforeInputTheHostSawStays() {
        let frames = AgentPaneNewTabFrame(), shown = model(in: "/work/here")
        let kept = picture()
        frames.store(kept, appearance: .darkAqua, generation: frames.generation, screen: page(in: "/work/here"), from: shown)
        // The host marks the key before the page gets it: the picture is older than the letter.
        shown.hostTouch.mark("key")
        frames.pageReportedTouch(shown)
        #expect(frames.picture(size: Self.pane, appearance: .darkAqua, screen: page(in: "/work/here"))?.image === kept.image,
                "a picture taken before a key the host saw was dropped: the next cold page of this screen draws none")
        #expect(frames.report["dropped_touched"] == 0)
        // No new picture comes from that page.
        #expect(!frames.givesPicture(shown))
    }

    /// Through the model, on the app's one store (`AgentPaneNewTabFrame.shared`), which other suites of the process
    /// also change: a run in which one changed its content between the picture and the report proves nothing here
    /// and stops.
    @Test func thePagesFirstReportOfAUseReachesTheStore() async {
        let shared = AgentPaneNewTabFrame.shared, shown = model(in: "/work/\(UUID().uuidString)")
        let size = CGSize(width: 911, height: 673), screen = shown.newTab
        let today = shared.generation, dropped = shared.counts.droppedTouched
        shared.store(AgentPagePicture(image: NSImage(size: size), page: CGRect(origin: .zero, size: size), pane: size),
                     appearance: .darkAqua, generation: today, screen: screen, from: shown)
        let kept = shared.picture(size: size, appearance: .darkAqua, screen: screen) != nil
        _ = await shown.respond(to: .unsentDraft("typed"))
        guard kept, shared.generation == today else { return }
        #expect(shared.picture(size: size, appearance: .darkAqua, screen: screen) == nil,
                "the page reported a use the host did not see, and its picture is still kept")
        #expect(shared.counts.droppedTouched > dropped)
    }
}
