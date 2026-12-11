#if os(iOS)
import Testing
@testable import CmuxMobileOnboarding

/// What setup's opening and closing moments say (`OnboardingMomentCopy`).
@Suite struct OnboardingMomentTests {
    @Test func arrivalGreetsByFirstNameAndNamesTheAccount() {
        let copy = OnboardingMomentCopy.arrival(name: "Aziz Albahar", email: "aziz@example.com")
        #expect(copy.title == "Welcome, Aziz.")
        #expect(copy.subtitle == "Signed in as aziz@example.com")
    }

    /// An account with no name (or one whose name is its address) is not greeted by an address.
    @Test func arrivalWithoutANameWelcomesToCmux() {
        #expect(OnboardingMomentCopy.arrival(name: nil, email: "a@b.co").title == "Welcome to cmux.")
        #expect(OnboardingMomentCopy.arrival(name: "  ", email: "a@b.co").title == "Welcome to cmux.")
        #expect(OnboardingMomentCopy.arrival(name: "a@b.co", email: "a@b.co").title == "Welcome to cmux.")
    }

    /// Sign in with Apple can hide the address: the moment then has one line.
    @Test func arrivalWithoutAnAddressHasNoSecondLine() {
        #expect(OnboardingMomentCopy.arrival(name: "Aziz", email: nil).subtitle == nil)
        #expect(OnboardingMomentCopy.arrival(name: "Aziz", email: " ").subtitle == nil)
    }

    @Test func finishNamesTheMacThatAllowedThePhone() {
        let copy = OnboardingMomentCopy.finish(readyMac: "MacBook Pro")
        #expect(copy.title == "You're all set.")
        #expect(copy.subtitle == "MacBook Pro is connected.")
    }

    /// Setup left with no Mac (Not now): the moment says where to connect one.
    @Test func finishWithoutAMacSaysWhereToConnectOne() {
        #expect(OnboardingMomentCopy.finish(readyMac: nil).subtitle == "Connect a Mac any time from Workspaces.")
        #expect(OnboardingMomentCopy.finish(readyMac: "").subtitle == "Connect a Mac any time from Workspaces.")
    }
}
#endif
