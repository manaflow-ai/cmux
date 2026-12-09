import AppKit
@testable import CmuxNextAgentPane
import Testing

/// Verifies the Rust-backed New Tab search/intent model (`cmux-home-rules::newtab` + fallback)
/// and the thin AppKit floating overlay lifecycle (`NativeNewTabOverlayController`).
@MainActor
@Suite(.serialized, .closesItsWindows)
struct NativeNewTabOverlayTests {
    private static func samplePage() -> AgentPaneNewTab {
        let omnibar = AgentPaneOmnibar(
            tabs: [AgentPaneOmnibar.Tab(id: "t1", kind: .browser, title: "Docs", detail: "docs.rs", workspace: "rust")],
            workspaces: [AgentPaneOmnibar.Workspace(id: "w1", name: "cmux")],
            actions: [AgentPaneOmnibar.Action(id: "splitRight", title: "Split Right", detail: "Pane")],
            history: [AgentPaneOmnibar.Page(url: "https://example.com/", title: "Example")]
        )
        return AgentPaneNewTab(kind: .agent, omnibar: omnibar)
    }

    @Test func bangPrefixStaysOnLeadRowSoHostTypesWithoutAutoExecuting() {
        let model = NativeNewTabModel(page: Self.samplePage(), actions: NativeNewTabActions()); model.ranksInRust = true
        #expect(model.kind == .agent)
        model.text = "!cargo test"
        #expect(model.resolvedKind == .agent)
        #expect(model.rows.first == .ask("!cargo test"))
    }

    @Test func cycleKindWrapsForwardAndBackward() {
        let model = NativeNewTabModel(page: Self.samplePage(), actions: NativeNewTabActions()); model.ranksInRust = true
        #expect(model.kind == .agent)
        model.cycleKind()
        #expect(model.kind == .terminal)
        model.cycleKind()
        #expect(model.kind == .browser)
        model.cycleKind(reverse: true)
        #expect(model.kind == .terminal)
    }

    @Test func commitDismissesOverlayBeforeExecutingHostActionUnlessRefused() {
        var events: [String] = []
        let actions = NativeNewTabActions(
            submit: { text, kind, _, _ in events.append("submit:\(kind.rawValue):\(text)") },
            canSubmit: { text, _, _, _ in !text.contains("forbidden") }
        )
        let model = NativeNewTabModel(page: Self.samplePage(), actions: actions); model.ranksInRust = true
        model.onDismiss = { events.append("dismiss") }

        model.text = "forbidden link"
        model.commit()
        #expect(events.isEmpty, "refused submit must not dismiss or submit")

        model.kind = .terminal
        model.text = "ls -la"
        model.commit()
        #expect(events == ["dismiss", "submit:terminal:ls -la"])
    }

    @Test func overlayControllerReportsVisibilityAndTogglesCleanly() {
        _ = NSApplication.shared
        let controller = NativeNewTabOverlayController()
        var visibility: [Bool] = []
        controller.onVisibilityChange = { open, _ in visibility.append(open) }
        controller.prepare()
        #expect(!controller.isVisible)

        let model = NativeNewTabModel(page: Self.samplePage(), actions: NativeNewTabActions()); model.ranksInRust = true
        var presented = false
        let handled = controller.openOrToggle(
            enabled: true,
            reusingShown: false,
            window: nil,
            anchor: nil,
            makeModel: { model },
            afterPresent: { _ in presented = true }
        )
        #expect(handled)
        #expect(presented)
        #expect(controller.isVisible)
        #expect(visibility == [true])
        if let panel = controller.visiblePanel {
            #expect(controller.owns(panel))
        }

        // Calling openOrToggle again with reusingShown == false dismisses the overlay.
        _ = controller.openOrToggle(
            enabled: true,
            reusingShown: false,
            window: nil,
            anchor: nil,
            makeModel: { model },
            afterPresent: { _ in }
        )
        #expect(!controller.isVisible)
        #expect(visibility == [true, false])
    }
}
