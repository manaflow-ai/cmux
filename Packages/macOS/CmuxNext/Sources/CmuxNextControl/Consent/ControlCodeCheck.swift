import Foundation
import Security

/// The Security framework reads behind ``ControlCodeSignatureReader``.
struct ControlCodeCheck {
    static func guest(_ attributes: [String: Any]) -> Result<ControlCodeSignature, ControlCodeSignatureProblem> {
        var made: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &made) == errSecSuccess, let code = made else {
            return .failure(.gone)
        }
        let status = SecCodeCheckValidity(code, [], nil)
        if status == errSecCSUnsigned { return .failure(.unsigned) }
        guard status == errSecSuccess else { return .failure(.invalid) }
        var onDisk: SecStaticCode?
        var url: CFURL?
        if SecCodeCopyStaticCode(code, [], &onDisk) == errSecSuccess, let onDisk { SecCodeCopyPath(onDisk, [], &url) }
        // A SecCode is a SecStaticCode to the signing information call, which then reads the running code's.
        return read(unsafeBitCast(code, to: SecStaticCode.self), path: (url as URL?)?.path ?? "") {
            SecCodeCheckValidity(code, [], $0) == errSecSuccess
        }
    }

    /// The code hash a file's signature claims, unchecked: compared only with the checked hash of running code.
    static func cdhash(ofFile path: String) -> String? {
        var made: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &made) == errSecSuccess, let code = made,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let unique = (info as NSDictionary?)?.object(forKey: kSecCodeInfoUnique) as? Data, !unique.isEmpty else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// The signer `code` claims, each part confirmed by `check`.
    private static func read(_ code: SecStaticCode, path: String, check: (SecRequirement) -> Bool)
        -> Result<ControlCodeSignature, ControlCodeSignatureProblem> {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as NSDictionary?,
              let identifier = fields.object(forKey: kSecCodeInfoIdentifier) as? String, isPlain(identifier),
              let unique = fields.object(forKey: kSecCodeInfoUnique) as? Data, !unique.isEmpty else {
            return .failure(.invalid)
        }
        let cdhash = unique.map { String(format: "%02x", $0) }.joined()
        guard requirement("identifier \"\(identifier)\" and cdhash H\"\(cdhash)\"").map(check) == true else { return .failure(.invalid) }
        var team: String?
        if let claimed = fields.object(forKey: kSecCodeInfoTeamIdentifier) as? String, isTeam(claimed),
           requirement("anchor apple generic and certificate leaf[subject.OU] = \"\(claimed)\"").map(check) == true {
            team = claimed
        }
        let apple = requirement("anchor apple").map(check) == true
        return .success(ControlCodeSignature(identifier: identifier, teamID: team, developer: team == nil ? nil : developerName(fields),
                                             isApple: apple, cdhash: cdhash, path: path))
    }

    /// "Developer ID Application: Jane Doe (TEAM)" reads "Jane Doe".
    private static func developerName(_ fields: NSDictionary) -> String? {
        guard let certificates = fields.object(forKey: kSecCodeInfoCertificates) as? [SecCertificate], let leaf = certificates.first,
              let summary = SecCertificateCopySubjectSummary(leaf) as String? else { return nil }
        var name = summary.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? summary
        if name.hasSuffix(")"), let open = name.lastIndex(of: "(") { name = name.prefix(upTo: open).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? nil : name
    }

    static func requirement(_ text: String) -> SecRequirement? {
        var made: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &made) == errSecSuccess ? made : nil
    }

    /// Letters, digits, `.`, `-` and `_`: nothing that could end a quoted string in a requirement.
    static func isPlain(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier.count <= 255
            && identifier.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    static func isTeam(_ team: String) -> Bool {
        (1...20).contains(team.count)
            && team.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.uppercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0)) }
    }
}
