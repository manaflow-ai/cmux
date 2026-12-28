import Foundation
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
    /// Who asked: a name that machine reports for itself, made plain (``plainName(_:)``), or cmux's own words.
    public let requester: String
    public let surface: JoinConsentSurface
    /// The account this Mac was joined as when it was asked (a `signedInMachines` ask).
    public let account: String?

    public init(requester: String, surface: JoinConsentSurface, account: String? = nil) {
        self.requester = Self.plainName(requester) ?? Self.unnamed(surface)
        self.surface = surface
        self.account = account
    }

    /// ``requester`` is the asking machine's own word, which the sheet says.
    var namesItself: Bool { requester != Self.unnamed(surface) }

    private static func unnamed(_ surface: JoinConsentSurface) -> String {
        surface == .signedInMachines ? JoinConsentStrings.otherMac : JoinConsentStrings.teamMachine
    }

    /// SECURITY: a name another machine reports, as one short plain line, so it can't add lines to the sheet, turn its
    /// text around or hide in it: line breaks and other space are one space, control, text-direction and invisible
    /// characters go, and a letter keeps at most three marks. Nil when nothing is left.
    static func plainName(_ name: String) -> String? {
        var plain = String.UnicodeScalarView(), marks = 0, count = 0
        for scalar in name.unicodeScalars.prefix(4096) where count < 64 {
            let properties = scalar.properties
            if properties.isWhitespace || scalar == "\u{2800}" {
                guard let last = plain.last, last != " " else { continue }
                plain.append(" ")
                count += 1
                continue
            }
            if properties.isDefaultIgnorableCodePoint { continue }
            switch properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            case .nonspacingMark, .enclosingMark, .spacingMark:
                marks += 1
                guard marks <= 3, !plain.isEmpty else { continue }
            default:
                marks = 0
                count += 1
            }
            plain.append(scalar)
        }
        if plain.last == " " { plain.removeLast() }
        return plain.isEmpty ? nil : String(plain)
    }
}
