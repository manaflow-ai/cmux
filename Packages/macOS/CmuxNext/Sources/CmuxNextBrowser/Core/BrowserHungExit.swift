/// What the person asked of a page whose renderer stopped answering (CMUX-2254). Every way out of a hung page acts on a
/// fresh renderer: Reload, Hard Reload, Back, Forward and a typed address first end the hung one, then run once its end
/// arrives. Before, they went to the hung process as messages it never read: the "Page unresponsive" card went away
/// (a navigation's start clears it) and the page stayed frozen, so the only way out was closing the tab.
///
/// One action waits at a time; a later one replaces it (the person pressed Reload, then typed an address: the address
/// wins). The engine runs it from its process-end callback, so the action never races the end it waits for.
@MainActor
struct BrowserHungExit {
    private var pending: (@MainActor () -> Void)?
    /// The hung renderer's end is asked for (the card's Exit page, or a way out): a way out that comes before the end
    /// waits for it, rather than going to the renderer that is ending.
    private(set) var endAsked = false

    nonisolated init() {}

    /// Whether an action waits for the hung renderer's end.
    var isWaiting: Bool { pending != nil }

    /// The person ended the hung renderer (Exit page); its end has not arrived yet.
    mutating func endIsAsked() { endAsked = true }

    /// Keeps `action` for the end of the hung renderer the caller is ending now.
    mutating func keep(_ action: @escaping @MainActor () -> Void) {
        pending = action
        endAsked = true
    }

    /// The waiting action, once: the renderer ended. Nothing is asked of the next renderer.
    mutating func take() -> (@MainActor () -> Void)? {
        defer { pending = nil; endAsked = false }
        return pending
    }
}
