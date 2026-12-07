public import CMUXAuthCore
import Foundation

// What cmux's own row of Settings > Accounts reads from Cloud auth
// (CmuxNextAccounts.CmuxAccountSource; the App declares the conformance).
extension CloudAuth {
    /// The signed-in person's email address, shown in full on Settings > Accounts.
    public var accountEmail: String? { user?.primaryEmail }
    /// The signed-in person's display name, shown as the account title on Settings > Accounts.
    public var accountName: String? { user?.displayName }
    /// The active team or user's metadata plan id before `cloud.plan.get` returns.
    public var accountPlanID: String? {
        guard isSignedIn else { return nil }
        return CMUXAuthPlan.effectivePlanID(cloudPlanID: nil, teamPlanID: activeTeam.activeRow?.plan, userPlanID: user?.plan)
    }
    /// The signed-in account's resolved plan (`Free` when no paid subscription is active).
    public func resolvedAccountPlan(cloudPlanID: String?) -> CMUXAuthPlan {
        let id = CMUXAuthPlan.effectivePlanID(cloudPlanID: cloudPlanID, teamPlanID: activeTeam.activeRow?.plan, userPlanID: user?.plan)
        return CMUXAuthPlan.resolve(id)
    }
    /// The signed-in person's profile picture URL, if any.
    public var accountProfileImageURL: String? { user?.profileImageURL }
    /// A sign-in is in progress (its popup or browser page is open).
    public var isSigningIn: Bool { browserSignIn.isPresentingSignIn }
    /// The sign-in waits in the default browser, or the popup has been open a while.
    public var signInWaitsInBrowser: Bool { browserSignIn.signInIsSlow }
    /// The last sign-in failed (its reason and detail stay in the flow's log).
    public var signInFailed: Bool { browserSignIn.lastFailure != nil }
}
