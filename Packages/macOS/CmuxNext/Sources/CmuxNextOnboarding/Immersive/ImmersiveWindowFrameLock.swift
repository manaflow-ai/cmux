import Foundation

/// Owns frame updates by operation identity, so an earlier animation cannot end a later one.
@MainActor
struct ImmersiveWindowFrameLock {
    private(set) var target: CGRect?
    private var window: ObjectIdentifier?
    private var pending: UUID?

    var isUpdating: Bool { pending != nil }

    mutating func setTarget(_ frame: CGRect, window: ObjectIdentifier) {
        if target != frame || self.window != window {
            pending = nil
        }
        target = frame
        self.window = window
    }

    mutating func begin() -> UUID {
        let token = UUID()
        pending = token
        return token
    }

    mutating func finish(_ token: UUID) {
        if pending == token { pending = nil }
    }

    mutating func reset() {
        target = nil
        window = nil
        pending = nil
    }
}
