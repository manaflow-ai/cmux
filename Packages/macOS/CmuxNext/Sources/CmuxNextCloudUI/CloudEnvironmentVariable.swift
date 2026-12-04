import Foundation

/// One variable of a Cloud environment (CloudDO's `CloudEnvironmentVariable`): a plain `value`, baked
/// into the snapshot, or a `secret` whose value never enters it. On a CloudDO environment `secret` names
/// a vault item; on one of `/v1/cloud-environments` it is the secret's own name and `hosts` are where its
/// value is sent (absent from a server that predates them). A value is never answered.
public nonisolated struct CloudEnvironmentVariable: Codable, Equatable, Sendable {
    public var name: String
    public var value: String?
    public var secret: String?
    public var hosts: [String]?

    private enum CodingKeys: String, CodingKey { case name, value, secret, hosts }

    public init(name: String, value: String? = nil, secret: String? = nil, hosts: [String]? = nil) {
        self.name = name
        self.value = value
        self.secret = secret
        self.hosts = hosts
    }

    /// Writes only the side it has: CloudDO takes `{name, value}` or `{name, secret}` (the page reads
    /// `hosts` beside a secret; `cloud.environment.set` ignores them).
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(value, forKey: .value)
        try c.encodeIfPresent(secret, forKey: .secret)
        try c.encodeIfPresent(hosts, forKey: .hosts)
    }
}

/// A secret a Settings Save writes to a `/v1/cloud-environments` environment through the composer's
/// environment store (`set_secrets`): a new one, a new value, or new hosts. No `value` keeps the stored one.
public nonisolated struct CloudEnvironmentSecretWrite: Codable, Equatable, Sendable {
    public var name: String
    public var value: String?
    public var hosts: [String]

    public init(name: String, value: String? = nil, hosts: [String]) {
        self.name = name
        self.value = value
        self.hosts = hosts
    }
}
