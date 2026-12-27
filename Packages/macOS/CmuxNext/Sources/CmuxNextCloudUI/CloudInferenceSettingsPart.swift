public import CmuxNextPages
public import CmuxNextPageContract
import Foundation

/// Settings > Cloud > Included models: `cmux.settings.cloud.inference.get` and `cmux.settings.cloud.inference.set`,
/// the Cloud control plane's inference status passed through (``CloudIncludedInference``).
///
/// SECURITY: agreeing to shared-data mode, and an admin's turning it on for a team, let a provider keep and use
/// prompts and outputs. Those two run only after `requirePerson`, the Settings page's own check that the call is the
/// person's HID-backed click or key on that page, spent once, so nothing that drives the page (a script, an agent)
/// agrees for the person. Revoking and turning the team's switch off only narrow and take any input.
///
/// One press can ask for both: a team admin's "Agree and use" on the consent sheet turns the mode on for the team and
/// then agrees for the admin (webviews `inferenceConsent.ts` sends `team:on`, waits for its answer, then `agree`).
/// The press is spent by the first, and the second arrives after the gesture's one second. So a `team:on` the person
/// pressed, once the backend took it, covers one `agree` that follows within ``samePress``; nothing else does, and
/// it is used once.
@MainActor
public final class CloudInferenceSettingsPart: PageProvider {
    /// The status read.
    public static let getOp = "cmux.settings.cloud.inference.get"
    /// The switch.
    public static let setOp = "cmux.settings.cloud.inference.set"
    /// The page's gate for a widening change: throws unless the call is the person's own gesture.
    public typealias RequirePerson = @MainActor (PageCallContext) throws -> Void

    private let inference: CloudIncludedInference
    private let signedIn: @MainActor () -> Bool
    private let requirePerson: RequirePerson
    private let now: @MainActor () -> ContinuousClock.Instant
    /// When the person's press last turned the mode on for the team, until an `agree` uses it or it ages out.
    private var teamPress: ContinuousClock.Instant?
    /// How long after a pressed `team:on` was taken the same press still covers the `agree` the sheet sends next.
    public static let samePress: Duration = .seconds(10)

    /// - Parameters:
    ///   - inference: The control plane's calls.
    ///   - signedIn: Whether a cmux account is signed in; signed out asks nothing and refuses.
    ///   - requirePerson: The page's gesture check.
    ///   - now: The clock ``samePress`` is measured on (a fake in tests).
    public init(inference: CloudIncludedInference, signedIn: @escaping @MainActor () -> Bool, requirePerson: @escaping RequirePerson,
                now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
        self.inference = inference
        self.signedIn = signedIn
        self.requirePerson = requirePerson
    }

    /// Serves the two ops; any other is unknown.
    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.getOp:
            guard signedIn() else { throw Self.unavailable }
            do { return try await inference.status() } catch { throw Self.failure(error) }
        case Self.setOp:
            guard let change = params["change"]?.stringValue.flatMap(CloudIncludedInference.Change.init(rawValue:)) else {
                throw PageError.invalidParams("change is agree, revoke, team:on or team:off")
            }
            // SECURITY: see the type's note. The covered `agree` spends the press's cover whether or not it is taken.
            let covered = change == .agree && teamPress.map { now() - $0 < Self.samePress } == true
            if change == .agree { teamPress = nil }
            if change.widens, !covered { try requirePerson(context) }
            guard signedIn() else { throw Self.unavailable }
            do {
                let status = try await inference.set(change)
                if change == .teamOn { teamPress = now() }
                return status
            } catch {
                throw Self.failure(error)
            }
        default:
            throw PageError.unknownOp(op)
        }
    }

    static let unavailable = PageError(code: "cmux.page.unavailable", message: "included models are unavailable")

    /// The backend's refusal in its own words (a team member who is not an admin, say); anything else is unavailable.
    static func failure(_ error: any Error) -> PageError {
        guard let refusal = error as? CloudIncludedInference.Refusal, let message = refusal.message else { return unavailable }
        return PageError(code: refusal.code ?? "cmux.cloud.inference_refused", message: message)
    }
}
