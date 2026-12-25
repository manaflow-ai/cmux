#if os(iOS)
import QuartzCore
import SwiftUI

/// A pushed workspace page's content, drawn from the display frame after the push's first one.
///
/// The push's first frame builds the destination's hosting controller, lays out the navigation
/// transition and morphs the list's bar into the page's Back and Tabs. Building the page's tabs
/// screen (its strip, the tab's page and an agent chat's transcript) in that same frame made it one
/// frame of 140 to 220 ms on every open of a workspace (the chat bench's `open` pass). Here that
/// frame draws the page's ground only; the content is built at the next display frame, while the
/// render server already runs the push's slide, so neither frame carries both costs. The page's
/// bar items, its accessibility container and its handlers are the screen's own and stay in the
/// first frame, so the system push, its Back and the bar's morph are unchanged.
struct PageAfterPushFrame<Content: View>: View {
    @State private var shown = PushFirstFrame.contentInFirstFrame
    @ViewBuilder let content: () -> Content

    var body: some View {
        if shown {
            content()
        } else {
            // The page's ground is the screen's own background, under this.
            Color.clear
                .onAppear { PushFirstFrame.afterThisFrame { shown = true } }
        }
    }
}

@MainActor
enum PushFirstFrame {
    /// DEBUG and Demo builds: `CMUX_MOBILE_PAGE_AFTER_PUSH=0` builds the page in the push's first
    /// frame, as before, for A/B runs of the chat bench on one build.
    static var contentInFirstFrame: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["CMUX_MOBILE_PAGE_AFTER_PUSH"] == "0"
        #else
        false
        #endif
    }

    /// Runs `body` once, at the first display frame after the one being built now (a `CADisplayLink`
    /// added now first fires once this frame's work and commit are done).
    static func afterThisFrame(_ body: @escaping @MainActor () -> Void) {
        NextDisplayFrame(body).start()
    }
}

/// One `CADisplayLink` callback, then gone. The link holds this target until it is invalidated.
@MainActor
final class NextDisplayFrame: NSObject {
    private var body: (@MainActor () -> Void)?
    private var link: CADisplayLink?

    init(_ body: @escaping @MainActor () -> Void) {
        self.body = body
    }

    func start() {
        guard link == nil, body != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func frame() {
        link?.invalidate()
        link = nil
        let body = self.body
        self.body = nil
        body?()
    }
}
#endif
