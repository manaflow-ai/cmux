import CmuxHomeCore
import Foundation

/// What this Mac knows about the chat cards one Home transcript shows (``HomeCardPayload/Live``): whether each
/// Screen Sharing card's machine answers, each page card's thumbnail, which page cards show large, and the
/// answer a click is sending. It starts each check once and calls ``onChange`` when one ends, so the
/// projection redraws the cards (HomeProjection+Cards.swift).
@MainActor
final class HomeCardLive {
    /// A check ended: the cards may draw differently.
    var onChange: () -> Void = {}
    /// The Screen Sharing check (tests pass one with a fake `ssh -G`).
    var reach = HomeScreenReach()
    /// Where page thumbnails are written.
    var directory = HomeMedia.directory.appendingPathComponent("card-pages", isDirectory: true)
    /// Takes a page's thumbnail (tests pass a fake).
    var snapshot: (URL, URL) async -> URL? = { url, directory in await HomePageSnapshot().take(url, into: directory) }

    /// A machine's answer is checked again after this long.
    static let reachAge: TimeInterval = 60

    private var online: [String: (Bool, Date)] = [:]
    private var checking: Set<String> = []
    private var pages: [URL: String] = [:]
    private var loading: Set<URL> = []
    private var failed: Set<URL> = []
    /// Pages the person asked to see (a page elsewhere loads only then).
    private var asked: Set<URL> = []
    private var expanded: Set<String> = []
    /// Answers on their way, by question card (message id and question id), with the option's label.
    private var sending: [String: String] = [:]
    // task-owner: this object; each check ends by itself (bounded), cancelled by stop()
    private var tasks: [Task<Void, Never>] = []
    private var stopped = false

    func stop() {
        stopped = true
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
    }

    /// `payload`'s live state now (the question state aside), starting any check it needs.
    func live(_ payload: HomeCardPayload, card key: String) -> HomeCardPayload.Live {
        var live = payload.live
        switch payload.card {
        case .screen(let card)?:
            live.online = online(card)
        case .preview(let card)?:
            live.expanded = expanded.contains(key)
            live.thumbnail = pages[card.url]
            live.failed = failed.contains(card.url)
            if live.thumbnail == nil, !live.failed, card.isLocal || asked.contains(card.url) { load(card.url) }
            live.loading = loading.contains(card.url)
        default:
            break
        }
        return live
    }

    /// The answer a click is sending for question card `key`, if any.
    func sendingChoice(_ key: String) -> String? { sending[key] }

    /// A click chose `label`: the card shows it as sending until the reply lands.
    func send(_ key: String, label: String) { sending[key] = label }

    /// The reply landed (or failed): the chat's own order decides again.
    func sent(_ key: String) { sending[key] = nil }

    /// A click on a page card's thumbnail: load it (a page elsewhere), else show it larger or smaller.
    func thumbnailClicked(_ card: ChatCardPreview, key: String) {
        if pages[card.url] == nil {
            asked.insert(card.url)
            failed.remove(card.url)
        } else if expanded.contains(key) {
            expanded.remove(key)
        } else {
            expanded.insert(key)
        }
        onChange()
    }

    /// Checks the card's machine again now (Open on a card that said it was not reachable).
    func recheck(_ card: ChatCardScreen) {
        online[card.machine] = nil
        onChange()
    }

    private func online(_ card: ChatCardScreen) -> Bool? {
        if let (answer, at) = online[card.machine], Date().timeIntervalSince(at) < Self.reachAge { return answer }
        guard !stopped, !checking.contains(card.machine) else { return online[card.machine]?.0 }
        checking.insert(card.machine)
        let reach = self.reach
        tasks.append(Task { [weak self] in
            let host = await reach.host(machine: card.machine, address: card.address)
            let answer = await reach.answers(host)
            guard let self, !Task.isCancelled else { return }
            checking.remove(card.machine)
            online[card.machine] = (answer, Date())
            onChange()
        })
        return online[card.machine]?.0
    }

    private func load(_ url: URL) {
        guard !stopped, !loading.contains(url) else { return }
        loading.insert(url)
        let directory = self.directory, snapshot = self.snapshot
        tasks.append(Task { [weak self] in
            let file = await snapshot(url, directory)
            guard let self, !Task.isCancelled else { return }
            loading.remove(url)
            if let file { pages[url] = file.path } else { failed.insert(url) }
            onChange()
        })
    }
}
