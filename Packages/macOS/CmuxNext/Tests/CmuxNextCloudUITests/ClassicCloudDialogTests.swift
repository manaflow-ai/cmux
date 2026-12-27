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

    /// Rename asks in the pane's own dialog; only a tab can go back to its own title.
    @Test func renamingAsksForTheNameAndOnlyATabCanClearIt() {
        #expect(ClassicCloudController.nameQuestion("zsh", clears: true).buttons.map(\.id).contains(ClassicCloudController.clearButton))
        #expect(!ClassicCloudController.nameQuestion("api", clears: false).buttons.map(\.id).contains(ClassicCloudController.clearButton))
        let rename = ClassicCloudController.renameButton
        #expect(ClassicCloudController.newName(rename, " web ", from: "api") == "web")
        #expect(ClassicCloudController.newName(rename, "api", from: "api") == nil)
        #expect(ClassicCloudController.newName(rename, "  ", from: "api") == nil)
        #expect(ClassicCloudController.newName("cancel", "web", from: "api") == nil)
        #expect(ClassicCloudController.newName(ClassicCloudController.clearButton, "zsh", from: "zsh") == "")
    }

    /// A link that arrives once Invite is closed copies nothing over what the person copied since.
    @Test(arguments: [false, true]) func aLateInviteLinkIsNotCopied(closed: Bool) async {
        let (asked, ask) = AsyncStream<Void>.makeStream(), (answers, answer) = AsyncStream<Void>.makeStream(), (ends, end) = AsyncStream<Void>.makeStream()
        var copied: [String] = []
        let card = ClassicCloudInviteCard(team: "Team", actions: .init(
            seats: { nil }, send: { _, _ in [] },
            link: {
                defer { end.yield() }
                ask.yield()
                for await _ in answers { break }
                return "https://example.com/invite"
            },
            copy: { copied.append($0) }, errorText: { "\($0)" }, manage: {}))
        card.copyLink()
        for await _ in asked { break }
        if closed { card.didClose() }
        answer.yield()
        for await _ in ends { break }
        for _ in 0..<20 { await Task.yield() }
        #expect(copied == (closed ? [] : ["https://example.com/invite"]))
        #expect(card.form.status == (closed ? .none : .linkCopied))
    }

    @Test func newMachineFieldsShareBothEdges() throws {
        let sheet = ClassicCloudMachineSheet(form: .init(limits: nil, machines: []), actions: .init(
            load: { (nil, [], nil) }, editNetwork: { _, _ in nil }, openPage: { _ in }, upgrade: {}))
        sheet.layoutSubtreeIfNeeded()
        let controls = views(in: sheet)
        let field = try #require(controls.first { $0 is ThemedFieldBox })
        let bounds = field.convert(field.bounds, to: sheet)
        #expect(abs(bounds.maxX - (sheet.bounds.width - sheet.stack.edgeInsets.right)) <= 1)
        let menus = controls.compactMap { $0 as? ThemedPopUpButton }
        #expect(menus.count == 3)
        for menu in menus {
            let rect = menu.convert(menu.bounds, to: sheet)
            #expect(abs(rect.minX - bounds.minX) <= 1)
            #expect(abs(rect.maxX - bounds.maxX) <= 1)
            #expect(abs(rect.height - bounds.height) <= 1)
        }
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
