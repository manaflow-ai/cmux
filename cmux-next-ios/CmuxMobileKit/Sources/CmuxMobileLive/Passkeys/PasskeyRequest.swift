#if DEBUG
import Foundation

/// One passkey request of a browser tab on a Mac, as that Mac's host sends it on the
/// `passkey-approval` service (`cmux-mobile-host` `passkey.rs`). It exists only when its address
/// and RP ID fit each other: the phone checks that again, so what the sheet names is what is signed.
public struct PasskeyRequest: Equatable, Sendable {
    public enum Kind: String, Sendable { case get, create }

    /// An account the page wants a new passkey for.
    public struct User: Equatable, Sendable {
        var id: Data
        /// The page's words, made safe to show (``shown(_:)``).
        var name: String
    }

    let id: String
    public let kind: Kind
    /// `https://host[:port]`, what the client data says.
    let origin: String
    /// The host of `origin`, what the person reads.
    public let host: String
    public let rpID: String
    let challenge: Data
    let requiresVerification: Bool
    /// The credentials the page allows (get) or already has (create).
    let credentials: [Data]
    /// The new passkey's account (create only).
    public let user: User?
    let expiresIn: Duration

    /// Nil: not a request this phone may answer, with the id to decline when there is one.
    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty,
              let kind = (json["kind"] as? String).flatMap(Kind.init(rawValue:)),
              let origin = json["origin"] as? String, let host = Self.host(ofOrigin: origin),
              let rpID = json["rp_id"] as? String, Self.covers(rpID: rpID, host: host),
              let options = json["options"] as? [String: Any],
              let challenge = Data(base64URL: options["challenge"] as? String), !challenge.isEmpty
        else { return nil }
        let rp = options["rp"] as? [String: Any]
        let named = kind == .get ? options["rpId"] : rp?["id"]
        guard named == nil || named as? String == rpID else { return nil }
        let selection = options["authenticatorSelection"] as? [String: Any]
        let verification = kind == .get ? options["userVerification"] : selection?["userVerification"]
        let listed = options[kind == .get ? "allowCredentials" : "excludeCredentials"] as? [[String: Any]] ?? []
        if kind == .create {
            // ES256 is the one key type made here.
            let types = options["pubKeyCredParams"] as? [[String: Any]] ?? []
            guard types.isEmpty || types.contains(where: { $0["alg"] as? Int == -7 }),
                  let user = options["user"] as? [String: Any], let userID = Data(base64URL: user["id"] as? String),
                  !userID.isEmpty
            else { return nil }
            self.user = User(id: userID, name: Self.shown(user["name"] as? String ?? ""))
        } else {
            user = nil
        }
        self.id = id
        self.kind = kind
        self.origin = origin
        self.host = host
        self.rpID = rpID
        self.challenge = challenge
        requiresVerification = verification as? String == "required"
        credentials = listed.compactMap { Data(base64URL: $0["id"] as? String) }
        // An id that does not read leaves a shorter list, and an empty allow list means "any".
        guard credentials.count == listed.count else { return nil }
        expiresIn = .milliseconds(min(max(json["expires_in_ms"] as? Int ?? 0, 0), 120_000))
    }

    /// The host of a plain `https` origin (or `http` on localhost); nil for anything else.
    static func host(ofOrigin origin: String) -> String? {
        guard origin.allSatisfy(\.isASCII), let parts = URLComponents(string: origin), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.path.isEmpty, parts.query == nil, parts.fragment == nil
        else { return nil }
        let local = host == "localhost" || host.hasSuffix(".localhost")
        guard parts.scheme == "https" || (parts.scheme == "http" && local) else { return nil }
        let port = parts.port.map { ":\($0)" } ?? ""
        return origin == "\(parts.scheme ?? "")://\(host)\(port)" ? host : nil
    }

    /// Whether a page on `host` may use `rpID`: its host or a parent domain. The Mac's engine and
    /// host checked it against the public suffixes too.
    static func covers(rpID: String, host: String) -> Bool {
        rpID == host || (rpID.contains(".") && !rpID.hasPrefix(".") && host.hasSuffix("." + rpID)
            && !host.allSatisfy { $0.isNumber || $0 == "." })
    }

    /// A page's or a Mac's text on one short line, with no character that hides or turns other text.
    static func shown(_ text: String) -> String {
        let plain = text.unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: " "
            default: Character(scalar)
            }
        }
        return String(String(plain).trimmingCharacters(in: .whitespaces).prefix(64))
    }

    /// WebAuthn's client data, made here from what the sheet showed (CCD serialization order).
    var clientData: Data {
        Data(#"{"type":"webauthn.\#(kind.rawValue)","challenge":"\#(challenge.base64URL)","origin":"\#(origin)","crossOrigin":false}"#.utf8)
    }
}

extension Data {
    /// base64url without padding, as WebAuthn's JSON has its bytes.
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String?) {
        guard let text, !text.contains(where: { "+/=".contains($0) }) else { return nil }
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}
#endif
