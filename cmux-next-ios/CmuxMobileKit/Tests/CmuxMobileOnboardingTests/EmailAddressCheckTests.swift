#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileOnboarding

/// Email sign-in's Continue: on for an address a code can reach, off for one it cannot. The code
/// step slides in before the code is sent, so a malformed address must never get that far.
@Suite struct EmailAddressCheckTests {
    @Test func acceptsOrdinaryAddresses() {
        for address in ["a@b.co", "aziz@example.com", " first.last+tag@mail.example.org ", "x@sub.domain.io"] {
            #expect(EmailSignInSheet.isPlausibleEmail(address), "\(address)")
        }
    }

    @Test func refusesAddressesNoCodeCanReach() {
        // "a@@b.com" and "a@b.com@" passed the old check: `split` dropped the empty pieces.
        for address in ["", "a", "a@", "@b.com", "a@@b.com", "a@b.com@", "a@.com", "a@b.", "a@b", "a@b..com", "a b@c.com", "a@b.c om"] {
            #expect(!EmailSignInSheet.isPlausibleEmail(address), "\(address)")
        }
    }
}
#endif
