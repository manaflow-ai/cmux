#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

/// Whether the Workspaces page is covered: under a pushed workspace or chat, or behind another
/// tab. `devswitch.workspaces.coveredPause` at `on` (read once a launch; a DEBUG launch forces it
/// with `CMUX_MOBILE_REST_FIX=cover` or `all`): a covered page reads nothing.
///
/// The page and its own views (rows, toolbar, compose button, skeleton, the two watches) each read
/// the store in their bodies, so every Mac update re-ran them for a page nobody saw: the inbox
/// patched, the list's model compared, the toolbar's recent folders rebuilt (2026-12-11, stall
/// stacks with a chat on screen and nothing in it changing). Covered, each body hands back the
/// view it made last (`CoveredFreeze`) and reads only `covered`, so nothing re-runs it until the
/// page starts to show again: `viewWillAppear`, which comes before the first frame of a pop (a
/// finger's back swipe included) and of a tab change, so the page is current as it comes in.
@MainActor
@Observable
final class WorkspacesCover {
    static let pauses = RestFix.on(.workspacesCoveredPause, "on", forced: "cover")

    private(set) var covered = false

    func set(_ value: Bool) {
        guard covered != value else { return }
        covered = value
        #if DEBUG
        ListApplyProbe.shared.count(value ? "ws.cover.on" : "ws.cover.off")
        #endif
    }
}

/// Tells `WorkspacesCover` when the page's controller leaves the screen and when it starts to
/// come back: a child of the page's own controller, so UIKit forwards both to it.
struct WorkspacesCoverProbe: UIViewControllerRepresentable {
    let cover: WorkspacesCover

    func makeUIViewController(context: Context) -> Controller { Controller(cover: cover) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private let cover: WorkspacesCover

        init(cover: WorkspacesCover) {
            self.cover = cover
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a coder") }

        override func loadView() {
            let view = UIView()
            view.isUserInteractionEnabled = false
            view.isHidden = true
            self.view = view
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            cover.set(false)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            cover.set(true)
        }
    }
}

/// A view that, while the page is covered, is the view it made last: its body then reads
/// `covered` alone, so nothing it read before re-runs it.
struct CoveredFreeze<Content: View>: View {
    let cover: WorkspacesCover
    let name: String
    let content: () -> Content
    @State private var kept = Kept()

    init(cover: WorkspacesCover, name: String, content: @escaping () -> Content) {
        self.cover = cover
        self.name = name
        self.content = content
    }

    /// Plain storage: writing it invalidates nothing.
    final class Kept {
        var value: Content?
    }

    var body: Content {
        if cover.covered, let last = kept.value { return last }
        #if DEBUG
        ListApplyProbe.shared.count("ws.live.\(name)")
        #endif
        let made = content()
        kept.value = made
        return made
    }
}

/// While the page is covered its own link follower is held with it; the chosen Mac coming online
/// still moves the link (`MacScope.macToLink`), from this view, which reads the Macs alone.
struct CoveredLinkFollower: View {
    let host: WorkspacesList

    var body: some View {
        Color.clear.onChange(of: host.cover.covered ? host.scope.macToLink(in: host.macs) : nil) { _, id in
            if let id { host.linking?.link(id) }
        }
    }
}

extension WorkspacesList {
    /// `content`, or with `devswitch.workspaces.coveredPause` on, `content` held while the page is covered.
    @ViewBuilder
    func frozen<V: View>(_ name: String, @ViewBuilder _ content: @escaping () -> V) -> some View {
        if WorkspacesCover.pauses {
            CoveredFreeze(cover: cover, name: name, content: content)
        } else {
            content()
        }
    }

    /// The page is covered and waits (`devswitch.workspaces.coveredPause`).
    var waitsCovered: Bool { WorkspacesCover.pauses && cover.covered }
}
#endif
