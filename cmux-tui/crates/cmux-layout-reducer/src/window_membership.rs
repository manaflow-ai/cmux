//! The window manager's membership decisions (Swift `WindowManager+Membership`) as pure rules:
//! the app gathers the facts (daemon lists, claims, which windows have controllers), Rust decides
//! where each workspace goes and what the claims become, and Swift runs the registry transition
//! and the window changes the answer names. `respond` answers the `membership_*` JSON ops; Swift
//! stays the caller until step B.
//!
//! Reconcile is two ops because `EphemeralWorkspaces.placements` runs between them in Swift and
//! reads app state: `membership_place` (claimed and incognito placements, the unopened Cloud
//! machines' workspaces, the background claims they drop) and `membership_hold` (the held set,
//! the claims a landed workspace clears, and the per-window selections reconcile asks for).

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

/// Every op this module answers.
pub const OPS: [&str; 8] = [
    "membership_unopened_cloud",
    "membership_place",
    "membership_hold",
    "membership_is_dead",
    "membership_hand_off_key",
    "membership_sync_plan",
    "membership_repair_wanted",
    "membership_profile_tags",
];

/// Whether `operation` is one of this module's.
pub fn handles(operation: &str) -> bool {
    OPS.contains(&operation)
}

// MARK: Unopened Cloud machines

/// Swift `WindowManager.unopenedCloudWorkspaces`: a Cloud machine's workspaces join a window only
/// once the person opened that machine here (one of its workspaces is `opened` and opens the
/// machine, i.e. it is not in `agent_only`). Returns the workspaces of every machine with none
/// such that are not opened themselves, sorted (Swift returns a `Set`).
pub fn unopened_cloud(
    machines: &[Vec<String>],
    opened: impl Fn(&str) -> bool,
    opens_machine: impl Fn(&str) -> bool,
) -> BTreeSet<String> {
    machines
        .iter()
        .filter(|ids| !ids.iter().any(|id| opened(id) && opens_machine(id)))
        .flatten()
        .filter(|id| !opened(id))
        .cloned()
        .collect()
}

/// The facts `membership_unopened_cloud` reads.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct UnopenedFacts {
    /// Each Cloud machine's live workspace ids.
    pub machines: Vec<Vec<String>>,
    /// The workspaces that count as opened (owned by a window, or claimed in the foreground).
    pub opened: Vec<String>,
    /// The workspaces whose machine holds only agent chats (`holdsOnlyAgentChats`): they never
    /// open their machine by themselves.
    pub agent_only: Vec<String>,
}

// MARK: Reconcile, first half

/// The facts `membership_place` reads, all as Swift's `reconcileMembership` holds them before its
/// `EphemeralWorkspaces.placements` call.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PlaceFacts {
    /// Every daemon's workspace ids in sidebar order, daemons in order.
    pub live: Vec<String>,
    /// The workspaces the registry gives an owner window.
    pub owned: Vec<String>,
    /// The registry's open windows.
    pub open_windows: Vec<String>,
    /// `claims.pending`: workspace -> the window it was claimed for.
    pub pending: BTreeMap<String, String>,
    /// `claims.background`: claims a background create made.
    pub background: Vec<String>,
    /// `claims.quiet`: claims that select nothing.
    pub quiet: Vec<String>,
    /// For each unowned live workspace, the incognito windows its tabs came from
    /// (`incognitoTabHomes` of its tabs, in tab order).
    pub incognito_homes: BTreeMap<String, Vec<String>>,
    /// Each Cloud machine with a session: its live ids that resolve to that machine.
    pub cloud: Vec<Vec<String>>,
    /// Workspaces whose machine holds only agent chats.
    pub agent_only: Vec<String>,
}

/// What `membership_place` answers: the placements before the ephemeral ones, the unopened Cloud
/// workspaces, and the claims as they stand after it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlacePlan {
    pub placements: BTreeMap<String, String>,
    pub unopened: BTreeSet<String>,
    pub pending: BTreeMap<String, String>,
    pub background: BTreeSet<String>,
    pub quiet: BTreeSet<String>,
}

/// The first half of Swift `reconcileMembership`, up to its ephemeral placements.
pub fn place(facts: &PlaceFacts) -> PlacePlan {
    let owned: HashSet<&str> = facts.owned.iter().map(String::as_str).collect();
    let open: HashSet<&str> = facts.open_windows.iter().map(String::as_str).collect();
    let mut placements = facts.pending.clone();
    // A tab moved out of an incognito window into a new workspace keeps its kind: that workspace
    // goes back to the (open) incognito window it came from, never to a normal one.
    for id in &facts.live {
        if owned.contains(id.as_str()) || placements.contains_key(id) {
            continue;
        }
        let home = facts
            .incognito_homes
            .get(id)
            .and_then(|homes| homes.iter().find(|w| open.contains(w.as_str())));
        if let Some(home) = home {
            placements.insert(id.clone(), home.clone());
        }
    }
    let mut pending = facts.pending.clone();
    // background ⊆ pending.
    let mut background: BTreeSet<String> =
        facts.background.iter().filter(|id| pending.contains_key(*id)).cloned().collect();
    let mut quiet: BTreeSet<String> = facts.quiet.iter().cloned().collect();
    let agent_only: HashSet<&str> = facts.agent_only.iter().map(String::as_str).collect();
    let unopened = unopened_cloud(
        &facts.cloud,
        |id| owned.contains(id) || (placements.contains_key(id) && !background.contains(id)),
        |id| !agent_only.contains(id),
    );
    // A background create's claim never places a held workspace: opening its machine does.
    for id in &unopened {
        if background.remove(id) {
            pending.remove(id);
            placements.remove(id);
            quiet.remove(id);
        }
    }
    PlacePlan { placements, unopened, pending, background, quiet }
}

// MARK: Reconcile, second half

/// The facts `membership_hold` reads: `membership_place`'s answer with the ephemeral placements
/// merged in (a claim wins), and the app's holds.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HoldFacts {
    pub live: Vec<String>,
    pub owned: Vec<String>,
    pub placements: BTreeMap<String, String>,
    pub unopened: Vec<String>,
    pub pending: BTreeMap<String, String>,
    pub background: Vec<String>,
    pub quiet: Vec<String>,
    /// `FirstTabHold.held(live)`: workspaces awaiting their first tab.
    pub first_tab_held: Vec<String>,
    /// `agentTabs.frontedChats.workspaceIDs`.
    pub fronted: Vec<String>,
    /// Whether an ephemeral workspace is being created here (`pendingEphemeralWindows` not empty).
    pub ephemeral_pending: bool,
    /// The live workspaces on the local daemon (`services.daemon`).
    pub local: Vec<String>,
    /// The windows that await the restore (`awaitsRestore`).
    pub awaiting_restore: Vec<String>,
}

/// What `membership_hold` answers.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HoldPlan {
    /// The orphans reconcile leaves unowned this time.
    pub held: BTreeSet<String>,
    /// Window -> the workspaces claimed for it that land now, in live order: selected there.
    pub preferred: BTreeMap<String, Vec<String>>,
    pub pending: BTreeMap<String, String>,
    pub background: BTreeSet<String>,
    pub quiet: BTreeSet<String>,
}

/// The second half of Swift `reconcileMembership`, from its held set to the selections it asks for.
pub fn hold(facts: &HoldFacts) -> HoldPlan {
    let owned: HashSet<&str> = facts.owned.iter().map(String::as_str).collect();
    let live: HashSet<&str> = facts.live.iter().map(String::as_str).collect();
    let local: HashSet<&str> = facts.local.iter().map(String::as_str).collect();
    let awaiting: HashSet<&str> = facts.awaiting_restore.iter().map(String::as_str).collect();
    let mut held: BTreeSet<String> = facts.first_tab_held.iter().cloned().collect();
    held.extend(facts.unopened.iter().cloned());
    held.extend(facts.fronted.iter().cloned());
    // While an ephemeral workspace is being created here, a new unflagged one of this daemon may
    // be it before its flag arrived: it waits for the create's claim.
    if facts.ephemeral_pending {
        held.extend(
            facts
                .live
                .iter()
                .filter(|id| {
                    !owned.contains(id.as_str())
                        && !facts.placements.contains_key(*id)
                        && local.contains(id.as_str())
                })
                .cloned(),
        );
    }
    // One claimed for a window that awaits the restore waits for it.
    held.extend(
        facts
            .placements
            .iter()
            .filter(|(id, window)| live.contains(id.as_str()) && awaiting.contains(window.as_str()))
            .map(|(id, _)| id.clone()),
    );
    let mut pending = facts.pending.clone();
    let mut background: BTreeSet<String> = facts.background.iter().cloned().collect();
    let landed: Vec<String> = pending
        .keys()
        .filter(|id| live.contains(id.as_str()) && !held.contains(*id))
        .cloned()
        .collect();
    for id in &landed {
        pending.remove(id);
        background.remove(id);
    }
    // A claimed workspace is selected in its window, unless it was claimed quietly.
    let mut quiet: BTreeSet<String> = facts.quiet.iter().cloned().collect();
    let mut preferred: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for id in &facts.live {
        if owned.contains(id.as_str()) || held.contains(id) {
            continue;
        }
        if let Some(window) = facts.placements.get(id)
            && !quiet.contains(id)
        {
            preferred.entry(window.clone()).or_default().push(id.clone());
        }
    }
    quiet.retain(|id| !(live.contains(id.as_str()) && !held.contains(id)));
    HoldPlan { held, preferred, pending, background, quiet }
}

// MARK: Dead workspaces

/// Where a workspace was last seen, as `isDead` reads its machine.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SeenMachine {
    /// A daemon of that machine is connected this run.
    pub has_daemon: bool,
    /// That daemon's store has loaded.
    pub daemon_loaded: bool,
    /// The machine id is a Cloud machine's (`MachineRegistry.isCloudMachineID`).
    pub cloud: bool,
    /// `cloudList(...).machineLeft(...)`: the machine left the account.
    pub machine_left: bool,
}

/// The facts `membership_is_dead` reads.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DeadFacts {
    /// A claim for it is pending.
    pub claimed: bool,
    /// A machine lists it this run.
    pub known: bool,
    pub seen: Option<SeenMachine>,
    /// The local daemon's store has loaded.
    pub local_loaded: bool,
    /// Every Cloud machine that could still report workspaces has loaded.
    pub cloud_settled: bool,
}

/// Swift `isDead`: true when the workspace is known gone.
pub fn is_dead(facts: &DeadFacts) -> bool {
    if facts.claimed || facts.known {
        return false;
    }
    match &facts.seen {
        // Its machine connected and loaded without it: gone. Connecting or paused: it waits.
        Some(seen) if seen.has_daemon => seen.daemon_loaded,
        // An SSH machine or server with no session this run was forgotten.
        Some(seen) if !seen.cloud => facts.cloud_settled,
        // A Cloud machine with no daemon this run is gone only if it left the account.
        Some(seen) => seen.machine_left,
        None => facts.local_loaded && facts.cloud_settled,
    }
}

// MARK: Key hand-off

/// One window in recency order, as `handOffKey` reads it.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RecentWindow {
    pub id: String,
    /// The manager has a controller for it.
    pub controlled: bool,
    /// Its window is visible.
    pub visible: bool,
}

/// The facts `membership_hand_off_key` reads.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HandOffFacts {
    pub orders_windows_in: bool,
    pub no_activate: bool,
    /// The windows that received the workspaces, in order.
    pub receivers: Vec<String>,
    /// The windows that have a controller.
    pub controlled: Vec<String>,
    /// The registry's recency, most recent first.
    pub recency: Vec<RecentWindow>,
}

/// Swift `handOffKey`: the first receiver with a controller, else the most recent visible
/// controlled window; none when the app does not order windows in or must not activate.
pub fn hand_off_key(facts: &HandOffFacts) -> Option<String> {
    if !facts.orders_windows_in || facts.no_activate {
        return None;
    }
    let controlled: HashSet<&str> = facts.controlled.iter().map(String::as_str).collect();
    facts
        .receivers
        .iter()
        .find(|id| controlled.contains(id.as_str()))
        .cloned()
        .or_else(|| facts.recency.iter().find(|w| w.controlled && w.visible).map(|w| w.id.clone()))
}

// MARK: Sync

/// A controller the manager holds.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ControllerFacts {
    pub id: String,
    /// Its window is the key window.
    pub key: bool,
}

/// The facts `membership_sync_plan` reads.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SyncFacts {
    /// Every registered window: id and whether it is open.
    pub windows: Vec<(String, bool)>,
    pub controllers: Vec<ControllerFacts>,
    /// Windows whose controller is deferred (`deferredWindows`).
    pub deferred: Vec<String>,
    /// The window states the manager holds (`states.keys`).
    pub states: Vec<String>,
    pub launch_window: Option<String>,
}

/// What `membership_sync_plan` answers: what `sync` does around its selection repair.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncPlan {
    /// Open windows that get a controller, in registry order.
    pub make: Vec<String>,
    /// Controllers that close, in controller order (never the launch window's).
    pub close: Vec<String>,
    /// The key window is among `close`: the key goes to a receiver (`hand_off_key`).
    pub closed_key: bool,
    /// Window states dropped: their window left the registry (never the launch window's).
    pub drop_states: Vec<String>,
}

/// The decisions of Swift `sync`: which windows open, which controllers close, which states go.
pub fn sync_plan(facts: &SyncFacts) -> SyncPlan {
    let open: HashMap<&str, bool> =
        facts.windows.iter().map(|(id, open)| (id.as_str(), *open)).collect();
    let controlled: HashSet<&str> = facts.controllers.iter().map(|c| c.id.as_str()).collect();
    let deferred: HashSet<&str> = facts.deferred.iter().map(String::as_str).collect();
    let launch = facts.launch_window.as_deref();
    let make = facts
        .windows
        .iter()
        .filter(|(id, open)| {
            *open && !controlled.contains(id.as_str()) && !deferred.contains(id.as_str())
        })
        .map(|(id, _)| id.clone())
        .collect();
    let closing: Vec<&ControllerFacts> = facts
        .controllers
        .iter()
        .filter(|c| Some(c.id.as_str()) != launch && open.get(c.id.as_str()) != Some(&true))
        .collect();
    let closed_key = closing.iter().any(|c| c.key);
    let drop_states = facts
        .states
        .iter()
        .filter(|id| !open.contains_key(id.as_str()) && Some(id.as_str()) != launch)
        .cloned()
        .collect();
    SyncPlan {
        make,
        close: closing.into_iter().map(|c| c.id.clone()).collect(),
        closed_key,
        drop_states,
    }
}

// MARK: Selection repair

/// The facts `membership_repair_wanted` reads for one window.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RepairFacts {
    /// What the caller asks this window to select (`preferred[window]`).
    pub preferred: Vec<String>,
    /// The workspace the window shows.
    pub shown: Option<String>,
    /// The workspaces the window shows in its profile now.
    pub visible: Vec<String>,
    /// The window's profile changed in this repair.
    pub profile_changed: bool,
    /// The workspace last shown in the window's (new) profile.
    pub remembered: Option<String>,
}

/// What `membership_repair_wanted` answers.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RepairWanted {
    /// The workspaces the repair prefers, in order.
    pub wanted: Vec<String>,
    /// The shown workspace left the window's visible list.
    pub gone: bool,
}

/// The wanted list of Swift `repairSelections`: a room change shows the workspace last shown in
/// that room; `gone` says whether a top page over the shown workspace may stay.
pub fn repair_wanted(facts: &RepairFacts) -> RepairWanted {
    let gone = facts.shown.as_ref().is_some_and(|s| !facts.visible.contains(s));
    let mut wanted = facts.preferred.clone();
    if facts.profile_changed
        && let Some(remembered) = &facts.remembered
    {
        wanted.push(remembered.clone());
    }
    RepairWanted { wanted, gone }
}

/// Whether a repair's selection keeps the window's top page: the shown workspace left and the
/// selection is not one the repair asked for (Swift `keepsPage:`).
pub fn keeps_page(wanted: &RepairWanted, selection: Option<&str>) -> bool {
    wanted.gone && !wanted.wanted.iter().any(|w| w == selection.unwrap_or(""))
}

// MARK: Profile tags

/// One workspace pin of the personal document.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PinTag {
    pub session: String,
    pub workspace: String,
    pub profile: String,
}

/// The facts `membership_profile_tags` reads for one daemon.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ProfileTagFacts {
    pub loaded: bool,
    pub pins: Vec<PinTag>,
    /// Each room's followed sessions.
    pub follows: BTreeMap<String, Vec<String>>,
    pub profiles: Vec<String>,
}

/// Swift `profileTags(of:)`: the room rules and the profile list as one string, so a profile move
/// or a new profile re-runs reconcile.
pub fn profile_tags(facts: &ProfileTagFacts) -> String {
    let pins: Vec<String> =
        facts.pins.iter().map(|p| format!("{}/{}={}", p.session, p.workspace, p.profile)).collect();
    let mut follows: Vec<String> = facts
        .follows
        .iter()
        .map(|(key, values)| {
            let mut values = values.clone();
            values.sort();
            format!("{key}>{}", values.join("+"))
        })
        .collect();
    follows.sort();
    format!(
        "{}|{}|{}|{}",
        facts.loaded,
        pins.join(","),
        follows.join(","),
        facts.profiles.join(",")
    )
}

// MARK: JSON

/// Answers one `membership_*` op, or `None` for an unknown op or a request that does not parse.
pub fn respond(operation: &str, request: &[u8]) -> Option<Value> {
    fn read<T: for<'a> Deserialize<'a>>(request: &[u8]) -> Option<T> {
        serde_json::from_slice(request).ok()
    }
    let answer = match operation {
        "membership_unopened_cloud" => {
            let facts: UnopenedFacts = read(request)?;
            let opened: HashSet<&str> = facts.opened.iter().map(String::as_str).collect();
            let agent_only: HashSet<&str> = facts.agent_only.iter().map(String::as_str).collect();
            let ids = unopened_cloud(
                &facts.machines,
                |id| opened.contains(id),
                |id| !agent_only.contains(id),
            );
            json!({ "unopened": ids })
        }
        "membership_place" => json!(place(&read(request)?)),
        "membership_hold" => json!(hold(&read(request)?)),
        "membership_is_dead" => json!({ "dead": is_dead(&read(request)?) }),
        "membership_hand_off_key" => json!({ "window": hand_off_key(&read(request)?) }),
        "membership_sync_plan" => json!(sync_plan(&read(request)?)),
        "membership_repair_wanted" => json!(repair_wanted(&read(request)?)),
        "membership_profile_tags" => json!({ "tags": profile_tags(&read(request)?) }),
        _ => return None,
    };
    Some(answer)
}
