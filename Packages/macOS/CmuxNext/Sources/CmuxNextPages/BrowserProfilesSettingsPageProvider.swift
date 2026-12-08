public import CmuxNextSettings
public import Foundation

/// Wire-ready cookie & site summary for one browser profile in Settings > Browser Profiles.
public nonisolated struct BrowserProfileStatsPayload: Equatable, Sendable {
    public let cookieCount: Int
    public let siteCount: Int
    public let sites: [String]

    public init(cookieCount: Int, siteCount: Int, sites: [String]) {
        self.cookieCount = cookieCount
        self.siteCount = siteCount
        self.sites = sites
    }

    public var json: JSONValue {
        .object([
            "cookie_count": .number(Double(cookieCount)),
            "site_count": .number(Double(siteCount)),
            "sites": .array(sites.map(JSONValue.string)),
        ])
    }
}

/// Native Settings > Browser Profiles page ops (`cmux.settings.browser_profiles.*`):
/// - `cmux.settings.browser_profiles.stats`: per-profile cookie counts and top signed-in sites.
/// - `cmux.settings.browser_profiles.set_default`: sets the app-wide default browser profile.
@MainActor
public final class BrowserProfilesSettingsPageProvider: PageProvider {
    public nonisolated static let prefix = "cmux.settings.browser_profiles."
    public nonisolated static let statsOp = "cmux.settings.browser_profiles.stats"
    public nonisolated static let setDefaultOp = "cmux.settings.browser_profiles.set_default"

    private let readStats: @MainActor () async -> [String: BrowserProfileStatsPayload]
    private let setDefaultProfile: @MainActor (String) throws -> String

    public init(
        readStats: @escaping @MainActor () async -> [String: BrowserProfileStatsPayload],
        setDefaultProfile: @escaping @MainActor (String) throws -> String
    ) {
        self.readStats = readStats
        self.setDefaultProfile = setDefaultProfile
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.statsOp:
            let summaries = await readStats()
            return .object(["profiles": .object(summaries.mapValues(\.json))])
        case Self.setDefaultOp:
            guard let id = params["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw PageError.invalidParams("id is required")
            }
            do {
                let activeDefault = try setDefaultProfile(id)
                return .object(["default_id": .string(activeDefault)])
            } catch {
                throw PageError.invalidParams(String(describing: error))
            }
        default:
            throw PageError.unknownOp(op)
        }
    }

    public func pageDidClose() {}
}
