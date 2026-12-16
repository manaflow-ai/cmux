public import Darwin
import Foundation
import Security

/// Who signed a running program, as the Security framework confirms it for the running code: the signing
/// identifier, the developer team when an Apple-issued certificate carries it, whether it is Apple's own, and the
/// code's hash. cmux remembers a person's approval of a program by this (``ControlProgramIdentity``).
public struct ControlCodeSignature: Sendable, Hashable, Codable {
    public var identifier: String
    /// The developer team, only when an Apple-issued leaf certificate carries it; nil for code signed ad hoc.
    public var teamID: String?
    /// The developer's name on that certificate ("Jane Doe"); nil without a team.
    public var developer: String?
    /// Signed by Apple as part of macOS (`/bin/zsh`, `/usr/bin/python3`).
    public var isApple: Bool
    /// The running code's hash (its code directory), lowercase hex.
    public var cdhash: String
    /// The code's file.
    public var path: String

    public init(identifier: String, teamID: String?, developer: String? = nil, isApple: Bool = false, cdhash: String, path: String) {
        self.identifier = identifier
        self.teamID = teamID
        self.developer = developer
        self.isApple = isApple
        self.cdhash = cdhash
        self.path = path
    }
}

/// Why a program has no signature cmux can remember it by.
public enum ControlCodeSignatureProblem: Error, Sendable, Equatable {
    /// The process is gone.
    case gone
    /// No signature at all.
    case unsigned
    /// A signature that does not match the code, or that cmux cannot read.
    case invalid
}

/// Reads a running process's signature. The App and tests stand in their own.
public struct ControlCodeSignatureReader: Sendable {
    public var process: @Sendable (pid_t) -> Result<ControlCodeSignature, ControlCodeSignatureProblem>
    public var auditToken: @Sendable (audit_token_t) -> Result<ControlCodeSignature, ControlCodeSignatureProblem>

    public init(process: @escaping @Sendable (pid_t) -> Result<ControlCodeSignature, ControlCodeSignatureProblem>,
                auditToken: @escaping @Sendable (audit_token_t) -> Result<ControlCodeSignature, ControlCodeSignatureProblem>) {
        self.process = process
        self.auditToken = auditToken
    }

    /// The Security framework's answer for the running code.
    public static let system = ControlCodeSignatureReader(
        process: { pid in ControlCodeCheck.guest([kSecGuestAttributePid as String: NSNumber(value: pid)]) },
        auditToken: { token in
            var token = token
            return ControlCodeCheck.guest([kSecGuestAttributeAudit as String: Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)])
        })
}
