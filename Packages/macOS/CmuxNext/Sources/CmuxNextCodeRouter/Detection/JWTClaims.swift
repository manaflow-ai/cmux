import Foundation

/// The payload claims of a JWT, decoded without verifying the signature.
/// Used only for non-secret identity fields (email, plan, expiry) of a
/// token the user's own CLI stored; the token itself is never kept.
struct JWTClaims {
    let values: [String: Any]

    init?(token: String) {
        let scanner = CodeRouterUTF8Scanner()
        let codec = CodeRouterCodecScanner()
        enum PayloadDecode { case decoded(Data), invalid, needsScalarSplit }
        let step: PayloadDecode = scanner.withUTF8Bytes(token) { buf in
            let count = buf.count
            var dot1 = -1, dot2 = -1
            var orAll: UInt8 = 0
            for i in 0..<count {
                let b = buf[i]
                orAll |= b
                if b == 0x2E {
                    if dot1 < 0 { dot1 = i }
                    else if dot2 < 0 { dot2 = i }
                    else { return (orAll & 0x80) != 0 ? .needsScalarSplit : .invalid }
                }
            }
            guard dot1 >= 0, dot2 >= 0 else { return .invalid }
            if (orAll & 0x80) != 0,
               (dot1 + 1 < count && buf[dot1 + 1] >= 0x80) || (dot2 + 1 < count && buf[dot2 + 1] >= 0x80) {
                return .needsScalarSplit
            }
            guard let data = codec.decodeBase64URL(buf, start: dot1 + 1, end: dot2) else { return .invalid }
            return .decoded(data)
        }
        let data: Data
        switch step {
        case .decoded(let decoded):
            data = decoded
        case .invalid:
            return nil
        case .needsScalarSplit:
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            let middle = String(parts[1])
            guard let decoded = scanner.withUTF8Bytes(middle, { codec.decodeBase64URL($0, start: 0, end: $0.count) }) else {
                return nil
            }
            data = decoded
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        values = object
    }

    var email: String? { (values["email"] as? String).flatMap { $0.isEmpty ? nil : $0 } }

    /// `exp` as a date.
    var expiry: Date? {
        if let seconds = values["exp"] as? Double { return Date(timeIntervalSince1970: seconds) }
        if let seconds = values["exp"] as? Int { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        return nil
    }

    /// The ChatGPT plan OpenAI puts in Codex tokens (`plus`, `pro`, `team`).
    var chatGPTPlan: String? {
        let auth = values["https://api.openai.com/auth"] as? [String: Any]
        return (auth?["chatgpt_plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}
