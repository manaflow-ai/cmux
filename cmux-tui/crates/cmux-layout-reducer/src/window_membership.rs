//! Window membership decisions (Swift `WindowManager+Membership`) as pure rules: the app gathers
//! the facts about a workspace and its windows, Rust decides which route a show, claim, reveal,
//! move or new window takes, and Swift runs the registry transition, refusal or window open the
//! answer names. `respond` answers the `window_membership_*` JSON ops; Swift stays the caller
//! until step B.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// Where a show was asked (Swift `ShowOrigin`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ShowOrigin {
    /// A person's gesture inside the window (its sidebar): the workspace shows there.
    ThisWindow,
    /// Anything else (a notification, a link, the CLI): the window that lists it shows it.
    #[default]
    Anywhere,
}

impl ShowOrigin {
    /// After a show's claim left the workspace in another window: whether that window comes
    /// forward. A sidebar pick raises only a window its claim opened (cmux#37371).
    pub fn raises_owner(self, owner_was_open: bool) -> bool {
        self == ShowOrigin::Anywhere || !owner_was_open
    }
}

// MARK: show

/// The facts `show(workspaceID:in:from:)` reads before it claims.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ShowFacts {
    pub view_change_allowed: bool,
    /// A Mac tab shows this Cloud chat in place (`CloudFrontedChats`).
    pub fronted: bool,
    pub origin: ShowOrigin,
    /// The workspace is a guest (a shared space's view) in the asking window.
    pub guest_here: bool,
    /// The window that lists it, when another than the asking one.
    pub other_owner: bool,
    pub owner_open: bool,
    pub owner_live: bool,
    /// A Cloud machine's workspace no window lists (`isHeldCloudWorkspace`).
    pub held_cloud: bool,
    pub window_incognito: bool,
    pub ephemeral: bool,
    /// An open normal window exists (`mostRecentOpen(incognito: false)`).
    pub normal_open: bool,
}

/// What a show does first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ShowRoute {
    /// No view change allowed: nothing.
    None,
    /// A Mac tab shows it in place: that tab shows it.
    Fronted,
    /// Its own open window selects it and comes forward.
    Owner,
    /// A held normal Cloud workspace never files into an incognito window from its sidebar.
    Refuse,
    /// The asking window claims it.
    Claim,
}

pub fn show(facts: &ShowFacts) -> ShowRoute {
    if !facts.view_change_allowed {
        return ShowRoute::None;
    }
    if facts.fronted {
        return ShowRoute::Fronted;
    }
    if facts.origin == ShowOrigin::Anywhere
        && !facts.guest_here
        && facts.other_owner
        && facts.owner_open
        && facts.owner_live
    {
        return ShowRoute::Owner;
    }
    if facts.origin == ShowOrigin::ThisWindow
        && facts.held_cloud
        && facts.window_incognito
        && !facts.ephemeral
        && facts.normal_open
    {
        return ShowRoute::Refuse;
    }
    ShowRoute::Claim
}

/// The facts after a show's claim.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ShowAfterClaimFacts {
    pub origin: ShowOrigin,
    pub guest_here: bool,
    /// Another window than the asking one lists it now, and has a live controller.
    pub other_owner_live: bool,
    /// That window was open before the claim.
    pub owner_was_open: bool,
}

/// Which window shows it after the claim.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShowAfterClaim {
    /// The other window shows it (an unowned ephemeral workspace went to its own incognito window).
    pub in_owner: bool,
    /// That window comes forward.
    pub raises: bool,
}

pub fn show_after_claim(facts: &ShowAfterClaimFacts) -> ShowAfterClaim {
    let in_owner = !facts.guest_here && facts.other_owner_live;
    ShowAfterClaim { in_owner, raises: in_owner && facts.origin.raises_owner(facts.owner_was_open) }
}

// MARK: claim

/// The facts `claim(workspaceID:in:select:)` reads.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ClaimFacts {
    pub requested: bool,
    pub view_change_allowed: bool,
    /// Moving it would cross between an incognito window and a normal one.
    pub crosses_incognito: bool,
    pub held_cloud: bool,
    pub ephemeral: bool,
    pub window_incognito: bool,
    /// A claim waits for it (`claims.pending`), or the daemon has not reported it yet (the claim
    /// protects it then).
    pub pending: bool,
    pub unknown: bool,
    /// The window lists it, as its own or as a guest.
    pub listed: bool,
    pub spaces_on: bool,
    /// It is of another room than the window's (`WindowProfiles.room(of:current:)`).
    pub other_room: bool,
    /// The open window that lists it has a controller.
    pub open_owner: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ClaimRoute {
    /// Refused with the incognito mismatch message.
    Refuse,
    /// A held Cloud workspace of the other kind files into a window of its kind.
    FileHeld,
    /// Listed here: selected (when it shows), never taken.
    Listed,
    /// Spaces off, another room's workspace: its open window selects it.
    OwnerSelects,
    /// Spaces off, another room's workspace no open window lists: a new window on its room.
    OpenInRoom,
    /// The window takes it (entering its room first when it shows).
    Move,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaimPlan {
    pub route: ClaimRoute,
    /// Whether it shows (asked, and view change allowed).
    pub shows: bool,
    /// Protected and not shown: it lands quietly when the daemon reports it.
    pub quiet: bool,
}

pub fn claim(facts: &ClaimFacts) -> ClaimPlan {
    let shows = facts.requested && facts.view_change_allowed;
    let plan = |route, quiet| ClaimPlan { route, shows, quiet };
    if facts.crosses_incognito {
        return plan(ClaimRoute::Refuse, false);
    }
    if facts.held_cloud && facts.ephemeral != facts.window_incognito {
        return plan(ClaimRoute::FileHeld, false);
    }
    let quiet = !shows && (facts.pending || facts.unknown);
    if facts.listed {
        return plan(ClaimRoute::Listed, quiet);
    }
    if shows && !facts.spaces_on && facts.other_room {
        let route =
            if facts.open_owner { ClaimRoute::OwnerSelects } else { ClaimRoute::OpenInRoom };
        return plan(route, quiet);
    }
    plan(ClaimRoute::Move, quiet)
}

// MARK: reveal

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RevealFacts {
    pub view_change_allowed: bool,
    /// The window acting for it is open and has a controller.
    pub owner_open: bool,
    pub has_active: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RevealRoute {
    Owner,
    ClaimActive,
    NewWindow,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RevealPlan {
    pub route: RevealRoute,
    pub shows: bool,
}

pub fn reveal(facts: &RevealFacts) -> RevealPlan {
    let route = if facts.owner_open {
        RevealRoute::Owner
    } else if facts.has_active {
        RevealRoute::ClaimActive
    } else {
        RevealRoute::NewWindow
    };
    RevealPlan { route, shows: facts.view_change_allowed }
}

// MARK: file held

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct FileHeldFacts {
    /// A window lists it now, or a Mac tab shows it in place.
    pub placed: bool,
    pub ephemeral: bool,
    /// The most recent open normal window has a state.
    pub normal_window: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum FileHeldRoute {
    None,
    IncognitoWindow,
    ClaimNormal,
    NewWindow,
}

pub fn file_held(facts: &FileHeldFacts) -> FileHeldRoute {
    if facts.placed {
        FileHeldRoute::None
    } else if facts.ephemeral {
        FileHeldRoute::IncognitoWindow
    } else if facts.normal_window {
        FileHeldRoute::ClaimNormal
    } else {
        FileHeldRoute::NewWindow
    }
}

// MARK: move

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MoveFacts {
    pub select: bool,
    pub view_change_allowed: bool,
    pub window_open: bool,
    pub empty: bool,
    pub crosses_incognito: bool,
    pub spaces_on: bool,
    /// The window is on its own incognito space.
    pub incognito_space: bool,
    pub has_state: bool,
    pub keeping_space: bool,
    /// The first moved workspace another room shows (`WindowProfiles.room(of:current:)`).
    pub first_room: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum MoveRoute {
    /// Nothing moves (a closed or unknown window, or no ids).
    None,
    /// Refused with the incognito mismatch message.
    Refuse,
    Move,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum MoveSpace {
    /// The window keeps its space.
    Keep,
    /// Spaces off: the moved workspaces are pinned to the window's space.
    Pin,
    /// The window enters `firstRoom` first.
    EnterRoom,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MovePlan {
    pub route: MoveRoute,
    pub select: bool,
    pub space: MoveSpace,
}

pub fn move_workspaces(facts: &MoveFacts) -> MovePlan {
    let select = facts.select && facts.view_change_allowed;
    let plan = |route, space| MovePlan { route, select, space };
    if !facts.window_open || facts.empty {
        return plan(MoveRoute::None, MoveSpace::Keep);
    }
    if facts.crosses_incognito {
        return plan(MoveRoute::Refuse, MoveSpace::Keep);
    }
    let space = if !facts.spaces_on && !facts.incognito_space && facts.has_state {
        MoveSpace::Pin
    } else if select
        && !facts.keeping_space
        && !facts.incognito_space
        && facts.has_state
        && facts.first_room.is_some()
    {
        MoveSpace::EnterRoom
    } else {
        MoveSpace::Keep
    };
    plan(MoveRoute::Move, space)
}

// MARK: open window

/// One workspace a new window is asked to list.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct OpenWorkspace {
    pub id: String,
    /// An ephemeral workspace no window lists.
    pub unowned_ephemeral: bool,
    pub held_cloud: bool,
    pub ephemeral: bool,
    /// Whether the window that lists it is incognito; absent when none lists it.
    pub owner_incognito: Option<bool>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct OpenFacts {
    pub workspaces: Vec<OpenWorkspace>,
    pub incognito: bool,
    pub behind: bool,
    pub view_change_allowed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenPlan {
    /// The window opens behind, never key.
    pub behind: bool,
    pub incognito: bool,
    /// The ids the new window lists.
    pub workspaces: Vec<String>,
    /// Held Cloud workspaces of the other kind: each goes to a window of its own kind.
    pub misfits: Vec<String>,
    /// A mix of incognito and normal windows' workspaces: refused, nothing opens.
    pub refuse: bool,
}

pub fn open_window(facts: &OpenFacts) -> OpenPlan {
    let behind = facts.behind || !facts.view_change_allowed;
    let incognito = facts.incognito
        || (!facts.workspaces.is_empty() && facts.workspaces.iter().all(|w| w.unowned_ephemeral));
    let (misfits, kept): (Vec<&OpenWorkspace>, Vec<&OpenWorkspace>) =
        facts.workspaces.iter().partition(|w| w.held_cloud && w.ephemeral != incognito);
    let mut kinds: Vec<bool> = kept.iter().filter_map(|w| w.owner_incognito).collect();
    kinds.sort_unstable();
    kinds.dedup();
    let refuse = !kept.is_empty() && (kinds.len() > 1 || (incognito && kinds == [false]));
    OpenPlan {
        behind,
        incognito,
        workspaces: kept.iter().map(|w| w.id.clone()).collect(),
        misfits: misfits.iter().map(|w| w.id.clone()).collect(),
        refuse,
    }
}

// MARK: reconcile facts

/// One Cloud machine's live workspace, as reconcile counts it.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CloudWorkspace {
    pub id: String,
    /// A window lists it, or a claim (not a background create's) places it.
    pub opened: bool,
    /// It opens its machine (not only agent chats; cmux#45947).
    pub opens_machine: bool,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct UnopenedFacts {
    pub machines: Vec<Vec<CloudWorkspace>>,
}

/// The workspaces of each Cloud machine none of whose workspaces was opened (and opens it):
/// reconcile holds them, in no sidebar, until the person opens that machine here. In machine
/// order, each once.
pub fn unopened_cloud(facts: &UnopenedFacts) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for machine in &facts.machines {
        if machine.iter().any(|w| w.opened && w.opens_machine) {
            continue;
        }
        for w in machine.iter().filter(|w| !w.opened) {
            if !out.contains(&w.id) {
                out.push(w.id.clone());
            }
        }
    }
    out
}

/// What is known about one listed workspace's machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SeenMachine {
    /// Never seen this launch or the last.
    #[default]
    Unseen,
    /// Its machine has a daemon this run (`loaded`: its store loaded).
    Daemon,
    /// An SSH machine or server with no session this run.
    Forgotten,
    /// A Cloud machine with no daemon this run.
    Cloud,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MemberFacts {
    pub id: String,
    /// A claim waits for it, or a machine reports it.
    pub alive: bool,
    pub seen: SeenMachine,
    /// `Daemon`: its store loaded.
    pub loaded: bool,
    /// `Cloud`: the machine left the account (`CloudMachineListFacts.machineLeft`).
    pub machine_left: bool,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DeadFacts {
    pub members: Vec<MemberFacts>,
    pub local_loaded: bool,
    /// Every Cloud machine that could still report workspaces has loaded.
    pub cloud_settled: bool,
}

/// Whether one listed workspace is known gone.
pub fn is_dead(member: &MemberFacts, local_loaded: bool, cloud_settled: bool) -> bool {
    if member.alive {
        return false;
    }
    match member.seen {
        SeenMachine::Daemon => member.loaded,
        SeenMachine::Forgotten => cloud_settled,
        SeenMachine::Cloud => member.machine_left,
        SeenMachine::Unseen => local_loaded && cloud_settled,
    }
}

/// The listed workspaces known gone, in member order.
pub fn dead(facts: &DeadFacts) -> Vec<String> {
    facts
        .members
        .iter()
        .filter(|m| is_dead(m, facts.local_loaded, facts.cloud_settled))
        .map(|m| m.id.clone())
        .collect()
}

// MARK: JSON channel

pub fn handles(operation: &str) -> bool {
    matches!(
        operation,
        "window_membership_show"
            | "window_membership_show_after_claim"
            | "window_membership_claim"
            | "window_membership_reveal"
            | "window_membership_file_held"
            | "window_membership_move"
            | "window_membership_open"
            | "window_membership_unopened_cloud"
            | "window_membership_dead"
    )
}

pub fn respond(operation: &str, request: &[u8]) -> Option<Value> {
    fn read<T: for<'a> Deserialize<'a>>(request: &[u8]) -> Option<T> {
        serde_json::from_slice(request).ok()
    }
    let answer = match operation {
        "window_membership_show" => json!({ "route": show(&read(request)?) }),
        "window_membership_show_after_claim" => json!(show_after_claim(&read(request)?)),
        "window_membership_claim" => json!(claim(&read(request)?)),
        "window_membership_reveal" => json!(reveal(&read(request)?)),
        "window_membership_file_held" => json!({ "route": file_held(&read(request)?) }),
        "window_membership_move" => json!(move_workspaces(&read(request)?)),
        "window_membership_open" => json!(open_window(&read(request)?)),
        "window_membership_unopened_cloud" => json!({ "ids": unopened_cloud(&read(request)?) }),
        "window_membership_dead" => json!({ "ids": dead(&read(request)?) }),
        _ => return None,
    };
    Some(answer)
}

#[cfg(test)]
#[path = "window_membership_tests.rs"]
mod tests;
