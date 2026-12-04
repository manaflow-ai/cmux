#if canImport(Security)
// Code signatures are Apple-only; a Linux build has no signature checker.
import Dispatch
public import Foundation
import Security

/// Checks a pack item with `SecStaticCodeCheckValidity`: strict validation,
/// every architecture, nested code (a helper app's executable, the
/// framework's libraries), against the requirement
/// `anchor apple generic and certificate leaf[subject.OU] = "<team>"`
/// (a Developer ID certificate of that team).
public struct SecCodeChromiumRuntimeSignatureChecker: ChromiumRuntimeSignatureChecking {
    /// Creates a checker.
    public init() {}

    public func check(_ item: URL, teamID: String) async throws(ChromiumRuntimeInstallError) {
        let result: Result<Void, ChromiumRuntimeInstallError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.validate(item, teamID: teamID))
            }
        }
        try result.get()
    }

    private static func validate(_ item: URL, teamID: String) -> Result<Void, ChromiumRuntimeInstallError> {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(item as CFURL, [], &code) == errSecSuccess, let code else {
            return .failure(.signature(item.lastPathComponent))
        }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return .failure(.signature("requirement for \(teamID)"))
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        // concurrency-allow: the ChromiumRuntimeInstaller actor calls it during an install, never main
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            return .failure(.signature(item.lastPathComponent))
        }
        return .success(())
    }
}
#endif
