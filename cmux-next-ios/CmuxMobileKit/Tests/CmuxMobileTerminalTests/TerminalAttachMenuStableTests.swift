#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileRealtime
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// The terminal composer's attach menu (Photo Library, Choose Files, Paste, Camera) is built
/// once and stays the same while the page changes around it. A menu rebuilt while it is open
/// drops the finger's highlight, so its rows could not be picked while an agent worked in the
/// tab: every change to the tab's agent state (its animated title, its status) re-ran the
/// composer, menu included.
@MainActor @Suite(.serialized) struct TerminalAttachMenuStableTests {
    final class StubSession: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    /// The tab as the shell's list has it: an agent runs in it and its title moves.
    @MainActor @Observable final class AgentTab {
        var running = true
        var title = "Working"
    }

    /// A terminal voice source reads the tab from the shell's list, as the app's does.
    @MainActor final class Source: AgentVoiceSource {
        let tab: AgentTab
        let voiceSourceID = "terminal:test:tab"
        init(tab: AgentTab) { self.tab = tab }
        var voiceAgentName: String { tab.title }
        var voiceAvailable: Bool {
            _ = tab.title
            return tab.running
        }
        func startVoiceFeed(_ speak: @escaping @MainActor (String) -> Void) -> AgentVoiceFeed { AgentVoiceFeed {} }
        func sendVoicePrompt(_ text: String) -> String? { nil }
    }

    @MainActor struct Page {
        let model: TerminalModel
        let tab: AgentTab
        let host: UIHostingController<TerminalComposer>
        let window: UIWindow

        /// How many times this page's attach menu was built.
        var builds: Int { TerminalAttachMenuProbe.builds[ObjectIdentifier(model), default: 0] }

        func frames(_ count: Int) {
            for _ in 0 ..< count {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.view.layoutIfNeeded()
            }
        }
    }

    private func page() throws -> Page {
        let model = TerminalModel(session: StubSession(), artifactSource: MockArtifactSource(), title: "menu")
        let tab = AgentTab()
        model.voiceSource = Source(tab: tab)
        let host = UIHostingController(rootView: TerminalComposer(model: model))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let page = Page(model: model, tab: tab, host: host, window: window)
        page.frames(5)
        return page
    }

    /// Voice mode is offered (its button reads the tab's agent state), as on a signed-in phone.
    private func withVoice(_ body: () throws -> Void) rethrows {
        let launcher = AgentVoiceLauncher.shared
        let handler = launcher.handler
        launcher.handler = { _ in }
        defer { launcher.handler = handler }
        try body()
    }

    @Test func theAgentsTitleTickingDoesNotRebuildTheMenu() throws {
        try withVoice {
            let page = try page()
            defer { page.window.isHidden = true }
            let built = page.builds
            try #require(built > 0, "the composer shows its attach menu")
            let spinner = ["·", "✢", "✳", "✶", "✻", "✽"]
            for tick in 0 ..< 30 {
                page.tab.title = "\(spinner[tick % spinner.count]) Working"
                page.frames(1)
            }
            #expect(page.builds - built == 0,
                    "the attach menu was built \(page.builds - built) more times while the agent's title ticked 30 times")
        }
    }

    /// Whatever else the composer redraws for (the draft, the send circle) leaves the menu as it is.
    @Test func typingDoesNotRebuildTheMenu() throws {
        let page = try page()
        defer { page.window.isHidden = true }
        let built = page.builds
        try #require(built > 0, "the composer shows its attach menu")
        for letter in "hello world" {
            page.model.composerText.append(letter)
            page.frames(1)
        }
        #expect(page.builds - built == 0,
                "the attach menu was built \(page.builds - built) more times while 11 letters were typed")
    }
}
#endif
