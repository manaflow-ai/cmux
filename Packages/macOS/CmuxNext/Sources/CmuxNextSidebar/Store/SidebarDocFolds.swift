import os

/// The folds a sidebar document store sent and has not seen answered. A fold is the person's own click, and the
/// window shows it in that turn (`SidebarRowEdits.foldShown`), so a daemon that is away or silent does not undo it:
/// a fold no ask was answered for keeps its look and goes out again when the document next loads (a connect, a
/// resync). What ends it: the daemon's answer, a refusal, a later click on the same group, a loaded document that
/// holds the fold already or no longer holds the group, or `loadsAsked` loads that each sent it with no answer.
/// user 2026-12-08, the app up before its session: "Toggling a workspace group doesn't work" (each click folded,
/// and four asks that failed at once as not connected opened the group again in the same moment).
///
/// One fold of a group is out at a time. Two changes sent together are not ordered on their way (each decodes its
/// ops off the main actor before it is sent, and one left unanswered is asked again), and the daemon keeps the last
/// it gets: a group folded and opened again at once could end folded. So a click on a group whose earlier fold is
/// still in flight waits behind it, the newest only, and goes out when that one ends. The window's look never
/// waits: it changes with each click (`SidebarRowEdits.foldShown`); only the write does.
@MainActor
final class SidebarDocFolds {
    /// One fold sent: its group, its value, what drops its look in the window, and how many loads sent it again.
    struct Fold {
        var group: String
        var collapsed: Bool
        var refused: @MainActor () -> Void
        var loads = 0
    }

    /// How many document loads send an unanswered fold again before it ends as a refused one does.
    static let loadsAsked = 3
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.doc")
    /// The folds in flight, by idempotency key.
    private var inFlight: [String: Fold] = [:]
    /// The key of each group's last fold in flight: an earlier one left unanswered holds nothing over it.
    private var last: [String: String] = [:]
    /// The folds no ask was answered for, by group: each waits for the next load.
    private(set) var held: [String: Fold] = [:]
    /// The loads behind a fold that `loaded` is sending again, by group, until `sent` takes them.
    private var carried: [String: Int] = [:]
    /// The newest fold clicked for a group while an earlier fold of it is in flight, by group.
    private var queued: [String: Fold] = [:]
    /// Sends a fold that waited (the store's `setGroupCollapsed`), as `sent` last got it.
    private var send: (@MainActor (Fold) -> Void)?

    /// The groups with a fold on its way: in flight, or waiting behind one. A window's look of such a group is newer
    /// than the fold its rows carry (`SidebarRowEdits.applyFolds`).
    var out: Set<String> { Set(last.keys).union(queued.keys) }

    /// `group`'s fold to `collapsed` is this click's, the group's newest: a fold held for it ends. True: it goes out
    /// now under `key`. False: an earlier fold of the group is in flight, so this one waits, in place of one that
    /// waited before, and `send` gets it when that one ends.
    func sent(_ key: String, group: String, collapsed: Bool, refused: @escaping @MainActor () -> Void,
              then send: @escaping @MainActor (Fold) -> Void) -> Bool {
        self.send = send
        held[group] = nil
        let fold = Fold(group: group, collapsed: collapsed, refused: refused, loads: carried.removeValue(forKey: group) ?? 0)
        guard last[group] == nil else {
            queued[group] = fold
            return false
        }
        inFlight[key] = fold
        last[group] = key
        return true
    }

    /// The daemon answered `key`: nothing of it is kept, and a fold that waited behind it goes out.
    func answered(_ key: String) { sendNext(after: forget(key)) }

    /// `key` was refused (by the daemon, the mirror, or a document that is not active): its look drops, unless a
    /// later click waits behind it. The look is that click's then, and its own answer settles it.
    func refused(_ key: String) {
        guard let fold = forget(key) else { return }
        if queued[fold.group] == nil { fold.refused() }
        sendNext(after: fold)
    }

    /// No ask for `key` was answered. True: nothing is said and no look drops (`key`'s fold waits for the next load,
    /// or a later click on its group owns the look). False: `key` is no fold, or its fold was sent again after
    /// `loadsAsked` loads and never answered, and its look dropped here.
    func unanswered(_ key: String) -> Bool {
        let newest = inFlight[key].map { last[$0.group] == key } ?? false
        guard let fold = forget(key) else { return false }
        guard newest, queued[fold.group] == nil else {
            sendNext(after: fold)
            return true
        }
        guard fold.loads < Self.loadsAsked else {
            fold.refused()
            return false
        }
        held[fold.group] = fold
        Self.logger.notice("sidebar fold \(key, privacy: .public) unanswered: kept, sent again after the next load (\(fold.loads, privacy: .public) so far)")
        return true
    }

    /// The document loaded: each held fold goes out again through `send`. `shown`: the loaded document's fold of a
    /// group, nil when it holds no such group. One the document holds already is done (an ask reached the daemon and
    /// its reply was lost: the rows show it); one whose group is gone drops its look.
    func loaded(shown: (String) -> Bool?, send: (Fold) -> Void) {
        let waiting = held.values.sorted { $0.group < $1.group }
        held = [:]
        for fold in waiting {
            guard let now = shown(fold.group) else {
                fold.refused()
                continue
            }
            guard now != fold.collapsed else { continue }
            carried[fold.group] = fold.loads + 1
            send(fold)
            carried[fold.group] = nil // a send refused before `sent` took it
        }
    }

    /// `ended`'s fold is out of flight: the fold that waited behind it goes out.
    private func sendNext(after ended: Fold?) {
        guard let ended, let next = queued.removeValue(forKey: ended.group) else { return }
        send?(next)
    }

    /// Takes `key`'s fold out of flight; nil when `key` is no fold.
    private func forget(_ key: String) -> Fold? {
        guard let fold = inFlight.removeValue(forKey: key) else { return nil }
        if last[fold.group] == key { last[fold.group] = nil }
        return fold
    }
}
