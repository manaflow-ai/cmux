#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation
import OSLog
import UIKit

/// Browser cards' pictures: read from disk when the workspace lists its tabs, and taken from the
/// Mac, one at a time, for tabs never opened (`BrowserCardQueue` has the rules).
extension WorkspaceTabsSource {
    /// The size a Mac page streamed to this screen is laid out at: the page between its insets, as
    /// `StreamedBrowserPage` lays it out. A picture taken for a card is laid out the same, so the
    /// card shows the page as it opens.
    var browserCardScreen: RemoteBrowserWire.Screen {
        let size = CGSize(width: pageWidth - lastInsets.leading - lastInsets.trailing,
                          height: pageHeight - lastInsets.top - lastInsets.bottom)
        return RemoteBrowserWire.Screen(points: size, screenScale: Double(UITraitCollection.current.displayScale))
    }

    private func listedCard(_ tab: WorkspaceTab) -> StreamedBrowserDirectory.ListedCard {
        .init(tab: tab.id, lastingID: tab.linkIDs?.tab, address: tab.url)
    }

    /// The workspace's browser tabs are told to the directory, which reads the pictures kept on
    /// disk for them (once each, off the main thread). Cheap to call again.
    func loadBrowserCards() {
        guard let workspace = workspaceSnapshot else { return }
        let tabs = workspace.tabs.filter { $0.kind == .browser && !$0.isProvisional }
        guard !tabs.isEmpty else { return }
        if streamed.isLive {
            streamed.loadCards(tabs.map(listedCard), macID: workspace.macID, screen: browserCardScreen)
        }
        // This iPhone's own pages (opened here, or shown while no Mac streams): their last picture.
        let width = Int((pageWidth - lastInsets.leading - lastInsets.trailing).rounded())
        let scale = Double(UITraitCollection.current.displayScale)
        for tab in tabs where phoneCardStills[tab.id] == nil && (!streamed.isLive || native.isNative(tab: tab.id, macID: workspace.macID)) {
            let id = tab.id
            streamed.loadPhoneCard(width: width, scale: scale, tab: listedCard(tab), macID: workspace.macID) { [weak self] image in
                self?.phoneCardStills[id] = UIImage(cgImage: image, scale: scale, orientation: .up)
            }
        }
    }

    /// A page on this iPhone took its card's picture: it is kept on disk. Set again each time
    /// (a page outlives the screen that showed it: the newest screen of its workspace hears it).
    func watchPhoneCard(_ model: BrowserTabModel, tabID: String) {
        model.snapshotTaken = { [weak self, weak model] image in
            guard let self, let workspace = workspaceSnapshot, let tab = workspace.tabs.first(where: { $0.id == tabID }),
                  let picture = image.cgImage else { return }
            streamed.savePhoneCard(picture, width: Int(image.size.width.rounded()), scale: Double(image.scale),
                                   tab: listedCard(tab), macID: workspace.macID, page: model?.url?.absoluteString)
        }
    }

    /// A browser card was built in the grid, or released (`CardResidency` builds the cards on and
    /// near the screen): its picture is taken before a far card's.
    func browserCardBuilt(_ id: String, _ built: Bool) {
        if built {
            guard browserCardsBuilt.insert(id).inserted else { return }
            // A card scrolled to with no picture: the pass looks again.
            if browserCardsTask == nil { scheduleBrowserCards() }
        } else {
            browserCardsBuilt.remove(id)
        }
    }

    /// The next card to capture and why; nil: none now.
    func nextBrowserCard(now: Double) -> (tab: WorkspaceTab, need: BrowserCardQueue.Need)? {
        guard let workspace = workspaceSnapshot else { return nil }
        let tabs = workspace.tabs
        let needs: [BrowserCardQueue.Need?] = tabs.map { tab in
            guard tab.kind == .browser else { return nil }
            let state = streamed.cardState(tab: tab.id, macID: workspace.macID)
            let card = BrowserCardQueue.Card(
                address: tab.url, hasPicture: state.hasPicture, pictureSource: state.pictureSource, takenAt: state.takenAt,
                ownPicture: state.ownPicture, opened: state.opened, ownPage: tab.isProvisional || native.isNative(tab: tab.id, macID: workspace.macID),
                failedAt: browserCardFailures[tab.id])
            return BrowserCardQueue.need(card, now: now)
        }
        let near = Set(tabs.indices.filter { browserCardsBuilt.contains(tabs[$0].id) })
        let active = tabs.firstIndex { $0.id == activeTabID } ?? 0
        guard let index = BrowserCardQueue.order(needs: needs, near: gridShown ? near : [], active: active).first,
              let need = needs[index] else { return nil }
        return (tabs[index], need)
    }

    /// The grid or a page came to rest, another tab took the screen, a card was built: the pass
    /// starts over, `BrowserCardQueue.settle` from now. One capture at a time; the pass ends when
    /// nothing is left, the visit's captures are spent, or the Mac has no browser host free.
    func scheduleBrowserCards() {
        stopBrowserCards()
        loadBrowserCards()
        #if DEBUG
        if ListStressSettings.shared.noCardPictures { return }
        #endif
        // Only a Mac that says it takes previews is asked (`browser-preview-v1`): any other
        // keeps what it starts.
        guard streamed.isLive, streamed.takesCardPreviews(macID: workspaceSnapshot?.macID),
              browserCardConditions.mayRun, BrowserCardQueue.hasBudget(started: browserCardsStarted) else { return }
        browserCardsTask = Task { @MainActor [weak self] in
            var delay = BrowserCardQueue.settle
            while !Task.isCancelled {
                guard let clock = self?.clock else { return }
                // Cancelled, or a clock that was stopped: nothing is captured unwaited.
                do { try await clock.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                await Self.mainRunLoopAtRest()
                guard let self, !Task.isCancelled else { return }
                guard self.browserCardConditions.mayRun, BrowserCardQueue.hasBudget(started: self.browserCardsStarted),
                      let workspace = self.workspaceSnapshot,
                      let next = self.nextBrowserCard(now: Date().timeIntervalSince1970), let address = next.tab.url else { break }
                self.browserCardsStarted += 1
                let id = next.tab.id
                tabsLog.debug("browser cards: capture \(id, privacy: .public) (\(String(describing: next.need), privacy: .public))")
                let outcome = await self.streamed.captureCard(tab: id, macID: workspace.macID, address: address,
                                                              screen: self.browserCardScreen)
                switch outcome {
                case .captured:
                    break
                case .failed:
                    self.browserCardFailures[id] = Date().timeIntervalSince1970
                case .cancelled:
                    // A page opened or the screen moved: the capture is not counted, and what
                    // stopped it starts the pass again when the screen rests.
                    self.browserCardsStarted -= 1
                    if !Task.isCancelled { self.browserCardsTask = nil }
                    return
                case .busy:
                    self.browserCardsStarted -= 1
                case .noSlot, .unavailable:
                    self.browserCardsStarted -= 1
                    if !Task.isCancelled { self.browserCardsTask = nil }
                    return
                }
                guard !Task.isCancelled else { return }
                delay = BrowserCardQueue.between
            }
            if !Task.isCancelled { self?.browserCardsTask = nil }
        }
    }

    /// A zoom, a scroll or a tab opening starts, or the screen or the app went away: the capture
    /// in flight ends now and nothing more is captured.
    func stopBrowserCards() {
        guard let task = browserCardsTask else { return }
        browserCardsTask = nil
        task.cancel()
        streamed.cancelCardCapture()
    }
}
#endif
