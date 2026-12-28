import AppKit
@testable import CmuxNextAgentPane
import Testing

/// A split's New Tab page (NewTabPage.split) shares the Cmd-T context of its source pane. The
/// spare it adopts was prepared with that Cmd-T context (NewTabSparePool.prepareParked): the two draw one screen,
/// so the page keeps its mounted screen instead of remounting (webviews newtab/adoption.ts
/// `sameNewTabScreen`). A remount showed the spare's old screen until the new one painted, after the split.
@MainActor @Suite
struct NewTabSplitSameScreenTests {
    static let prepared = AgentPaneNewTab(kind: .agent, cwd: "/project", home: "/home")

    @Test func aSplitsInputTokenDrawsTheCmdTScreen() {
        var split = Self.prepared
        split.inputToken = "split-token"
        #expect(Self.prepared.drawsSameScreen(as: split))
        #expect(split.drawsSameScreen(as: Self.prepared))
    }

    @Test func anotherFolderOrADraftStillRemounts() {
        var folder = Self.prepared
        folder.cwd = "/other"
        #expect(!Self.prepared.drawsSameScreen(as: folder))
        var draft = Self.prepared
        draft.draft = "left over" // the field reads its draft at mount
        #expect(!Self.prepared.drawsSameScreen(as: draft))
    }

    @Test func aSplitsStartAsKeepsBaseScreenAndFindsPrefetchedSplitCover() {
        var split = Self.prepared
        split.inputToken = "cmd-d-token"
        split.startAs = AgentChatStartPick(harness: "codex", model: "gpt-5.4", place: .local)

        #expect(!Self.prepared.drawsSameScreen(as: split))
        #expect(Self.prepared.drawsSameBaseScreen(as: split))
        #expect(Self.prepared.hasSameFolder(as: split))
        #expect(Self.prepared.keepsCoverScreen(for: split))
        #expect(!split.keepsCoverScreen(for: Self.prepared), "a split screen's cover must not cover a generic Cmd-T spare")

        let frames = AgentPaneNewTabFrame()
        let pane = CGSize(width: 600, height: 800)
        let place = CGRect(x: 0, y: 40, width: 600, height: 760)
        let prefetched = AgentPagePicture(image: NSImage(size: place.size), page: place, pane: pane)
        frames.store(prefetched, appearance: .darkAqua, generation: frames.generation, screen: Self.prepared)

        #expect(frames.picture(size: pane, appearance: .darkAqua, screen: split)?.image === prefetched.image,
                "Cmd-D split must reuse the prefetched split-width cover instead of showing blank ground")

        // A split-specific cover stored at the same size must not evict the generic spare cover or answer a generic Cmd-T ask.
        let cloudSplitPicture = AgentPagePicture(image: NSImage(size: place.size), page: place, pane: pane)
        var cloudSplit = Self.prepared
        cloudSplit.startAs = AgentChatStartPick(harness: "claude-code", place: .cloud)
        frames.store(cloudSplitPicture, appearance: .darkAqua, generation: frames.generation, screen: cloudSplit)
        #expect(frames.picture(size: pane, appearance: .darkAqua, screen: Self.prepared)?.image === prefetched.image)
        #expect(frames.picture(size: pane, appearance: .darkAqua, screen: cloudSplit)?.image === cloudSplitPicture.image)
    }
}
