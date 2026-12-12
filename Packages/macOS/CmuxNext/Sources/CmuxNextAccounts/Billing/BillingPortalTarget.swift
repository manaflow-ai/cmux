package import Foundation

/// What Manage Billing (`billing.openPortal`) is asked to open, from the action's arguments: the account's billing
/// page, a credit pack's payment page (the billing card's Buy credits: `credits`, `pack`), or the team's page where
/// seats are added and removed (`seats`).
package nonisolated enum BillingPortalTarget: Sendable, Hashable {
    /// The account's billing page.
    case portal
    /// Buy credits: `pack` is the pack the person clicked, nil when none (or nothing a pack id could be) was named.
    case credits(pack: String?)
    /// Add or remove seats: the active team's billing page.
    case seats

    /// From `billing.openPortal`'s `credits`, `pack` and `seats` arguments. Seats win over credits; a `seats` word
    /// other than `add` or `remove`, like no argument at all, is the plain portal.
    package init(credits: String?, pack: String?, seats: String?) {
        if let seats, ["add", "remove"].contains(seats) {
            self = .seats
        } else if let credits, !credits.isEmpty {
            self = .credits(pack: pack.flatMap { Self.isPackID($0) ? $0 : nil })
        } else {
            self = .portal
        }
    }

    /// Whether the page opened is a team's (`?team=`): seats belong to the active team.
    package var namesTeam: Bool { self == .seats }

    /// The pack whose payment page is asked for first, before falling back to the billing page.
    package var pack: String? {
        if case .credits(let pack) = self { pack } else { nil }
    }

    /// A pack id as the backend names them (`pack_25`): short, ASCII letters, digits, `_` and `-`.
    static func isPackID(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
        }
    }

    /// The page to open: `checkout` when it is one this build opens (https, and not a live payment page while
    /// ``BillingLivePolicy`` refuses those), else `portal`.
    package func page(portal: URL, checkout: URL?, policy: BillingLivePolicy = .shipped) -> URL {
        guard pack != nil, let checkout, checkout.scheme?.lowercased() == "https", !policy.refuses(checkout) else { return portal }
        return checkout
    }
}
