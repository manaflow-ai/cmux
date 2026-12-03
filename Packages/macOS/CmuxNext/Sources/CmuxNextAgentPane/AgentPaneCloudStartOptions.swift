public import CmuxNextCloud
import Foundation

/// One environment variable the composer's Cloud options set for a chat (`cloud.startChat` `envVars[]`): a `value`, or a
/// `secretRef` (a vault item name, never the secret) for the machine to resolve, never both. `scope`: `folder` for the
/// chat's own folder (its `.env`, the agent's process), `dependency` for what installs and builds read (package
/// registries, private dependencies). The App passes them to cmux-tui unchanged (``AgentPaneCloudStart/envVars``).
public nonisolated struct AgentPaneCloudStartEnvVar: Sendable, Equatable {
    public enum Scope: String, Sendable, CaseIterable { case folder, dependency }

    public var name: String
    public var value: String?
    public var secretRef: String?
    public var scope: Scope

    public init(name: String, value: String? = nil, secretRef: String? = nil, scope: Scope) {
        (self.name, self.value, self.secretRef, self.scope) = (name, value, secretRef, scope)
    }

    /// The most variables one start carries, and the most bytes one value holds.
    static let limit = 200
    static let valueLimit = 32 * 1024

    /// A POSIX name: an ASCII letter or `_`, then ASCII letters, digits and `_`; at most 128 bytes.
    static func isName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.utf8.count <= 128,
              first == "_" || (first.isASCII && CharacterSet.letters.contains(first)) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
    }

    /// One `envVars` entry, checked; nil for anything else.
    init?(json: Any) {
        guard let object = json as? [String: Any], Set(object.keys).isSubset(of: ["name", "value", "secretRef", "scope"]),
              let name = object["name"] as? String, Self.isName(name),
              let scope = (object["scope"] as? String).flatMap(Scope.init(rawValue:)) else { return nil }
        let value = object["value"], secretRef = object["secretRef"]
        if let value, !((value as? String).map { $0.utf8.count <= Self.valueLimit && !$0.contains("\0") } ?? false) { return nil }
        if let secretRef, !((secretRef as? String).map { !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains("\0") } ?? false) { return nil }
        switch scope {
        // A folder entry names `folder:<file>#<NAME>` only: the app reads the value on this Mac at delivery, never from the page.
        case .folder:
            guard value == nil, let ref = secretRef as? String, AgentPaneCloudEnvVar.folderFile(ref, name: name) != nil else { return nil }
        // A dependency entry carries its plain value (one line), with its environment's `env:<id>` when known.
        case .dependency:
            guard let text = value as? String, !text.contains("\n") else { return nil }
        }
        self.init(name: name, value: value as? String, secretRef: secretRef as? String, scope: scope)
    }

    /// What ``CloudChatEnv`` delivers to the machine for this entry (``AgentPaneCloudEnvVar``).
    public var delivery: AgentPaneCloudEnvVar? {
        switch scope {
        case .folder:
            return secretRef.flatMap { AgentPaneCloudEnvVar.folderFile($0, name: name) }.map { .init(name: name, source: .folder(file: $0)) }
        case .dependency:
            let environment = secretRef.flatMap { $0.hasPrefix("env:") ? String($0.dropFirst(4)) : nil }
            return value.map { .init(name: name, source: .dependency(environment: environment, value: $0)) }
        }
    }

    /// The entry cmux-tui's plan reads (`env_vars[]`: `name`, `value` or `secret_ref`, `scope`).
    public var planEntry: [String: Any] {
        var entry: [String: Any] = ["name": name, "scope": scope.rawValue]
        // One of the two, as cmux-tui's plan reads it; the app delivers values itself (CloudChatEnv), so a ref wins.
        if let secretRef { entry["secret_ref"] = secretRef } else if let value { entry["value"] = value }
        return entry
    }
}

/// The Cloud options of a `cloud.startChat` (the composer's Cloud options menu): `size`, `snapshot`, `envVars` and
/// `mcpServers`, each optional. Nil when any is malformed: the start is refused, never run with part of what was picked.
nonisolated struct AgentPaneCloudStartOptions: Equatable {
    var size: CloudChatSize?
    var snapshot: String?
    var envVars: [AgentPaneCloudStartEnvVar] = []
    /// Nil: not chosen (every server, as before). Empty: none (the chat gets no hosted MCP server).
    var mcpServers: [String]?

    static let mcpServerLimit = 64

    /// A platform id (a snapshot's, an MCP server's): 1 to 128 ASCII letters, digits, `_`, `-` and `.`.
    static func isID(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count)
            && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_-.".unicodeScalars.contains($0)) }
    }

    init?(params: [String: Any]?) {
        if let value = params?["size"] {
            guard let size = (value as? String).flatMap(CloudChatSize.init(rawValue:)) else { return nil }
            self.size = size
        }
        if let value = params?["snapshot"] {
            guard let snapshot = value as? String, Self.isID(snapshot) else { return nil }
            self.snapshot = snapshot
        }
        if let value = params?["envVars"] {
            guard let list = value as? [Any], list.count <= AgentPaneCloudStartEnvVar.limit else { return nil }
            let vars = list.compactMap(AgentPaneCloudStartEnvVar.init(json:))
            // One entry per name and scope: a later one would silently win on the machine.
            guard vars.count == list.count, Set(vars.map { "\($0.scope.rawValue)/\($0.name)" }).count == vars.count else { return nil }
            envVars = vars
        }
        if let value = params?["mcpServers"] {
            guard let list = value as? [Any], list.count <= Self.mcpServerLimit else { return nil }
            let ids = list.compactMap { ($0 as? String).flatMap { Self.isID($0) ? $0 : nil } }
            guard ids.count == list.count else { return nil }
            var seen = Set<String>()
            mcpServers = ids.filter { seen.insert($0).inserted }
        }
    }
}

extension AgentPaneCloudStart {
    /// The plan's upgrade card for a ``requestedSize`` past the plan's largest (``planMax``); nil when the plan gives it
    /// or is not known (the server's own `cloud.size.locked` answers then).
    public var requestedSizeRefusal: CloudSizeLocked? {
        guard let requestedSize, let planMax, requestedSize > planMax else { return nil }
        return CloudSizeLocked(needed: requestedSize, allowed: planMax, folderBytes: folderBytes)
    }

    /// `size` raised to ``requestedSize`` (the Cloud options' floor); `size` unchanged when nothing was picked.
    func atLeastRequested(_ size: CloudChatSize?) -> CloudChatSize? {
        guard let requestedSize else { return size }
        return size.map { max($0, requestedSize) } ?? requestedSize
    }
}
