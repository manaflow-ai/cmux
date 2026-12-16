#if os(iOS)
@testable import CmuxMobileDesign
@testable import CmuxMobileMarkdown
import Foundation
import SwiftUI
import Testing
import UIKit

/// What the SwiftUI bodies' placement observer (`WebMarkdownPlaces`) and the paint signal cost the main thread, with
/// the renderer's whole cap of web views held: a turn in which nothing moved places no host, a scrolling turn places
/// every host, and the observer goes once no host follows. In the bound suite (serialized with it).
extension FeedWebEngineBoundTests {
    @Test func thePlacementObserverIsIdleAtRestCheapWhileScrollingAndGoesWithItsHosts() async {
        // One-line math bodies: more than the renderer's cap on screen at once.
        let n = 120
        let salt = UUID().uuidString.prefix(8)
        let root = ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(0 ..< n, id: \.self) { index in
                    MarkdownView(markdown: "Step \(index) (\(salt)): $x_{\(index)} = 2^{\(index % 9)}$.", margin: 16)
                }
            }
        }
        let places = WebMarkdownPlaces.shared
        var host: UIHostingController<AnyView>? = UIHostingController(rootView: AnyView(root))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        await Self.frames(window, 10)
        guard let scroller = host.flatMap({ Self.scrollView(in: $0.view) }) else {
            Issue.record("no scroll view in the transcript")
            return
        }
        let mine = NSHashTable<WebMarkdownUIView>.weakObjects()
        // A screen down, so blocks above and below are near: the renderer lends its whole cap.
        scroller.setContentOffset(CGPoint(x: 0, y: 874), animated: false)
        await Self.wait(seconds: 15, in: window, progress: {
            AnyHashable([Self.renderer.census.created, mine.allObjects.filter(\.isShowing).count, Self.blocks(in: scroller, window).onScreen.filter(\.isPainted).count,
                         places.heldCount])
        }) {
            Self.webHosts(in: scroller).forEach(mine.add)
            let shown = Self.blocks(in: scroller, window).onScreen
            return !shown.isEmpty && shown.allSatisfy(\.isPainted) && mine.allObjects.filter(\.isShowing).count >= Self.bound
                && places.heldCount == 0
        }
        let holding = mine.allObjects.filter(\.isShowing).count
        let followed = places.followed
        // Every host's demand is where it is now (none placed stale by the idle turns).
        let inWindow = mine.allObjects.filter { $0.window === window }
        let stale = inWindow.filter { $0.placeDemand() != $0.demand }
        let staleList = stale.prefix(6).map { "[\(Self.needName($0))→\($0.placeDemand()) y=\(Int($0.convert($0.bounds, to: window).minY)) h=\(Int($0.bounds.height))]" }.joined(separator: " ")
        let wanting = inWindow.filter { $0.placeDemand() >= .near }.count
        // Holders this rig's scroll view does not show (none expected: the cap goes to bodies on and near the screen).
        let others = Self.renderer.hostViews.filter { host in !inWindow.contains { $0 === host } }
        let early = Self.renderer.census
        let onNow = Self.blocks(in: scroller, window).onScreen
        let onStates = onNow.map { "\(Self.needName($0))/\($0.isShowing ? "H" : "-")\($0.isPainted ? "P" : "")" }.joined(separator: ",")
        let otherList = others.map { host in
            "[\(Self.needName(host)) win=\(host.window === window) inScroller=\(host.isDescendant(of: scroller)) place=\(host.placeDemand()) h=\(Int(host.bounds.height))]"
        }.joined(separator: " ")

        // At rest: 120 frames.
        places.cost = .init()
        await Self.frames(window, 120)
        let rest = places.cost

        // Scrolling: 120 frames at 8 pt a frame, from the display link.
        let paintBefore = PooledWebView.paintCost
        let madeBefore = Self.renderer.census.created
        places.cost = .init()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var left = 120
            var token: FrameClock.Token?
            token = FrameClock.shared.subscribe { _ in
                Self.webHosts(in: scroller).forEach(mine.add)
                left -= 1
                guard left > 0 else {
                    if let token { FrameClock.shared.unsubscribe(token) }
                    token = nil
                    return done.resume()
                }
                scroller.contentOffset.y += 8
            }
        }
        let scrolling = places.cost
        let scrollMade = Self.renderer.census.created - madeBefore
        let paintAfter = PooledWebView.paintCost
        let reveals = paintAfter.answers - paintBefore.answers
        let paintSeconds = (paintAfter.askSeconds + paintAfter.answerSeconds) - (paintBefore.askSeconds + paintBefore.answerSeconds)
        let paintMax = max(paintAfter.askMax, paintAfter.answerMax)
        await Self.wait(seconds: 6, in: window) { places.heldCount == 0 }

        func us(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1_000_000) }
        let restPerTurn = rest.turns > 0 ? rest.idleSeconds / Double(rest.turns) : 0
        let passMean = scrolling.passes > 0 ? scrolling.passSeconds / Double(scrolling.passes) : 0
        let hostsPerPass = scrolling.passes > 0 ? Double(scrolling.hostsPlaced) / Double(scrolling.passes) : 0
        let placeMean = scrolling.passes > 0 ? scrolling.placeSeconds / Double(scrolling.passes) : 0
        let applyMean = scrolling.passes > 0 ? scrolling.applySeconds / Double(scrolling.passes) : 0
        let made = scrollMade
        Self.report("places", "holding=\(holding) followed=\(followed) wanting=\(wanting) stale=\(stale.count) \(staleList) others=\(others.count) \(otherList) early{\(early)} on=[\(onStates)] {\(Self.renderer.census)} "
            + "rest{turns=\(rest.turns) passes=\(rest.passes) hostsPlaced=\(rest.hostsPlaced) idleUs/turn=\(us(restPerTurn)) idleMaxUs=\(us(rest.idleMax))} "
            + "scroll{turns=\(scrolling.turns) passes=\(scrolling.passes) hostsPerPass=\(String(format: "%.1f", hostsPerPass)) "
            + "passUs mean=\(us(passMean)) max=\(us(scrolling.passMax)) placeUs mean=\(us(placeMean)) max=\(us(scrolling.placeMax)) "
            + "applyUs mean=\(us(applyMean)) max=\(us(scrolling.applyMax)) made=\(made) idleTurns=\(scrolling.turns - scrolling.passes) idleMaxUs=\(us(scrolling.idleMax))} "
            + "paint{reveals=\(reveals) us/reveal=\(us(reveals > 0 ? paintSeconds / Double(reveals) : 0)) maxUs=\(us(paintMax))}")
        #expect(stale.isEmpty, "\(stale.count) bodies' demand is not where they are: \(staleList)")
        #expect(holding >= min(wanting, Self.bound), "\(holding) bodies held a web view at rest; \(wanting) are on or near the screen; others: \(otherList)")
        // At rest no turn placed a host: each stopped at the scroll view.
        #expect(rest.turns > 0, "the observer ran no turn at rest")
        #expect(rest.hostsPlaced == 0, "\(rest.passes) turns at rest placed \(rest.hostsPlaced) hosts")
        // Scrolling: each turn that moved placed every host (a rect conversion each): about a tenth of a millisecond
        // for 30 to 50 hosts, and never half a frame (a single turn's maximum takes the host's load too: 4 ms with two
        // simulators testing at once on one Mac).
        #expect(scrolling.passes > 0, "no turn placed a host while the transcript scrolled")
        #expect(placeMean < 0.0005, "a scrolling turn's placement took \(us(placeMean)) µs on average")
        #expect(scrolling.placeMax < 1.0 / 120, "a scrolling turn's placement took \(us(scrolling.placeMax)) µs")

        // The transcript goes: its hosts stop following, and the observer goes with the last.
        window.rootViewController = nil
        window.isHidden = true
        host = nil
        await Self.wait(seconds: 8) { mine.allObjects.allSatisfy { !$0.isShowing } && !places.isObserving }
        #expect(mine.allObjects.filter(\.isShowing).isEmpty, "the transcript's bodies hold web views after it went")
        #expect(!places.isObserving, "the placement observer is still installed with \(places.followed) hosts following")
    }
}
#endif
