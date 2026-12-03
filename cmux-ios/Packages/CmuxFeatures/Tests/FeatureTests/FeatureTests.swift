import CmuxCore
import Foundation
import Testing
@testable import AppShell
@testable import FeedFeature
@testable import HomeFeature
@testable import WorkspacesFeature

@MainActor
@Suite struct FeatureTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func homePutsPinnedFirstThenNewest() {
        let arranged = HomeModel.arrange(SampleData.conversations(now: now), matching: "")
        #expect(arranged.first?.id == "chief")
        #expect(arranged.dropFirst().map(\.id) == ["c1", "c2", "c3", "c4"])
    }

    @Test func homeSearchMatchesTitleAndPreview() {
        #expect(HomeModel.arrange(SampleData.conversations(now: now), matching: "rust").map(\.id) == ["c4"])
        #expect(HomeModel.arrange(SampleData.conversations(now: now), matching: "draft").map(\.id) == ["c3"])
    }

    @Test func workspacesFilterByMac() {
        let arranged = WorkspacesModel.arrange(SampleData.workspaces(now: now), mac: "mini", matching: "")
        #expect(arranged.map(\.id) == ["w3", "w4"])
    }

    @Test func feedCountsAndMarksRead() async {
        let model = FeedModel(client: Dependencies.sample(delay: .zero).feed)
        await model.load()
        #expect(model.needsYouCount == 2)
        await model.setRead("f1", true)
        #expect(model.needsYouCount == 1)
        model.filter = .errors
        #expect(model.visible.value?.map(\.id) == ["f4"])
    }

    @Test func feedPutsMarkBackWhenTheServiceFails() async {
        struct Boom: Error {}
        let model = FeedModel(client: FeedClient(list: { SampleData.feed() }, markRead: { _, _ in throw Boom() }))
        await model.load()
        await model.setRead("f1", true)
        #expect(model.items.value?.first { $0.id == "f1" }?.isRead == false)
    }

    @Test func sessionDrivesTheRoot() async {
        let app = AppModel(dependencies: .sample(startsSignedIn: false, delay: .zero))
        #expect(app.destination == .launching)
        await app.start()
        #expect(app.destination == .welcome)
        app.signedIn(SampleData.account)
        #expect(app.destination == .shell(SampleData.account))
        #expect(app.shell != nil)
        await app.signOut()
        #expect(app.destination == .welcome)
        #expect(app.shell == nil)
    }
}
