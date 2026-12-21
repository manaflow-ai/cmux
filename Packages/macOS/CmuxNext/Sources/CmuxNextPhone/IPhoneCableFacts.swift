/// What the tools said about each Cable step for one phone (`connection::CableFacts`): true done, false not done,
/// nil unread.
public struct IPhoneCableFacts: Sendable, Hashable, Codable {
    public var xcode: Bool?
    public var trusted: Bool?
    public var developerMode: Bool?
    public var developerTools: Bool?
    public var missingFeatures: [String]

    public init(xcode: Bool? = nil, trusted: Bool? = nil, developerMode: Bool? = nil, developerTools: Bool? = nil,
                missingFeatures: [String] = []) {
        self.xcode = xcode
        self.trusted = trusted
        self.developerMode = developerMode
        self.developerTools = developerTools
        self.missingFeatures = missingFeatures
    }

    enum CodingKeys: String, CodingKey {
        case xcode, trusted
        case developerMode = "developer_mode"
        case developerTools = "developer_tools"
        case missingFeatures = "missing_features"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        xcode = try c.decodeIfPresent(Bool.self, forKey: .xcode)
        trusted = try c.decodeIfPresent(Bool.self, forKey: .trusted)
        developerMode = try c.decodeIfPresent(Bool.self, forKey: .developerMode)
        developerTools = try c.decodeIfPresent(Bool.self, forKey: .developerTools)
        missingFeatures = try c.decodeIfPresent([String].self, forKey: .missingFeatures) ?? []
    }
}
