import CmuxMobileTransport
import CoreGraphics
import Foundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "browser-cards")

/// What the directory keeps for browser cards' pictures: where they are kept on disk
/// (`BrowserCardStore`), what is known of each tab's picture, and the one capture in flight
/// (`BrowserCardQueue`, `BrowserCardCapture`).
@MainActor
public final class BrowserCardPictures {
    /// Nil: nothing is kept on disk.
    public var store: BrowserCardStore? = .standard
    /// The signed-in account (pictures are kept per account).
    public var accountID: (@MainActor () -> String?)?
    /// Whether a Mac takes card previews: its `version` says `browser-preview-v1` (it starts a
    /// preview's host only when that stops no other, and stops it with the capture). A Mac
    /// that does not say so is never asked: it would start an ordinary host and keep it.
    public var macTakesPreviews: @MainActor (_ macID: String?) -> Bool = { _ in false }
    public static let previewCapability = "browser-preview-v1"
    /// Seconds since 1970 (tests replace it).
    var now: @MainActor () -> Double = { Date().timeIntervalSince1970 }
    /// The capture's clock (tests replace it).
    var clock: any Clock<Duration> = ContinuousClock()
    /// Each listed tab's lasting id on its Mac and the address its Mac lists, by model key.
    var lasting: [String: String] = [:]
    var listed: [String: String] = [:]
    /// What each tab's picture shows, by model key.
    var info: [String: BrowserCardStore.Info] = [:]
    /// Pictures read from disk or captured for tabs whose model is not made yet.
    var waiting: [String: CGImageBox] = [:]
    /// Files asked of the disk so far (each is read once a launch).
    var asked: Set<String> = []
    /// The one capture in flight, and whether one is being set up (its link looked up).
    var capture: BrowserCardCapture?
    var settingUp = false
    /// Counts cancellations: a capture set up before the last one never starts.
    var cancels = 0
    /// Captures that kept a picture (tests and the log).
    public private(set) var captured = 0
    func noteCaptured() { captured += 1 }

    public init() {}

    /// A new name for one capture's preview host on its Mac (tests replace it). Each capture
    /// has its own, so a host that is still stopping never shares a name with the next one.
    var makeHostKey: @MainActor () -> String = { "cardpreview-" + UUID().uuidString.prefix(13).lowercased() }
}

/// How a card capture ended.
public enum BrowserCardOutcome: Equatable, Sendable {
    /// The tab's card has a new picture.
    case captured
    case failed(String)
    /// A page opened, or the pass was stopped.
    case cancelled
    /// Another capture is in flight (one at a time for the whole app).
    case busy
    /// The Mac has no browser host free for a preview (it never stops another host for one).
    case noSlot
    /// Nothing was tried: not linked now, or the link or its Mac takes no previews (a demo link, a
    /// Mac with no browser host, a Mac that does not say `browser-preview-v1`).
    case unavailable
}

extension StreamedBrowserDirectory {
    /// A browser tab its workspace lists.
    public struct ListedCard: Sendable {
        public var tab: String
        /// Its `tab_` resource id on its Mac (it outlives the Mac's restarts; `tab` does not).
        public var lastingID: String?
        public var address: URL?

        public init(tab: String, lastingID: String?, address: URL?) {
            self.tab = tab
            self.lastingID = lastingID
            self.address = address
        }
    }

    /// What is known of a tab's card picture.
    public struct CardState: Equatable, Sendable {
        public var hasPicture: Bool
        public var pictureSource: String?
        public var takenAt: Double?
        /// The picture is of the tab's own page as the person left it (not a capture).
        public var ownPicture: Bool
        /// The tab's own page was opened since the app launched: its card is that page.
        public var opened: Bool
    }

    /// A tab's model key as `model(tab:url:macID:)` makes it.
    func modelKey(tab: String, macID: String?) -> String {
        Self.key(tab: tab, macID: macOpener == nil ? nil : macID.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// The disk key of a model key's picture; nil when it cannot be kept (no store, signed out, a
    /// tab with no Mac named, or a Mac that names no lasting tab id).
    private func diskKey(_ key: String, kind: BrowserCardKey.Kind, width: Int, scale: Double) -> BrowserCardKey? {
        guard cards.store != nil, let accountID = cards.accountID?(), !accountID.isEmpty,
              let macID = Self.parts(key).macID, let tabID = cards.lasting[key], !tabID.isEmpty else { return nil }
        return BrowserCardKey(accountID: accountID, macID: macID, tabID: tabID, kind: kind, width: width, scale: scale)
    }

    /// The browser tabs a workspace lists: their lasting ids and addresses are noted, and the
    /// pictures kept on disk for this page size are read (off the main thread, once each) for the
    /// tabs that have none in memory. A picture that arrives goes to its card as it is: a still
    /// of the page as it was last seen or captured, however old.
    public func loadCards(_ tabs: [ListedCard], macID: String?, screen: RemoteBrowserWire.Screen) {
        for card in tabs {
            let key = modelKey(tab: card.tab, macID: macID)
            if let id = card.lastingID, !id.isEmpty { cards.lasting[key] = id }
            cards.listed[key] = card.address?.absoluteString
            guard models[key]?.snapshot == nil, stills[key] == nil, cards.waiting[key] == nil,
                  let disk = diskKey(key, kind: .stream, width: screen.cssWidth, scale: screen.scale),
                  cards.asked.insert(disk.fileName).inserted else { continue }
            cards.store?.load(disk) { [weak self] image, info in
                guard let image, let info else { return }
                let picture = CGImageBox(image: image)
                Task { @MainActor in self?.cardLoaded(picture, info, key: key) }
            }
        }
    }

    private func cardLoaded(_ picture: CGImageBox, _ info: BrowserCardStore.Info, key: String) {
        // Closed meanwhile, or a picture came first (its own stream's, a capture's).
        guard cards.listed[key] != nil || cards.lasting[key] != nil, stills[key] == nil, cards.waiting[key] == nil else { return }
        if let model = models[key] {
            guard model.snapshot == nil else { return }
            model.seed(snapshot: picture)
            model.seed(background: info.background.flatMap(RemoteBrowserColor.init(hex:)))
        } else {
            cards.waiting[key] = picture
        }
        cards.info[key] = info
    }

    /// A new model's first picture: the still kept from its last model, else one waiting for it
    /// (read from disk, or captured), with the page's background.
    func seedFirstPicture(_ model: StreamedBrowserModel, key: String) {
        let waiting = cards.waiting.removeValue(forKey: key)
        model.seed(snapshot: stills.removeValue(forKey: key) ?? waiting)
        if model.snapshot != nil { model.seed(background: cards.info[key]?.background.flatMap(RemoteBrowserColor.init(hex:))) }
    }

    /// A page's own stream gave its card a picture: it is kept on disk.
    func cardTaken(_ picture: CGImageBox, key: String, model: StreamedBrowserModel) {
        let info = BrowserCardStore.Info(source: cards.listed[key], page: model.url?.absoluteString, takenAt: cards.now(),
                                         background: model.topColorHex, own: true)
        cards.info[key] = info
        guard let screen = model.pageScreen,
              let disk = diskKey(key, kind: .stream, width: screen.cssWidth, scale: screen.scale) else { return }
        cards.store?.save(picture.image, info: info, for: disk)
    }

    /// The tab closed: its pictures go, in memory and on disk.
    func cardsDropped(tab: String, macID: String?) {
        let keys = Set(cards.lasting.keys).union(cards.listed.keys).union(cards.waiting.keys).union(cards.info.keys)
        for key in keys where Self.parts(key).tab == tab && (macID == nil || Self.parts(key).macID == nil || Self.parts(key).macID == macID) {
            cardDropped(key)
        }
    }

    func cardDropped(_ key: String) {
        if let accountID = cards.accountID?(), !accountID.isEmpty, let macID = Self.parts(key).macID, let tabID = cards.lasting[key] {
            cards.store?.remove(accountID: accountID, macID: macID, tabID: tabID)
        }
        cards.lasting[key] = nil
        cards.listed[key] = nil
        cards.info[key] = nil
        cards.waiting[key] = nil
    }

    /// What is known of the tab's card picture. Never makes a model.
    public func cardState(tab: String, macID: String?) -> CardState {
        let key = modelKey(tab: tab, macID: macID)
        let model = models[key]
        let info = cards.info[key]
        return CardState(hasPicture: model?.snapshot != nil || stills[key] != nil || cards.waiting[key] != nil,
                         pictureSource: info?.source, takenAt: info?.takenAt, ownPicture: info?.own == true,
                         opened: model?.everOpened ?? false)
    }

    /// A capture is in flight or being set up.
    public var isCapturingCard: Bool { cards.capture != nil || cards.settingUp }

    /// Whether the tab's Mac takes card previews (`BrowserCardPictures.macTakesPreviews`).
    public func takesCardPreviews(macID: String?) -> Bool { cards.macTakesPreviews(macID) }

    /// Takes the tab's card picture from its Mac without opening the tab (`BrowserCardQueue`):
    /// one hidden page at `address`, laid out at `screen`, until it has a picture, which the
    /// tab's card then shows and the disk keeps. Only from a Mac that takes previews
    /// (`unavailable` otherwise, with nothing asked of it), one at a time for the whole app
    /// (`busy`), and only when the Mac has a browser host free (`noSlot`). It ends `cancelled`
    /// the moment any page opens its stream, `cancelCardCapture()` is called, or the calling
    /// task is cancelled.
    public func captureCard(tab: String, macID: String?, address: URL, screen: RemoteBrowserWire.Screen) async -> BrowserCardOutcome {
        guard !isCapturingCard else { return .busy }
        guard cards.macTakesPreviews(macID) else { return .unavailable }
        cards.settingUp = true
        let cancels = cards.cancels
        let link = await link(macID: macID)
        cards.settingUp = false
        // Not linked now: nothing was tried, so the tab is not held back as a failed one is.
        guard let link else { return .unavailable }
        guard cancels == cards.cancels, !Task.isCancelled else { return .cancelled }
        let key = modelKey(tab: tab, macID: macID)
        let hostKey = cards.makeHostKey()
        let capture = BrowserCardCapture(hostKey: hostKey, url: address, screen: screen, open: { sink in
            try await link.openBrowserPreview(tab: hostKey, sink: sink)
        }, clock: cards.clock)
        cards.capture = capture
        let started = ContinuousClock.now
        let outcome = await withTaskCancellationHandler {
            await capture.run()
        } onCancel: {
            Task { @MainActor in capture.cancel() }
        }
        if cards.capture === capture { cards.capture = nil }
        let seconds = Double((ContinuousClock.now - started).components.seconds)
            + Double((ContinuousClock.now - started).components.attoseconds) / 1e18
        switch outcome {
        case .picture(let picture, let page, let background):
            log.notice("card capture \(tab, privacy: .public): picture \(picture.image.width)x\(picture.image.height) in \(seconds, format: .fixed(precision: 2)) s")
            cardCaptured(picture, page: page, background: background, address: address, key: key, screen: screen)
            return .captured
        case .failed(let reason):
            log.notice("card capture \(tab, privacy: .public): failed after \(seconds, format: .fixed(precision: 2)) s")
            return .failed(reason)
        case .cancelled:
            log.notice("card capture \(tab, privacy: .public): cancelled after \(seconds, format: .fixed(precision: 2)) s")
            return .cancelled
        case .unavailable:
            return .unavailable
        case .noRoom:
            log.notice("card capture \(tab, privacy: .public): none, the Mac has no browser host free")
            return .noSlot
        }
    }

    private func cardCaptured(_ picture: CGImageBox, page: String?, background: RemoteBrowserColor?, address: URL, key: String,
                              screen: RemoteBrowserWire.Screen) {
        // The tab closed while its page loaded.
        guard cards.listed[key] != nil else { return }
        if let model = models[key] {
            // Its own page opened meanwhile: that page is what its card shows.
            guard !model.everOpened else { return }
            model.adopt(snapshot: picture, background: background)
        } else {
            stills[key] = nil
            cards.waiting[key] = picture
        }
        let hex = background.map { String(format: "#%02x%02x%02x", $0.red, $0.green, $0.blue) }
        let info = BrowserCardStore.Info(source: address.absoluteString, page: page, takenAt: cards.now(), background: hex, own: false)
        cards.info[key] = info
        cards.noteCaptured()
        if let disk = diskKey(key, kind: .stream, width: screen.cssWidth, scale: screen.scale) {
            cards.store?.save(picture.image, info: info, for: disk)
        }
    }

    /// Ends the capture in flight (or being set up) at once: its hidden page on the Mac lets go.
    public func cancelCardCapture() {
        cards.cancels &+= 1
        cards.capture?.cancel()
    }

    // MARK: This iPhone's own web pages (a tab opened here, or shown while not linked)

    /// Keeps the picture of a tab's page on this iPhone (its web view's snapshot).
    public func savePhoneCard(_ image: CGImage, width: Int, scale: Double, tab: ListedCard, macID: String?, page: String?) {
        guard let disk = phoneKey(tab, macID: macID, width: width, scale: scale) else { return }
        cards.store?.save(image, info: .init(source: tab.address?.absoluteString, page: page, takenAt: cards.now()), for: disk)
    }

    /// The kept picture of a tab's page on this iPhone at this size, if any; `done` on the main actor.
    public func loadPhoneCard(width: Int, scale: Double, tab: ListedCard, macID: String?, done: @escaping @MainActor (CGImage) -> Void) {
        guard let disk = phoneKey(tab, macID: macID, width: width, scale: scale),
              cards.asked.insert(disk.fileName).inserted else { return }
        cards.store?.load(disk) { image, _ in
            guard let image else { return }
            let picture = CGImageBox(image: image)
            Task { @MainActor in done(picture.image) }
        }
    }

    private func phoneKey(_ tab: ListedCard, macID: String?, width: Int, scale: Double) -> BrowserCardKey? {
        guard cards.store != nil, let accountID = cards.accountID?(), !accountID.isEmpty, let macID, !macID.isEmpty,
              let tabID = tab.lastingID, !tabID.isEmpty else { return nil }
        return BrowserCardKey(accountID: accountID, macID: macID, tabID: tabID, kind: .phone, width: width, scale: scale)
    }
}
