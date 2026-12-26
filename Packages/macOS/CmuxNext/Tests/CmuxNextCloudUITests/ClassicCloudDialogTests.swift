import AppKit
@testable import CmuxNextCloudUI
import CmuxNextDesign
import Testing

/// The dialogs of the Cloud v1 pane: what a close asks, and rows whose labels are whole.
@MainActor @Suite struct ClassicCloudDialogTests {
    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }

    /// A workspace's terminals end with it and the app has no undo for that, so the close asks. An empty one closes at once.
    @Test func closingAWorkspaceWithTerminalsAsksFirst() throws {
        #expect(ClassicCloudController.closeQuestion(workspace: "api", terminals: 0) == nil)
        let one = try #require(ClassicCloudController.closeQuestion(workspace: "api", terminals: 1))
        #expect(one.title == ClassicCloudStrings.closeWorkspaceTitle("api") && one.title.contains("api"))
        #expect(one.lines == [ClassicCloudStrings.closeWorkspaceOne])
        #expect(one.buttons.last?.id == ClassicCloudController.closeButton && one.buttons.last?.role == .destructive)
        #expect(ClassicCloudController.closeQuestion(workspace: "api", terminals: 3)?.lines == [ClassicCloudStrings.closeWorkspaceOther])
    }

    @Test func closingATerminalAsksFirst() {
        let spec = ClassicCloudController.closeQuestion(terminal: "zsh")
        #expect(spec.title.contains("zsh"))
        #expect(spec.buttons.last?.role == .destructive)
    }

    @Test func theNetworkCardsLabelsAreWhole() throws {
        let card = ClassicCloudNetworkCard(title: "Network", policy: .init(), catalog: .init(presets: [], requiredDomains: nil, agentUpdateDomains: nil), openPage: { _ in })
        card.layoutSubtreeIfNeeded()
        for text in [ClassicCloudStrings.access, ClassicCloudStrings.domains, ClassicCloudStrings.ranges] {
            let label = try #require(views(in: card).compactMap { $0 as? ThemedLabel }.first { $0.stringValue == text })
            #expect(label.frame.width >= label.intrinsicContentSize.width, "\(text)")
        }
    }
}
