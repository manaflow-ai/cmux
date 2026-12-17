import Foundation
public import CmuxNextDaemon

/// Runs the Rust-owned Cloud chat move commands and translates their structured answer into a Swift error.
/// The App action binding supplies the tab target and environment; transfer, waiting and readback remain Rust's.
public struct CloudMoveCLI: Sendable {
    public struct Failure: Error, Sendable {
        public let code: String
        public let reason: String
        public let details: [String: String]
        public let mayHaveApplied: Bool

        public init(code: String, reason: String, details: [String: String] = [:], mayHaveApplied: Bool = false) {
            self.code = code
            self.reason = reason
            self.details = details
            self.mayHaveApplied = mayHaveApplied
        }
    }

    private let call: CloudCLICall

    public init(cli: BundledExecutable) {
        call = CloudCLICall(cli: cli)
    }

    public func run(_ arguments: [String], environment: [String: String]?, label: String) async throws {
        let answer: Data
        do {
            answer = try await call.run(arguments, stdin: Data(), timeout: .seconds(1_560), environment: environment)
        } catch {
            throw Failure(code: "cloud_move_failed", reason: "\(label) failed: \(error)", mayHaveApplied: true)
        }
        guard let root = try? JSONSerialization.jsonObject(with: answer) as? [String: Any] else {
            throw Failure(code: "cloud_move_failed", reason: "\(label) returned invalid JSON", mayHaveApplied: true)
        }
        if root["ok"] as? Bool == true { return }
        let error = root["error"] as? [String: Any] ?? root
        let code = (error["code"] as? String) ?? (root["code"] as? String) ?? "cloud_move_failed"
        let message = (error["message"] as? String)
            ?? (root["message"] as? String)
            ?? (root["error"] as? String)
        guard code != "cloud_move_failed" || message != nil || root["ok"] as? Bool == false else { return }
        let detailsObject = (error["details"] as? [String: Any]) ?? (root["details"] as? [String: Any]) ?? [:]
        let details = detailsObject.reduce(into: [String: String]()) { result, item in
            if !(item.value is NSNull) { result[item.key] = String(describing: item.value) }
        }
        throw Failure(code: code, reason: message ?? "\(label) failed", details: details)
    }
}
