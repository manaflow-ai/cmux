public import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine")

/// Why the engine did not give this app a bearer token.
public nonisolated enum EngineAuthFailure: Error, Sendable, Equatable, CustomStringConvertible {
    /// The exchange answered `status`.
    case rejected(status: Int)
    /// The exchange's answer had no usable token.
    case malformed
    /// The request failed before an answer (the engine ended, for example).
    case transport(String)

    public var description: String {
        switch self {
        case .rejected(let status): "engine token exchange rejected (HTTP \(status))"
        case .malformed: "engine token exchange answer had no token"
        case .transport(let why): "engine token exchange failed: \(why)"
        }
    }
}

/// The token exchange at the engine's `POST /oauth/token`: the desktop token (an HMAC of the
/// launch secret, ``EngineBootstrap/token(at:)``) for a bearer access token. The bearer lives only
/// in this app's memory; it never reaches a page, a log or a file.
nonisolated enum EngineAuth {
    static let grantType = "urn:ietf:params:oauth:grant-type:token-exchange"
    static let subjectTokenType = "urn:cmux-engine:params:oauth:token-type:environment-bootstrap"
    static let requestedTokenType = "urn:ietf:params:oauth:token-type:access_token"
    static let clientLabel = "cmux"
    static let clientDeviceType = "desktop"

    /// A bearer and when to get a new one.
    struct Bearer: Sendable {
        let token: String
        /// A little before the engine's own expiry; nil when the engine gave none.
        let refreshAfter: Date?
    }

    /// Exchanges `desktopToken` at `endpoint` for a bearer.
    @concurrent static func exchange(desktopToken: String, endpoint: EngineEndpoint, session: URLSession) async throws -> Bearer {
        var request = URLRequest(url: endpoint.httpBase.appendingPathComponent("oauth/token"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(form([
            ("grant_type", grantType),
            ("subject_token", desktopToken),
            ("subject_token_type", subjectTokenType),
            ("requested_token_type", requestedTokenType),
            ("client_label", clientLabel),
            ("client_device_type", clientDeviceType),
        ]).utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw EngineAuthFailure.transport(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            logger.error("engine token exchange answered \(status, privacy: .public)")
            throw EngineAuthFailure.rejected(status: status)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["access_token"] as? String, !token.isEmpty,
              (object["token_type"] as? String)?.lowercased() ?? "bearer" == "bearer"
        else { throw EngineAuthFailure.malformed }
        let lifetime = (object["expires_in"] as? NSNumber)?.doubleValue
        // Renew at 80% of the lifetime, so a request never carries a token about to expire.
        let refreshAfter = lifetime.map { Date().addingTimeInterval(max(0, $0 * 0.8)) }
        return Bearer(token: token, refreshAfter: refreshAfter)
    }

    /// `pairs` as an `application/x-www-form-urlencoded` body.
    static func form(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
    }
}
