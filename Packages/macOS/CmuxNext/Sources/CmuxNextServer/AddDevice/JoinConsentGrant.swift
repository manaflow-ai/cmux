public import Foundation
import os

/// SECURITY: what makes a grant stale where its bytes go out (round 15 P1). A grant takes a ticket when it
/// starts; the Labs switch moving or a settings load invalidates every older one, and the line writes a
/// grant only through ``JoinConsentGrantTicket/write(_:)``, which checks the ticket and writes under one
/// lock. So once ``invalidate()`` returns, no older grant reaches acpmux: it was either out before (the
/// lock waited for its write) or is never sent.
public nonisolated final class JoinConsentGrantGate: Sendable {
    private let epoch = OSAllocatedUnfairLock(initialState: 0)

    public init() {}

    /// The ticket a grant takes when it starts.
    public func ticket() -> JoinConsentGrantTicket {
        JoinConsentGrantTicket(gate: self, epoch: epoch.withLock { $0 })
    }

    /// Every ticket taken before this is stale. Waits for a grant being written with one (a few hundred
    /// bytes to a local socket), never for acpmux's answer.
    public func invalidate() {
        epoch.withLock { $0 += 1 }
    }

    fileprivate func write(_ ticket: Int, _ bytes: () -> Void) -> Bool {
        epoch.withLockUnchecked { epoch in
            guard epoch == ticket else { return false }
            bytes()
            return true
        }
    }
}

/// One grant's ticket (``JoinConsentGrantGate``).
public nonisolated struct JoinConsentGrantTicket: Sendable {
    let gate: JoinConsentGrantGate
    let epoch: Int

    /// Runs `bytes` (the socket write of the grant) only while the ticket is current, holding the gate's
    /// lock while it runs. False when it was stale: nothing was written.
    public func write(_ bytes: () -> Void) -> Bool {
        gate.write(epoch, bytes)
    }
}

/// A request acpmux refused with `consent_required`: a team machine's screen or control, or one of the person's
/// other Macs asking to open a workspace here (`signedInMachines`).
public nonisolated struct JoinConsentRefusal: Equatable, Sendable {
    public var requester: String
    public var surface: JoinConsentSurface

    public init(requester: String, surface: JoinConsentSurface) {
        self.requester = requester
        self.surface = surface
    }
}
