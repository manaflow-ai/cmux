/// The race between the current chip's native tab menu and the strip's own menu, its fallback
/// (`ChipMenuAnchor`): a tap asks UIKit for the native menu, and a menu UIKit never asked for opens
/// the strip's own after a moment, so the tap is never lost. On a busy main thread UIKit can ask
/// late; the two menus then stacked, the native one over the strip's (iPhone 17 Pro Max simulator
/// under load, 2026-12-04). Closing the late one once up did not take, so it is refused at the
/// source: once the strip's own menu is up, UIKit's late ask gets no menu, and once UIKit has asked,
/// the strip's own never opens, however long the native one takes to come up.
struct ChipMenuRace: Equatable {
    enum Phase: Equatable {
        /// No tap is waiting on a menu.
        case idle
        /// A tap asked UIKit for the native menu; UIKit has not asked for it yet.
        case waiting
        /// UIKit asked for the native menu: it is on its way.
        case asked
        /// The native menu came up.
        case shown
        /// The strip's own menu opened instead: a native one that comes now is refused.
        case fellBack
    }

    enum Display: Equatable {
        /// The native menu is the tap's menu.
        case shown
        /// The strip's own menu is already up: close this one.
        case close
        /// Not this tap's: nothing to do.
        case ignore
    }

    private(set) var phase: Phase = .idle
    /// The newest tap's number: a deadline that outlived its tap does nothing.
    private(set) var attempt = 0

    /// A tap on the current chip asks for its menu; returns the tap's number for `deadline(_:)`.
    mutating func begin() -> Int {
        attempt += 1
        phase = .waiting
        return attempt
    }

    /// UIKit asks for the native menu's configuration: false refuses it (no menu), as the strip's
    /// own menu is already up.
    mutating func configurationRequested() -> Bool {
        switch phase {
        case .fellBack:
            return false
        case .waiting:
            phase = .asked
            return true
        case .idle, .asked, .shown:
            return true
        }
    }

    /// Tap `n`'s moment passed: true when the strip's own menu opens instead, which is only when
    /// UIKit has not asked for the native one.
    mutating func deadline(_ n: Int) -> Bool {
        guard n == attempt, phase == .waiting else { return false }
        phase = .fellBack
        return true
    }

    /// The native menu is about to come up.
    mutating func willDisplay() -> Display {
        switch phase {
        case .waiting, .asked:
            phase = .shown
            return .shown
        case .fellBack:
            return .close
        case .idle, .shown:
            return .ignore
        }
    }
}
