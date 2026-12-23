#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import QuartzCore

/// Agent cards made ready before the grid opens (`AgentCardsAhead`).
extension WorkspaceTabsSource {
    var cardsAheadConditions: AgentCardsAhead {
        AgentCardsAhead(onScreen: usageOnScreen, sceneActive: sceneActive, gridShown: gridShown,
                        lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                        hot: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
    }

    /// The page came to rest, another tab took the screen, or a card's chat changed under the
    /// page: the pass starts over, `AgentCardsAhead.settle` from now.
    func scheduleCardsAhead() {
        cardsAheadTask?.cancel()
        cardsAheadTask = nil
        #if DEBUG
        if ListStressSettings.shared.noCardPictures { return }
        #endif
        guard cardsAheadConditions.mayRun else { return }
        cardsAheadTask = Task { @MainActor [weak self] in
            var delay = AgentCardsAhead.settle
            var retries = 0
            while !Task.isCancelled {
                guard let clock = self?.clock else { return }
                // Cancelled, or a clock that was stopped: nothing is drawn unwaited.
                do { try await clock.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                await Self.mainRunLoopAtRest()
                guard let self, !Task.isCancelled else { return }
                guard self.cardsAheadConditions.mayRun else { break }
                // A picture is 85 to 125 ms of the main thread: none while the person touches
                // the screen or just did (`TabsKitTouchQuiet`), so a tap is never answered behind one.
                guard TabsKitTouchQuiet.isQuiet else {
                    delay = .milliseconds(Int((TabsKitTouchQuiet.untilQuiet * 1000).rounded(.up)) + 1)
                    continue
                }
                switch self.drawOneCardAhead(now: CACurrentMediaTime()) {
                case .drew: delay = AgentCardsAhead.between
                case .wait(let seconds): delay = .milliseconds(Int((seconds * 1000).rounded(.up)))
                case .retry:
                    // What a card waits for never came: the grid's own pass draws it when it opens.
                    retries += 1
                    guard retries <= AgentCardsAhead.retries else {
                        self.cardsAheadTask = nil
                        return
                    }
                    delay = AgentCardsAhead.retry
                case .done:
                    self.cardsAheadTask = nil
                    return
                }
            }
            if !Task.isCancelled { self?.cardsAheadTask = nil }
        }
    }

    /// The chat's file among the card pictures kept on disk; nil: none is kept (no account).
    func cardPictureID(_ tabID: String, macID: String) -> AgentCardPictureID? {
        AgentCardKeptPictures.id(accountID: sessions.accountID?(), macID: macID, tabID: tabID)
    }

    /// A chat tab closed: its card's picture on disk goes with it.
    func dropCardPicture(_ tabID: String, macID: String?) {
        guard let kept = rasterizer.kept, let id = cardPictureID(tabID, macID: macID ?? "") else { return }
        kept.closed(id)
    }

    /// The grid starts to show, or the screen or the app went away: nothing more is drawn ahead.
    func stopCardsAhead() {
        cardsAheadTask?.cancel()
        cardsAheadTask = nil
    }

    /// Returns once the main run loop runs in its default mode: a finger tracking a scroll view,
    /// and a scroll view decelerating, run it in the tracking mode, and a card is never drawn then.
    static func mainRunLoopAtRest() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            RunLoop.main.perform(inModes: [.default]) { continuation.resume() }
        }
    }

    /// One step: the nearest agent card whose picture is not the chat as it is now is drawn (one
    /// of the `AgentCardsAhead.nearest` has its chat's store made here if no card made it, so its
    /// transcript is read; past those only a chat already read in this launch), and its card takes
    /// the chat's turns in the same update, so a built card shows the picture and never lays the
    /// transcript out. A chat with nothing read yet is skipped: its turns arriving mark its feed
    /// stale, which starts the pass again (`chatChanged`).
    func drawOneCardAhead(now: Double) -> AgentCardsAhead.Step {
        guard let workspace = workspaceSnapshot, let template = rasterizer.lastKey else { return .done }
        let tabs = workspace.tabs
        let active = tabs.firstIndex { $0.id == activeTabID } ?? 0
        var wait: Double?
        var notReady = false
        for (rank, index) in AgentCardsAhead.order(agent: tabs.map { $0.kind == .agent }, active: active).enumerated() {
            let tab = tabs[index]
            guard AgentCardsAhead.reads(rank: rank) || sessions.existingStore(id: tab.id, macID: workspace.macID) != nil else { continue }
            let feed = cardFeed(tab, workspace)
            let turns = Array(feed.store.turns.suffix(2))
            guard !turns.isEmpty else { continue }
            let key = AgentCardRasterKey.current(
                feed, turns: turns, colorScheme: template.colorScheme, page: template.page,
                visibleHeight: template.visibleHeight, topInset: lastInsets.top + 8,
                bottomInset: WorkspaceTabPage.bottomInset(surface: surface(tab.id)),
                scale: template.scale, layoutScale: template.layoutScale, textSize: template.textSize)
            // What its rows show is still loading (a sent image's thumbnail decodes off the main
            // thread, asked for by the key above): looked at again shortly.
            guard key.isDrawable else {
                notReady = true
                continue
            }
            if rasterizer.isDone(feed, key) {
                // Its picture is the chat as it is: the card shows it.
                if feed.raster?.key == key { feed.catchUp() }
                continue
            }
            // A chat that keeps changing waits for its interval. The same turns drawn again (their
            // diff landed, a thumbnail came back) do not: that settles by itself.
            if (feed.raster?.key ?? feed.onDisk)?.turns != turns,
               let remaining = AgentCardsAhead.redrawWait(age: cardsAheadDrawnAt[tab.id].map { now - $0 }) {
                wait = min(wait ?? remaining, remaining)
                continue
            }
            let started = CACurrentMediaTime()
            // The nearest chats' pictures stay in memory, as many as it holds; a chat farther
            // away is drawn to disk only, so drawing it never pushes a nearer one out.
            let keep = rank < rasterizer.limit && rasterizer.hasRoom(for: feed)
            // Nowhere to put it: memory is full of nearer cards' pictures and nothing is kept on disk for this chat.
            guard keep || (rasterizer.kept != nil && feed.pictureID != nil) else { continue }
            guard rasterizer.drawNow(feed, key, keep: keep) else {
                // Rows that stay live: the card follows its chat as a live card does. Otherwise a
                // thumbnail the cache let go is decoding again.
                if feed.liveOnly == key { feed.catchUp() } else { notReady = true }
                continue
            }
            cardsAheadDrawnAt[tab.id] = now
            cardsAheadDraws += 1
            feed.catchUp()
            let ms = (CACurrentMediaTime() - started) * 1000
            tabsLog.debug("cards ahead: drew \(tab.id, privacy: .public) in \(ms, format: .fixed(precision: 1)) ms")
            return .drew
        }
        let open = Set(tabs.map(\.id))
        cardsAheadDrawnAt = cardsAheadDrawnAt.filter { open.contains($0.key) }
        if notReady { return .retry }
        return wait.map { .wait($0) } ?? .done
    }
}
#endif
