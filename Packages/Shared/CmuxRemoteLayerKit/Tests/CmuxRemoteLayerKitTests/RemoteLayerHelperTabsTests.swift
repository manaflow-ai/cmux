@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire
import Foundation
import Testing

/// The helper's side of PROTOCOL.md, "Tabs that last": what it saved is deleted on `gone` alone.
@MainActor @Suite struct RemoteLayerHelperTabsTests {
    typealias Status = RemoteLayerHelper.TabStatus

    /// cmux's end: the questions sent to it, while it is connected.
    @MainActor final class Cmux {
        var questions: [RemoteLayerMessage.TabsCheck] = []
        var takes = true
        func connect(_ tabs: RemoteLayerTabQuestions) {
            tabs.connected { [self] message in
                guard takes, case .tabsCheck(let check) = message else { return false }
                questions.append(check)
                return true
            }
        }
    }

    static func link(_ tab: Int) throws -> URL { try #require(URL(string: "cmux://tab/tab_\(tab)")) }

    @Test func cleaningUpDeletesOnlyWhatIsGone() throws {
        let tabs = RemoteLayerTabQuestions(), cmux = Cmux()
        let links = try (1...5).map(Self.link)
        var deleted: [URL] = []
        tabs.cleanUp = ({ links }, { deleted.append($0) })
        tabs.runCleanUp()
        #expect(cmux.questions.isEmpty, "no cmux yet")
        cmux.connect(tabs)
        let question = try #require(cmux.questions.first)
        #expect(question.links == links.map(\.absoluteString))
        // The fifth is not answered at all, the fourth in a word this SDK does not know.
        let answer = zip(links, ["open", "reopenable", "gone", "archived"]).map { ($0.absoluteString, $1) }
        tabs.answered(.init(id: question.id, tabs: Dictionary(uniqueKeysWithValues: answer)))
        #expect(deleted == [links[2]])
        // An answer to nothing it asked.
        tabs.answered(.init(id: question.id, tabs: [links[0].absoluteString: "gone"]))
        #expect(deleted == [links[2]])
    }

    /// The next cmux is asked again: a tab can go while the helper is not running.
    @Test func everyConnectionAsksAgain() throws {
        let tabs = RemoteLayerTabQuestions(), cmux = Cmux(), link = try Self.link(1)
        var deleted: [URL] = []
        tabs.cleanUp = ({ [link] }, { deleted.append($0) })
        cmux.connect(tabs)
        tabs.disconnected()
        #expect(deleted.isEmpty)
        cmux.connect(tabs)
        #expect(cmux.questions.map(\.id) == [1, 2])
        tabs.answered(.init(id: 1, tabs: [link.absoluteString: "gone"]))
        #expect(deleted.isEmpty, "the answer of the cmux that left")
        tabs.answered(.init(id: 2, tabs: [link.absoluteString: "gone"]))
        #expect(deleted == [link])
    }

    @Test func manyLinksGoInSeveralQuestions() throws {
        let tabs = RemoteLayerTabQuestions(), cmux = Cmux(), limit = RemoteLayerMessage.TabsCheck.limit
        let links = try (0..<(limit + 1)).map(Self.link)
        tabs.cleanUp = ({ links }, { _ in })
        cmux.connect(tabs)
        #expect(cmux.questions.map(\.links.count) == [limit, 1])
    }

    /// An older cmux, one that left before it answered, and one whose socket is full: all are `unknown`.
    @Test func withoutAnAnswerATabIsUnknown() async throws {
        let link = try Self.link(1)
        let helper = RemoteLayerHelper(name: "tabs-test") { _, _ in RemoteLayerSurface(view: .init()) }
        #expect(await helper.tabStatus(of: [link]) == [link: .unknown])
        let tabs = RemoteLayerTabQuestions(), cmux = Cmux()
        cmux.connect(tabs)
        var answers: [[URL: Status]] = []
        tabs.ask([link]) { answers.append($0) }
        tabs.disconnected()
        cmux.takes = false
        cmux.connect(tabs)
        tabs.ask([link]) { answers.append($0) }
        #expect(answers == [[link: .unknown], [link: .unknown]])
    }
}
