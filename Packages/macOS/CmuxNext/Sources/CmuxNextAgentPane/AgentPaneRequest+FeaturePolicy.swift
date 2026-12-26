import Foundation

extension AgentPaneRequest {
    /// Host-owned requests that can start, configure, or spend cmux Cloud or its inference service.
    /// Keeping this list beside the request enum gives Cloud v2 and v3 pages one policy choke point.
    var isCloudPolicySensitive: Bool {
        switch self {
        case .sandboxRun, .cloudSignIn, .cloudSetUp, .cloudSetupState, .cloudConnect,
             .cloudSignInCancel, .cloudPlanSubscribe, .cloudInferenceConsent, .cloudLimitAsk,
             .cloudMachine, .cloudHybridKeepCount, .cloudRepository, .cloudEnvironment,
             .cloudFolderEnv, .shareMachineWithMe, .moveToMachine:
            return true
        default:
            return false
        }
    }
}
