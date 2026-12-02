import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import QuartzCore
import Testing

/// A tab show in tree (fork API 39), without Chromium: a fake fork that moves a stand-in page into the host's container
/// as `-inTreeAdopt` does (the page's `WebContentsViewCocoa` in as the bottom subview, unhidden, holding a layer-hosting
/// `RenderWidgetHostViewCocoa` with Chromium's flipped layer). At every in-tree tab show Chromium's activation takes the
/// page out of the headless window's Views host and the fork moves it back in, and a Core Animation implicit action on
/// its layers faded the page in from its background colour over a quarter second (devbuild-58 check 4: alpha 0, 0.40,
/// 0.65, 0.83, 0.93, 0.98, 1, a display frame apart). The page's views move with implicit actions off, and none of its
/// layers has an implicit action left for the keys that faded or moved it.
@MainActor
@Suite(.serialized) struct CEFInTreeTabShowTests {
    /// Blocks waiting for the end of the run-loop turn.
    final class Turn {
        private var blocks: [@MainActor @Sendable () -> Void] = []
        func add(_ block: @escaping @MainActor @Sendable () -> Void) { blocks.append(block) }
        func end() {
            let due = blocks
            blocks = []
            for block in due { block() }
        }
    }

    /// One tab's page as Chromium builds it: a `WebContentsViewCocoa` stand-in holding a layer-hosting view (its own
    /// layer, as `RenderWidgetHostNSViewBridge` sets it) with a flipped sublayer and a remote layer stand-in.
    final class Page {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let background = CALayer()
        let flipped = CALayer()
        let remote = CALayer()

        init() {
            view.wantsLayer = true
            flipped.isGeometryFlipped = true
            flipped.addSublayer(remote)
            background.addSublayer(flipped)
            content.layer = background
            content.wantsLayer = true
            view.addSubview(content)
            // ViewsHostableDetach hid it before the fork moves it in.
            view.isHidden = true
        }

        var layers: [CALayer] { [view.layer, background, flipped, remote].compactMap { $0 } }
    }

    /// The fork side: each browser's page goes into the container the embedder names, as `-inTreeAdopt` moves it.
    /// `actionsOffAtMove` records whether implicit actions were off in each move.
    final class FakeFork {
        private(set) var pages: [Int32: Page] = [:]
        private(set) var actionsOffAtMove: [Bool] = []

        func page(_ browser: Int32) -> Page {
            if let page = pages[browser] { return page }
            let page = Page()
            pages[browser] = page
            return page
        }

        var calls: CEFInTreeCalls {
            CEFInTreeCalls(setInTreeHosting: { [self] browser, container in
                let page = self.page(browser)
                guard let container else {
                    page.view.removeFromSuperview()
                    return nil
                }
                actionsOffAtMove.append(CATransaction.disableActions())
                if page.view.superview !== container {
                    page.view.removeFromSuperview()
                    container.addSubview(page.view, positioned: .below, relativeTo: nil)
                }
                page.view.isHidden = false
                return page.view
            }, contentView: { [self] browser in pages[browser]?.content })
        }

        /// Chromium shows another tab of the window: the page it hides leaves the container (`-inTreeContentsDetached:`).
        func detach(_ browser: Int32) {
            pages[browser]?.view.removeFromSuperview()
        }
    }

    private func withInTreeOn(_ body: () throws -> Void) rethrows {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        try body()
    }

    /// The keys an implicit action would animate on `layer` now (an action that is a `CAAnimation`).
    private func animatedKeys(_ layer: CALayer) -> [String] {
        CEFInTreePageView.quietActionKeys.filter { layer.action(forKey: $0) is CAAnimation }
    }

    /// What a show changes on the page's layers after the move, outside any transaction of the fork's or Chromium's
    /// (AppKit applying the views' hidden state and frame to their layers): nothing may start an animation.
    private func showChanges(on page: Page) {
        page.background.isHidden = true
        page.background.isHidden = false
        page.background.bounds = CGRect(x: 0, y: 0, width: 410, height: 310)
        page.flipped.frame = page.background.bounds
        page.remote.opacity = 0.5
        page.remote.opacity = 1
    }

    @Test func theFirstAdoptionMovesThePageInWithNoImplicitAction() {
        withInTreeOn {
            let turn = Turn()
            let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let hosting = CEFInTreeHosting(schedule: { turn.add($0) })
            hosting.view = host
            let fork = FakeFork()

            #expect(hosting.pageWindowCreated(browser: 9, calls: fork.calls))
            turn.end()  // the creation stack returned: the page comes into the tree
            #expect(hosting.isInTree)
            #expect(fork.actionsOffAtMove == [true], "the fork moved the page's views with implicit actions on")

            let page = fork.page(9)
            #expect(page.view.superview === hosting.container)
            for layer in page.layers {
                #expect(animatedKeys(layer).isEmpty, "a page layer still animates \(animatedKeys(layer))")
            }
            showChanges(on: page)
            for layer in page.layers {
                #expect(layer.animationKeys() == nil, "a show faded or moved a page layer: \(layer.animationKeys() ?? [])")
            }
        }
    }

    @Test func aTabSwitchAndBackMovesEachPageInWithNoImplicitAction() {
        withInTreeOn {
            let turn = Turn()
            let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let hosting = CEFInTreeHosting(schedule: { turn.add($0) })
            hosting.view = host
            let fork = FakeFork()
            #expect(hosting.pageWindowCreated(browser: 9, calls: fork.calls))
            turn.end()

            // Tab A (browser 10) shows: Chromium's activation took tab B's page out; the host asks for A's.
            fork.detach(9)
            hosting.pageShown(browser: 10)
            #expect(fork.page(10).view.superview === hosting.container)
            // Tab B shows again.
            fork.detach(10)
            hosting.pageShown(browser: 9)
            #expect(fork.page(9).view.superview === hosting.container)

            #expect(fork.actionsOffAtMove == [true, true, true], "a tab show moved a page with implicit actions on")
            for browser: Int32 in [9, 10] {
                let page = fork.page(browser)
                for layer in page.layers {
                    #expect(animatedKeys(layer).isEmpty, "tab \(browser): a page layer still animates \(animatedKeys(layer))")
                }
                showChanges(on: page)
                for layer in page.layers {
                    #expect(layer.animationKeys() == nil, "tab \(browser): a show faded or moved a page layer")
                }
            }
        }
    }

    @Test func aPageAddedDirectlyToTheContainerIsQuietToo() {
        // The fork adds with `-addSubview:positioned:relativeTo:`; a plain `-addSubview:` (and a layer made as the view
        // enters, `didAddSubview`) takes the same keys.
        let container = CEFInTreePageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let page = Page()
        container.addSubview(page.view)
        for layer in page.layers {
            #expect(animatedKeys(layer).isEmpty, "a page layer still animates \(animatedKeys(layer))")
        }
        // An action a layer names already stays.
        let kept = Page()
        let fade = CABasicAnimation()
        kept.flipped.actions = ["opacity": fade]
        container.addSubview(kept.view, positioned: .below, relativeTo: nil)
        #expect(kept.flipped.actions?["opacity"] === fade)
        #expect(kept.flipped.actions?["hidden"] is NSNull)
    }
}
