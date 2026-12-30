import AppKit
import CmuxNextCompat
import GhosttyNextKit

/// Whether `text`, detected as a link under a Cmd-hover in a terminal whose shell reported
/// `cwd`, is a link. Runs off the main thread.
public typealias TerminalLinkCheck = @Sendable (_ text: String, _ cwd: String?) -> Bool

/// Which texts under a Cmd-hover are links (cx-do47.1): Ghostty asks through
/// `ghostty_surface_set_link_filter` before it underlines, changes the pointer
/// or opens a regex link, so a path that names no file is plain text. Ghostty
/// asks on its renderer thread and on main with the terminal lock held, so the
/// answer comes from a cache: a text not checked yet is no link while
/// ``TerminalSession/linkCheck`` runs off the main thread, then the pointer
/// position goes to Ghostty again and the underline appears. An answer is
/// kept a few seconds, so a file a program writes after printing its path
/// becomes a link on the next hover.
nonisolated final class TerminalLinkFilter: Sendable {
    typealias Check = TerminalLinkCheck

    private struct Key: Hashable {
        var text: String
        var cwd: String?
    }

    private struct Answer {
        var isLink: Bool
        var at: ContinuousClock.Instant
    }

    private struct State {
        var check: Check?
        var changed: (@Sendable () -> Void)?
        var cwd: String?
        var answers: [Key: Answer] = [:]
        var answerInbox: [Key] = []
        var answerOutbox: [Key] = []
        var pending: Set<Key> = []
    }

    static let lifetime: Duration = .seconds(3)
    private static let defaultCapacity = 512
    private let capacity: Int
    private let state = Mutex(State())
    var answerCount: Int { state.withLock { $0.answers.count } }

    init(capacity: Int = TerminalLinkFilter.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// `changed` runs on any thread after an answer changed (the view sends the pointer again).
    func onChange(_ changed: @escaping @Sendable () -> Void) {
        state.withLock { $0.changed = changed }
    }

    /// Nil asks nothing: every regex link is a link, as without the filter.
    func setCheck(_ check: Check?) {
        state.withLock {
            $0.check = check
            $0.answers.removeAll()
            $0.answerInbox.removeAll()
            $0.answerOutbox.removeAll()
        }
    }

    /// The folder the shell last reported. The surface view sets it on each pwd report and
    /// when a session swaps in a fresh surface; every ask uses the last one.
    func setWorkingDirectory(_ cwd: String?) {
        state.withLock { $0.cwd = cwd }
    }

    /// Whether a check is installed: without one every regex link is a link, but nothing says
    /// whether a path or hash cmux found itself names anything.
    var hasCheck: Bool { state.withLock { $0.check != nil } }

    /// The cached answer for `text`; starts a check when there is none or it is old.
    func isLink(_ text: String) -> Bool {
        let now = ContinuousClock.now
        let (answer, start): (Bool, (Key, Check)?) = state.withLock { state in
            guard let check = state.check else { return (true, nil) }
            let key = Key(text: text, cwd: state.cwd)
            let known = state.answers[key]
            if let known, known.at.duration(to: now) < Self.lifetime { return (known.isLink, nil) }
            guard state.pending.insert(key).inserted else { return (known?.isLink ?? false, nil) }
            return (known?.isLink ?? false, (key, check))
        }
        if let start {
            let (key, check) = start
            // task-owner: one bounded file check per hovered text; its answer lands in the cache
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let isLink = check(key.text, key.cwd)
                let changed: (@Sendable () -> Void)? = state.withLock { state in
                    let before = state.answers[key]?.isLink
                    insertAnswer(Answer(isLink: isLink, at: .now), for: key, into: &state)
                    state.pending.remove(key)
                    return (before ?? false) == isLink ? nil : state.changed
                }
                changed?()
            }
        }
        return answer
    }

    private func insertAnswer(_ answer: Answer, for key: Key, into state: inout State) {
        if state.answers[key] == nil {
            if state.answers.count >= capacity {
                if state.answerOutbox.isEmpty {
                    state.answerOutbox = state.answerInbox.reversed()
                    state.answerInbox.removeAll(keepingCapacity: true)
                }
                if let evicted = state.answerOutbox.popLast() {
                    state.answers.removeValue(forKey: evicted)
                }
            }
            state.answerInbox.append(key)
        }
        state.answers[key] = answer
    }

    func recordAnswer(_ isLink: Bool, for text: String, cwd: String? = nil, at: ContinuousClock.Instant = .now) {
        state.withLock { state in
            insertAnswer(Answer(isLink: isLink, at: at), for: Key(text: text, cwd: cwd), into: &state)
        }
    }
}

/// `ghostty_surface_link_filter_cb`: userdata is the surface's ``SurfaceBridge``.
nonisolated func ghosttyLinkFilter(_ userdata: UnsafeMutableRawPointer?, _ text: UnsafePointer<CChar>, _ length: UInt) -> Bool {
    guard let bridge = SurfaceBridge.from(userdata) else { return true }
    // The folder comes from the view, which pushes it on every pwd report and surface swap.
    let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(text), count: Int(length))
    return bridge.linkFilter.isLink(String(decoding: bytes, as: UTF8.self))
}

extension SurfaceBridge {
    /// Hands Ghostty this surface's link filter, asking `check` (nil: every regex link is one).
    @MainActor func installLinkFilter(_ check: TerminalLinkCheck?) {
        linkFilter.setCheck(check)
        guard let surface = view?.surface else { return }
        ghostty_surface_set_link_filter(surface, ghosttyLinkFilter, Unmanaged.passUnretained(self).toOpaque())
    }

    /// The pointer's position again, with the keys held now: a link filter answer that
    /// arrived after the move shows (or hides) its underline without another move.
    @MainActor func sendPointerAgain() {
        view?.linkPointer.refresh()
    }
}
