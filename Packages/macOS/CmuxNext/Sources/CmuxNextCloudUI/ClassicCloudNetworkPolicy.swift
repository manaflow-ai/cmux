public import Foundation

/// What a Classic machine may reach on the internet (web `networkPolicy.ts`): everything, a list, or only what cmux needs.
public nonisolated struct ClassicCloudNetworkPolicy: Codable, Equatable, Sendable {
    public nonisolated enum Mode: String, Codable, CaseIterable, Sendable {
        case full, allowlist, none
    }

    /// An allowed IP range; `port` and `protocol` narrow it together.
    public nonisolated struct Range: Codable, Equatable, Sendable {
        public var cidr: String
        public var port: Int?
        public var `protocol`: String?
        public var note: String?
        public init(cidr: String, port: Int? = nil, protocol transport: String? = nil) { (self.cidr, self.port, self.protocol) = (cidr, port, transport) }

        /// "203.0.113.0/24 · TCP 443".
        var title: String { port.map { "\(cidr) · \((self.protocol ?? "tcp").uppercased()) \($0)" } ?? cidr }
    }

    public var version = 1
    public var mode = Mode.full
    public var ranges: [Range] = []
    public var domains: [String] = []
    public var presets: [String] = []
    public var allowDns = true

    public init() {}

    /// The policy as a call's argument.
    var argument: [String: any Sendable] {
        let ranges: [[String: any Sendable]] = ranges.map { range in
            var object: [String: any Sendable] = ["cidr": range.cidr]
            object["port"] = range.port
            object["protocol"] = range.protocol
            object["note"] = range.note
            return object
        }
        return ["version": version, "mode": mode.rawValue, "ranges": ranges, "domains": domains, "presets": presets, "allowDns": allowDns]
    }

    // MARK: Edits. Each answers why it was refused, or nil; the server checks again.

    mutating func add(domain raw: String) -> String? {
        var domain = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://"] where domain.hasPrefix(scheme) { domain.removeFirst(scheme.count) }
        domain = domain.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        if domain.hasSuffix(".") { domain.removeLast() }
        if domain.contains("*") { return ClassicCloudStrings.wildcardDomain(raw) }
        guard domain.wholeMatch(of: /([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil else {
            return ClassicCloudStrings.invalidDomain(raw)
        }
        guard !domains.contains(domain) else { return ClassicCloudStrings.alreadyListed(domain) }
        domains.append(domain)
        return nil
    }

    mutating func add(range raw: String, port: String, transport: String) -> String? {
        let cidr = raw.trimmingCharacters(in: .whitespacesAndNewlines), portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isRange(cidr) else { return ClassicCloudStrings.invalidRange(raw) }
        var range = Range(cidr: cidr)
        if !portText.isEmpty {
            guard let number = Int(portText), (1...65535).contains(number) else { return ClassicCloudStrings.invalidPort }
            range = Range(cidr: cidr, port: number, protocol: transport)
        }
        guard !ranges.contains(range) else { return ClassicCloudStrings.alreadyListed(range.title) }
        ranges.append(range)
        return nil
    }

    /// An IPv4 or IPv6 address, with or without a prefix length.
    static func isRange(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard let address = parts.first.map(String.init), parts.count <= 2 else { return false }
        var v4 = in_addr(), v6 = in6_addr()
        let bits = inet_pton(AF_INET, address, &v4) == 1 ? 32 : inet_pton(AF_INET6, address, &v6) == 1 ? 128 : 0
        guard bits > 0 else { return false }
        guard parts.count == 2 else { return true }
        return Int(parts[1]).map { (0...bits).contains($0) } ?? false
    }
}

/// The quick-add groups and always-allowed hosts Classic serves (`GET /api/vm/network-presets`).
public nonisolated struct ClassicCloudNetworkCatalog: Decodable, Equatable, Sendable {
    public nonisolated struct Preset: Decodable, Equatable, Identifiable, Sendable {
        public var id, label: String
        public var domains: [String]
    }

    public var presets: [Preset]
    public var requiredDomains: [String]?
    /// The hosts coding-agent updates download from.
    public var agentUpdateDomains: [String]?

    /// Whether `policy` keeps the agents from updating.
    func blocksAgentUpdates(_ policy: ClassicCloudNetworkPolicy) -> Bool {
        guard policy.mode != .full else { return false }
        var allowed = Set(requiredDomains ?? [])
        if policy.mode == .allowlist {
            allowed.formUnion(policy.domains)
            for preset in presets where policy.presets.contains(preset.id) { allowed.formUnion(preset.domains) }
        }
        return !allowed.isSuperset(of: agentUpdateDomains ?? [])
    }
}

/// A machine's policy, the catalog, and whether the policy is in force yet (`GET` and `PUT /api/vm/{id}/network`).
public nonisolated struct ClassicCloudNetworkState: Decodable, Sendable {
    public nonisolated struct Applied: Decodable, Sendable { public var state, error: String? }

    public var policy: ClassicCloudNetworkPolicy
    public var applied: Applied?
    public var catalog: ClassicCloudNetworkCatalog

    private enum CodingKeys: String, CodingKey { case policy, applied }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        policy = try container.decode(ClassicCloudNetworkPolicy.self, forKey: .policy)
        applied = try container.decodeIfPresent(Applied.self, forKey: .applied)
        catalog = try ClassicCloudNetworkCatalog(from: decoder)
    }
}
