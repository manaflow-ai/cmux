import CmuxCore
import Foundation
import StackAuth

/// Why a sign-in step failed, in words for the person.
public struct SignInError: LocalizedError, Sendable, Hashable {
    public let message: String

    public var errorDescription: String? { message }

    /// The message for an error from the sign-in service or the network.
    static func describing(_ error: any Error) -> SignInError {
        if let error = error as? SignInError { return error }
        if let error = error as? StackAuthError { return SignInError(message: message(forCode: error.code, fallback: error.message)) }
        if (error as? URLError) != nil {
            return SignInError(message: "Can't reach the sign-in service. Check your connection and try again.")
        }
        return SignInError(message: error.localizedDescription)
    }

    static func message(forCode code: String, fallback: String) -> String {
        switch code.uppercased() {
        case "VERIFICATION_CODE_NOT_FOUND", "INVALID_VERIFICATION_CODE", "VERIFICATION_CODE_ERROR":
            "That code isn't right. Check the email and try again."
        case "VERIFICATION_CODE_EXPIRED":
            "That code expired. Go back and send a new one."
        case "VERIFICATION_CODE_ALREADY_USED":
            "That code was already used. Go back and send a new one."
        case "VERIFICATION_CODE_MAX_ATTEMPTS_REACHED":
            "Too many tries. Go back and send a new code."
        case "REDIRECT_URL_NOT_WHITELISTED":
            "This build can't send sign-in emails yet (its callback address is not trusted)."
        case "USER_EMAIL_ALREADY_EXISTS", "SIGN_UP_NOT_ENABLED":
            "There's no cmux account for that email in this environment."
        default:
            fallback.isEmpty ? "Sign-in failed (\(code))." : fallback
        }
    }
}

/// The nonce each emailed code is checked against, per address.
private actor PendingCodes {
    private var nonces: [String: String] = [:]

    func set(_ nonce: String, for email: String) { nonces[email.lowercased()] = nonce }
    func nonce(for email: String) -> String? { nonces[email.lowercased()] }
    func clear(_ email: String) { nonces[email.lowercased()] = nil }
}

/// The account of the stored session, kept so a launch without the network still knows who it is.
/// It holds a name and an address, never a token: tokens stay in the Keychain.
struct RememberedAccount: Sendable {
    let key: String
    let defaults: @Sendable () -> UserDefaults

    func save(_ account: Account) {
        defaults().set(["id": account.id, "name": account.name, "email": account.email], forKey: key)
    }

    func load() -> Account? {
        guard let stored = defaults().dictionary(forKey: key) as? [String: String],
              let id = stored["id"], let name = stored["name"], let email = stored["email"] else { return nil }
        return Account(id: id, name: name, email: email)
    }

    func clear() {
        defaults().removeObject(forKey: key)
    }
}

extension SessionClient {
    /// The live session: emailed-code sign-in against `environment`, tokens kept in the Keychain,
    /// so a later launch restores the session without the network deciding it.
    public static func live(environment: AuthEnvironment, defaults: @escaping @Sendable () -> UserDefaults = { .standard }) -> SessionClient {
        let stack = StackClientApp(
            projectId: environment.projectID,
            publishableClientKey: environment.publishableClientKey,
            tokenStore: .keychain,
            noAutomaticPrefetch: true
        )
        let pending = PendingCodes()
        let remembered = RememberedAccount(key: "cmux.auth.account.\(environment.name)", defaults: defaults)

        @Sendable func account() async throws -> Account? {
            guard let user = try await stack.getUser() else { return nil }
            let email = await user.primaryEmail ?? ""
            let name = await user.displayName ?? ""
            let account = Account(id: await user.id, name: name.isEmpty ? Self.name(fromEmail: email) : name, email: email)
            remembered.save(account)
            return account
        }

        return SessionClient(
            restore: {
                guard await stack.getRefreshToken() != nil else { return .signedOut }
                // A stored session with the service unreachable is still a session: the app opens
                // as the account it last saw. Only the service saying "no user" signs the person out.
                do {
                    if let account = try await account() { return .signedIn(account) }
                    remembered.clear()
                    return .signedOut
                } catch {
                    return remembered.load().map(SessionState.signedIn) ?? .signedOut
                }
            },
            requestCode: { email in
                do {
                    let nonce = try await stack.sendMagicLinkEmail(email: email, callbackUrl: environment.callbackURL)
                    await pending.set(nonce, for: email)
                } catch {
                    throw SignInError.describing(error)
                }
            },
            verifyCode: { email, code in
                guard let nonce = await pending.nonce(for: email) else {
                    throw SignInError(message: "That code expired. Go back and send a new one.")
                }
                do {
                    try await stack.signInWithMagicLink(code: composedCode(code, nonce: nonce))
                    guard let account = try await account() else {
                        throw SignInError(message: "Signed in, but the account didn't load. Try again.")
                    }
                    await pending.clear(email)
                    return account
                } catch {
                    throw SignInError.describing(error)
                }
            },
            signOut: {
                remembered.clear()
                try? await stack.signOut()
            }
        )
    }

    /// What the service checks: the typed code, lowercased, followed by the nonce from the send.
    static func composedCode(_ code: String, nonce: String) -> String {
        code.lowercased() + nonce
    }

    /// A display name for an account that has none: the part of its address before the @.
    static func name(fromEmail email: String) -> String {
        String(email.split(separator: "@").first ?? "")
    }
}
