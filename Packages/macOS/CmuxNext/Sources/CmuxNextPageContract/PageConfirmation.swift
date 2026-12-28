import Foundation

/// What a native confirmation sheet asks before a page call that grants or removes something
/// (install, uninstall, update, grant; delete, billing, firewall, publication for other pages).
/// Page JS cannot prove a gesture (coordinator Q4), so these calls always pass this sheet; only an
/// approved call reaches the owner as the user's own.
public nonisolated struct PageConfirmation: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        case install, uninstall, update, grant, delete, custom
    }

    /// Why a confirmation stays (RFD 0132): before an action that can't be undone, one that spends
    /// money, or one that exposes a machine. A confirm a person's click meets with none of these
    /// guards nothing; it should be the default action with an undo instead
    /// (``PageDescriptor/guardlessConfirms``; the cloud-ergonomics probe counts them as `confirms_guarding_nothing`).
    public enum Guard: String, Sendable, Hashable, CaseIterable {
        case irreversible, spends, exposes
    }

    /// One scope the app asks for, with its class from scope-classes.json and the app's reason.
    public struct Scope: Sendable, Hashable {
        public var scope: String
        public var reason: String
        /// `standard`, `sensitive` or `restricted`.
        public var risk: String

        public init(scope: String, reason: String, risk: String) {
            self.scope = scope
            self.reason = reason
            self.risk = risk
        }
    }

    public var kind: Kind
    /// The subject's display name (the app, the machine).
    public var name: String
    public var scopes: [Scope]
    /// A web app's start URL and the other origins it opens (app-platform.md section 16).
    public var webURL: String?
    public var webOrigins: [String]
    /// For `custom` and `delete`: the sentence under the title.
    public var detail: String?
    /// For `install` with a deploy: where the app's server runs (`self-hosted:<host>`, `cloud-vm:<machine>`).
    public var deployTarget: String?
    /// Params the approved call must carry, set from what this sheet showed (an install from a git
    /// repository binds the `commit` the card listed, so the daemon installs that one).
    public var bind: [String: String]

    public init(kind: Kind, name: String, scopes: [Scope] = [], webURL: String? = nil, webOrigins: [String] = [], detail: String? = nil,
                deployTarget: String? = nil, bind: [String: String] = [:]) {
        self.deployTarget = deployTarget
        self.bind = bind
        self.kind = kind
        self.name = name
        self.scopes = scopes
        self.webURL = webURL
        self.webOrigins = webOrigins
        self.detail = detail
    }

}
