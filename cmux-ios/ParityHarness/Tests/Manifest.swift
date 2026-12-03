import Foundation
import XCTest

/// The state manifest of `~/.cache/ios-v2-rig/verify/CRITERIA.md` (A1…F8). Each state says how the
/// current app ("ref") and the rebuilt app ("new") reach it, or exactly why one cannot.
enum Manifest {
    static var states: [StateDef] {
        session + chiefs + conversation + workspaces + workspaceScreen + settings
    }

    // Launch setups shared by the recipes.
    static let refEnv = ["CMUX_MOBILE_MOCK_AUTH": "1"]
    static let refArgs = ["-cmuxMobile.setupComplete", "YES"]
    static func newArgs(_ scenario: String = "populated") -> [String] { ["-cmux-fixture", scenario] }
}
