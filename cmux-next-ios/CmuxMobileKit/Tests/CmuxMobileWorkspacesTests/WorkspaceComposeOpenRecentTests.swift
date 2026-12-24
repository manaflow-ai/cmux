#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-17: opening or closing Open Recent in the compose panel showed the panel "cut in half
/// momentarily with one half sliding up". The options were a bare stack until they passed the panel's
/// tallest and a new copy inside a scroll view after, so a row that opened past that line swapped one
/// copy for the other mid-animation: two halves on screen, one scrolling up. The options are put on
/// screen once per opening of the panel, however its rows open and close.
@MainActor @Suite(.serialized) struct WorkspaceComposeOpenRecentTests {
    private func frames(_ host: UIViewController, _ count: Int) {
        for _ in 0 ..< count {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.view.layoutIfNeeded()
        }
    }

    @Test func openRecentOpensAndClosesInOneList() throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let mac = MacDevice(id: "studio", name: "Studio", isOnline: true)
        let recents = (1 ... 12).map { "~/code/project-\($0)" }
        let button = WorkspaceComposeButton(
            creator: creator, target: mac, showsMacPicker: false, sameNames: MacNameDisambiguation([mac]),
            recents: recents, tap: nil, options: WorkspaceCreationOptions(directories: true, agents: ["claude"], browser: true),
            macs: [mac], canNewGroup: true, newGroup: {}
        ) { _, _ in }
        WorkspaceComposeProbe.optionsAppeared = 0
        WorkspaceComposeProbe.scrolled = false
        let host = UIHostingController(rootView: button)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        frames(host, 5)
        // The options are laid out, unseen, while the panel is closed, so the probe counts them once.
        let built = WorkspaceComposeProbe.optionsAppeared
        #expect(built == 1, "the panel's options were put on screen \(built) times before it opened")

        WorkspaceComposeDemo.post(.open)
        frames(host, 40)
        #expect(WorkspaceComposeProbe.optionsAppeared == built, "opening the panel put its options on screen again")
        #expect(!WorkspaceComposeProbe.scrolled, "the panel scrolled before Open Recent opened")

        for round in 1 ... 2 {
            WorkspaceComposeDemo.post(.toggleRecent)
            frames(host, 40)
            WorkspaceComposeDemo.post(.toggleRecent)
            frames(host, 40)
            #expect(WorkspaceComposeProbe.optionsAppeared == built,
                    "round \(round): the options were put on screen \(WorkspaceComposeProbe.optionsAppeared - built) more times as Open Recent opened and closed")
        }
        // Twelve folders run past the panel's tallest: the case that swapped the options.
        #expect(WorkspaceComposeProbe.scrolled, "Open Recent never ran past the panel's tallest")
    }
}
#endif
