import Foundation

/// Window membership decisions (show, claim, reveal, move, new window, reconcile's unopened and dead
/// workspaces), asked of the layout reducer (`window_membership_*` of `cmux_layout_reducer_json`,
/// cmux-layout-reducer window_membership.rs, with its parity tests). `WindowManager+Membership` gathers
/// the facts and runs the transition, refusal or window open the answer names.
/// A nil answer (an app FFI from before the ops) takes the quiet answer each rule names.
public nonisolated struct WindowMembershipRules {
    public nonisolated init() {}

    public enum ShowRoute: String, Decodable, Sendable { case none, fronted, owner, refuse, claim }

    /// What a show does first (quiet: the asking window claims it). `thisWindow`: a pick in the
    /// asking window's own sidebar (`ShowOrigin.thisWindow`).
    public static func show(viewChangeAllowed: Bool, fronted: Bool, thisWindow: Bool, guestHere: Bool, otherOwner: Bool,
                            ownerOpen: Bool, ownerLive: Bool, heldCloud: Bool, windowIncognito: Bool, ephemeral: Bool,
                            normalOpen: Bool) -> ShowRoute {
        struct Facts: Encodable {
            var viewChangeAllowed, fronted: Bool, origin: String
            var guestHere, otherOwner, ownerOpen, ownerLive, heldCloud, windowIncognito, ephemeral, normalOpen: Bool
        }
        struct Reply: Decodable { var route: ShowRoute }
        let facts = Facts(viewChangeAllowed: viewChangeAllowed, fronted: fronted, origin: origin(thisWindow),
                          guestHere: guestHere, otherOwner: otherOwner, ownerOpen: ownerOpen, ownerLive: ownerLive,
                          heldCloud: heldCloud, windowIncognito: windowIncognito, ephemeral: ephemeral, normalOpen: normalOpen)
        return (LayoutRules.call("window_membership_show", facts) as Reply?)?.route ?? (viewChangeAllowed ? .claim : .none)
    }

    public struct ShowAfterClaim: Decodable, Sendable { public var inOwner = false, raises = false }

    /// Which window shows it after a show's claim (quiet: the asking one).
    public static func showAfterClaim(thisWindow: Bool, guestHere: Bool, otherOwnerLive: Bool, ownerWasOpen: Bool) -> ShowAfterClaim {
        struct Facts: Encodable { var origin: String, guestHere, otherOwnerLive, ownerWasOpen: Bool }
        let facts = Facts(origin: origin(thisWindow), guestHere: guestHere, otherOwnerLive: otherOwnerLive, ownerWasOpen: ownerWasOpen)
        return LayoutRules.call("window_membership_show_after_claim", facts) ?? ShowAfterClaim()
    }

    public enum ClaimRoute: String, Decodable, Sendable { case refuse, fileHeld, listed, ownerSelects, openInRoom, move }
    public struct ClaimPlan: Decodable, Sendable {
        public var route = ClaimRoute.move, shows = false, quiet = false
    }

    /// What a claim does (quiet: the window takes it, unshown). `pending`: a claim waits for it;
    /// `unknown`: no machine reports it yet; `otherRoom`: it is of another room than the window's.
    public static func claim(requested: Bool, viewChangeAllowed: Bool, crossesIncognito: Bool, heldCloud: Bool, ephemeral: Bool,
                             windowIncognito: Bool, pending: Bool, unknown: Bool, listed: Bool, spacesOn: Bool,
                             otherRoom: Bool, openOwner: Bool) -> ClaimPlan {
        struct Facts: Encodable {
            var requested, viewChangeAllowed, crossesIncognito, heldCloud, ephemeral, windowIncognito: Bool
            var pending, unknown, listed, spacesOn, otherRoom, openOwner: Bool
        }
        let facts = Facts(requested: requested, viewChangeAllowed: viewChangeAllowed, crossesIncognito: crossesIncognito,
                          heldCloud: heldCloud, ephemeral: ephemeral, windowIncognito: windowIncognito, pending: pending,
                          unknown: unknown, listed: listed, spacesOn: spacesOn, otherRoom: otherRoom, openOwner: openOwner)
        return LayoutRules.call("window_membership_claim", facts) ?? ClaimPlan(route: crossesIncognito ? .refuse : .move)
    }

    public enum RevealRoute: String, Decodable, Sendable { case owner, claimActive, newWindow }
    public struct RevealPlan: Decodable, Sendable { public var route = RevealRoute.newWindow, shows = false }

    /// Where a reveal files it (quiet: a new window, unshown).
    public static func reveal(viewChangeAllowed: Bool, ownerOpen: Bool, hasActive: Bool) -> RevealPlan {
        struct Facts: Encodable { var viewChangeAllowed, ownerOpen, hasActive: Bool }
        let facts = Facts(viewChangeAllowed: viewChangeAllowed, ownerOpen: ownerOpen, hasActive: hasActive)
        return LayoutRules.call("window_membership_reveal", facts) ?? RevealPlan()
    }

    public enum FileHeldRoute: String, Decodable, Sendable { case none, incognitoWindow, claimNormal, newWindow }

    /// Where a held Cloud workspace goes (quiet: nowhere). `placed`: a window lists it, or a Mac tab shows it.
    public static func fileHeld(placed: Bool, ephemeral: Bool, normalWindow: Bool) -> FileHeldRoute {
        struct Facts: Encodable { var placed, ephemeral, normalWindow: Bool }
        struct Reply: Decodable { var route: FileHeldRoute }
        let facts = Facts(placed: placed, ephemeral: ephemeral, normalWindow: normalWindow)
        return (LayoutRules.call("window_membership_file_held", facts) as Reply?)?.route ?? .none
    }

    public enum MoveRoute: String, Decodable, Sendable { case none, refuse, move }
    public enum MoveSpace: String, Decodable, Sendable { case keep, pin, enterRoom }
    public struct MovePlan: Decodable, Sendable { public var route = MoveRoute.none, select = false, space = MoveSpace.keep }

    /// What a move into an open window does (quiet: nothing moves). `firstRoom`: the first moved
    /// workspace another room shows.
    public static func move(select: Bool, viewChangeAllowed: Bool, windowOpen: Bool, empty: Bool, crossesIncognito: Bool,
                            spacesOn: Bool, incognitoSpace: Bool, hasState: Bool, keepingSpace: Bool, firstRoom: String?) -> MovePlan {
        struct Facts: Encodable {
            var select, viewChangeAllowed, windowOpen, empty, crossesIncognito, spacesOn, incognitoSpace, hasState, keepingSpace: Bool
            var firstRoom: String?
        }
        let facts = Facts(select: select, viewChangeAllowed: viewChangeAllowed, windowOpen: windowOpen, empty: empty,
                          crossesIncognito: crossesIncognito, spacesOn: spacesOn, incognitoSpace: incognitoSpace,
                          hasState: hasState, keepingSpace: keepingSpace, firstRoom: firstRoom)
        return LayoutRules.call("window_membership_move", facts) ?? MovePlan()
    }

    public struct OpenWorkspace: Encodable, Sendable {
        public var id: String, unownedEphemeral, heldCloud, ephemeral: Bool, ownerIncognito: Bool?
        public init(id: String, unownedEphemeral: Bool, heldCloud: Bool, ephemeral: Bool, ownerIncognito: Bool?) {
            self.id = id; self.unownedEphemeral = unownedEphemeral; self.heldCloud = heldCloud
            self.ephemeral = ephemeral; self.ownerIncognito = ownerIncognito
        }
    }
    public struct OpenPlan: Decodable, Sendable {
        public var behind = true, incognito = false, workspaces: [String] = [], misfits: [String] = [], refuse = true
    }

    /// What a new window lists (quiet: refused, nothing opens).
    public static func open(_ workspaces: [OpenWorkspace], incognito: Bool, behind: Bool, viewChangeAllowed: Bool) -> OpenPlan {
        struct Facts: Encodable { var workspaces: [OpenWorkspace], incognito, behind, viewChangeAllowed: Bool }
        let facts = Facts(workspaces: workspaces, incognito: incognito, behind: behind, viewChangeAllowed: viewChangeAllowed)
        return LayoutRules.call("window_membership_open", facts) ?? OpenPlan()
    }

    public struct CloudWorkspace: Encodable, Sendable {
        public var id: String, opened, opensMachine: Bool
        public init(id: String, opened: Bool, opensMachine: Bool) { self.id = id; self.opened = opened; self.opensMachine = opensMachine }
    }

    /// The workspaces of each Cloud machine none of whose opened workspaces opens it (quiet: none held).
    public static func unopenedCloud(_ machines: [[CloudWorkspace]]) -> [String] {
        struct Facts: Encodable { var machines: [[CloudWorkspace]] }
        struct Reply: Decodable { var ids: [String] }
        return (LayoutRules.call("window_membership_unopened_cloud", Facts(machines: machines)) as Reply?)?.ids ?? []
    }

    public enum SeenMachine: String, Encodable, Sendable { case unseen, daemon, forgotten, cloud }
    public struct Member: Encodable, Sendable {
        public var id: String, alive: Bool, seen: SeenMachine, loaded, machineLeft: Bool
        public init(id: String, alive: Bool, seen: SeenMachine, loaded: Bool = false, machineLeft: Bool = false) {
            self.id = id; self.alive = alive; self.seen = seen; self.loaded = loaded; self.machineLeft = machineLeft
        }
    }

    /// The members known gone (quiet: none).
    public static func dead(_ members: [Member], localLoaded: Bool, cloudSettled: Bool) -> [String] {
        struct Facts: Encodable { var members: [Member], localLoaded, cloudSettled: Bool }
        struct Reply: Decodable { var ids: [String] }
        let facts = Facts(members: members, localLoaded: localLoaded, cloudSettled: cloudSettled)
        return (LayoutRules.call("window_membership_dead", facts) as Reply?)?.ids ?? []
    }

    private static func origin(_ thisWindow: Bool) -> String { thisWindow ? "thisWindow" : "anywhere" }
}
