import Foundation

/// Which sign-in project a build uses.
public struct AuthEnvironment: Sendable, Hashable {
    public let name: String
    public let projectID: String
    /// Empty when the project needs none.
    public let publishableClientKey: String
    /// Where the emailed link points; the app itself signs in with the code in the same email.
    public let callbackURL: String

    public init(name: String, projectID: String, publishableClientKey: String, callbackURL: String) {
        self.name = name
        self.projectID = projectID
        self.publishableClientKey = publishableClientKey
        self.callbackURL = callbackURL
    }

    /// The development project: dev builds, staging data.
    public static let development = AuthEnvironment(
        name: "development",
        projectID: "454ecd03-1db2-4050-845e-4ce5b0cd9895",
        publishableClientKey: "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g",
        callbackURL: "http://localhost:3000/auth/callback"
    )

    /// The production project: shipping builds.
    public static let production = AuthEnvironment(
        name: "production",
        projectID: "9790718f-14cd-4f7e-824d-eaf527a82b82",
        publishableClientKey: "",
        callbackURL: "https://cmux.com/auth/callback"
    )

    /// The environment a build names in its Info.plist (`CmuxAuthEnvironment`); production unless it says development.
    public static func named(_ name: String?) -> AuthEnvironment {
        name == development.name ? .development : .production
    }
}
