//! The sidebar's small timing and listing rules, moved from Swift (`CmuxNextSidebar/Logic`):
//!
//! - [`join_pass`] and [`join_claim`] (`GroupJoinHold.swift`): a new workspace that joins a named group
//!   lists once, in that group, never loose for a frame.
//! - [`travel`], [`travel_within`], [`shortest_run`] and [`open_frame`] (`SidebarInsertMotion.swift`):
//!   how far the rows below a new row travel, and where the new row opens.
//! - [`heals_on_its_own`], [`is_on_its_way`] and [`label_plan`] (`SidebarPlaceholderGrace.swift`): which
//!   machine headers keep quiet about a link that redials on its own.
//! - [`seed_merge`] and [`seed_ready`] (`SidebarSeed.swift`): what a window's sidebar shows while its
//!   machines are still loading (saved rows, placeholder bars, saved sections kept in place).
//! - [`lead_capture`] and [`lead_shown`] (`SidebarView+LaunchLayout.swift`): the document's blocks above
//!   the list's rows (Home's `sec_top`) in a relaunch's first layout, before the document is back.
//! - [`needs_you`] and [`needs_you_refresh`] (`SidebarNeedsYou.swift`): the session tree's needs-you tray.
//! - [`Folds`] (`SidebarRowEdits.swift`): pending group folds held over the live rows until their echo.
//!
//! Swift keeps the timers, tasks, observation and views; each answer here is plain data it acts on.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

// MARK: group join hold

/// One held workspace: the group name it joins, and whether its join was sent.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct JoinEntry {
    pub group: String,
    #[serde(default)]
    pub joined: bool,
}

/// The held workspaces by id.
pub type Held = BTreeMap<String, JoinEntry>;

/// One top-level node of a section, as the join pass reads it.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum JoinNode {
    Workspace { id: String },
    Group { members: Vec<String> },
    Item,
}

/// A join to send now: workspace `id` into group `group`.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct Due {
    pub id: String,
    pub group: String,
}

/// Whether the caller should send `id`'s join now: true once per held workspace (and for one not held,
/// which joins as before); false when its join was sent already.
pub fn join_claim(held: &mut Held, id: &str) -> bool {
    let Some(entry) = held.get_mut(id) else { return true };
    if entry.joined {
        return false;
    }
    entry.joined = true;
    true
}

/// One pass over the nodes of every section, in order: the held workspaces to leave out of it, and the
/// joins due in it. A held workspace listed in a group is released (its row draws there from its first
/// frame). One listed loose whose join is not sent yet is left out and its join is due. One listed loose
/// after its join was sent stays out while `catching_up` (the document applied a change it does not show
/// yet); otherwise the move did not take, and it is released to show where it lists.
pub fn join_pass(
    held: &mut Held,
    nodes: &[JoinNode],
    catching_up: bool,
) -> (Vec<String>, Vec<Due>) {
    let mut hidden: Vec<String> = Vec::new();
    let mut due: Vec<Due> = Vec::new();
    if held.is_empty() {
        return (hidden, due);
    }
    for node in nodes {
        match node {
            JoinNode::Workspace { id } => {
                let Some(entry) = held.get(id) else { continue };
                if !entry.joined {
                    if !hidden.contains(id) {
                        hidden.push(id.clone());
                    }
                    due.push(Due { id: id.clone(), group: entry.group.clone() });
                } else if catching_up {
                    if !hidden.contains(id) {
                        hidden.push(id.clone());
                    }
                } else {
                    held.remove(id);
                }
            }
            JoinNode::Group { members } => {
                for member in members {
                    held.remove(member);
                }
            }
            JoinNode::Item => {}
        }
    }
    (hidden, due)
}

// MARK: insert motion

/// How the rows below a new workspace row make room for it (`sidebar.insertMotion`).
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum InsertMotion {
    Nudge,
    Quick,
    Snap,
    Spring,
}

/// A rectangle in the list's coordinates (y down).
#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    fn max_y(&self) -> f64 {
        self.y + self.height
    }
}

/// The farthest an edge of a row travels: None is its whole distance, 0 is none.
pub fn travel(motion: InsertMotion, nudge: f64) -> Option<f64> {
    match motion {
        InsertMotion::Nudge => Some(nudge.max(0.0)),
        InsertMotion::Snap => Some(0.0),
        InsertMotion::Quick | InsertMotion::Spring => None,
    }
}

/// `travel` no farther than `run_height`, the height of the shortest run of new rows: a row below then
/// never starts above the new rows' top.
pub fn travel_within(travel: Option<f64>, run_height: f64) -> Option<f64> {
    travel.map(|value| value.min(run_height.max(0.0)))
}

/// One new row: the top of its run of new rows and its own bottom (None: not laid out).
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq)]
pub struct RunRow {
    pub top: f64,
    #[serde(default)]
    pub bottom: Option<f64>,
}

/// The height of the shortest run of new rows; None when there is none (infinite).
pub fn shortest_run(rows: &[RunRow]) -> Option<f64> {
    // Keyed by the run's top, bit for bit, as Swift's `[CGFloat: CGFloat]` is.
    let mut bottoms: BTreeMap<u64, (f64, f64)> = BTreeMap::new();
    for row in rows {
        let Some(bottom) = row.bottom else { continue };
        let entry = bottoms.entry(row.top.to_bits()).or_insert((row.top, row.top));
        entry.1 = entry.1.max(bottom);
    }
    bottoms.values().map(|(top, bottom)| bottom - top).reduce(f64::min)
}

/// Where a new row starts. `opening` is where it would open from: zero height at the top of its run of
/// new rows, or whole under a header that unfolds it. Nudge opens the run to its height less the nudge;
/// snap starts at the slot; a row under an unfolding header keeps its start.
pub fn open_frame(motion: InsertMotion, opening: Rect, target: Rect, nudge: f64) -> Rect {
    match motion {
        InsertMotion::Snap => target,
        InsertMotion::Nudge if opening.height == 0.0 && opening.y <= target.y => {
            let run_top = opening.y;
            let nudge = nudge.max(0.0);
            let top = run_top.max(target.y - nudge);
            let bottom = run_top.max(target.max_y() - nudge);
            Rect { x: target.x, y: top, width: target.width, height: bottom - top }
        }
        _ => opening,
    }
}

// MARK: connection labels (placeholder grace)

/// A link coming up or redialing: never said, at any age.
pub fn is_on_its_way(status: &str) -> bool {
    matches!(status, "connecting" | "reconnecting")
}

/// A link state that ends without anyone acting: coming up, redialing, out of reach until the network
/// answers, or (with `quiet_resume`, the Quiet Connections experiment) a Cloud machine resuming.
pub fn heals_on_its_own(status: &str, quiet_resume: bool) -> bool {
    match status {
        "connecting" | "reconnecting" | "unreachable" | "offline" => true,
        "resuming" => quiet_resume,
        _ => false,
    }
}

/// What the label hold does with one section.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LabelVerdict {
    /// Not a machine's section: shown as it is.
    Keep,
    /// A state someone must act on: shown at once, and its wait starts again next time.
    Reset,
    /// Coming up or redialing: its label is held for good.
    Hold,
    /// Out of reach: held unless its wait has ended (the grace's `allows`, which starts the wait).
    HoldUnlessAllowed,
}

/// Per section (its machine's status, None when it has no machine), what the label hold does.
pub fn label_plan(statuses: &[Option<String>], quiet_resume: bool) -> Vec<LabelVerdict> {
    statuses
        .iter()
        .map(|status| match status.as_deref() {
            None => LabelVerdict::Keep,
            Some(status) if !heals_on_its_own(status, quiet_resume) => LabelVerdict::Reset,
            Some(status) if is_on_its_way(status) => LabelVerdict::Hold,
            Some(_) => LabelVerdict::HoldUnlessAllowed,
        })
        .collect()
}

// MARK: seed

/// A live section's machine, as the seed reads it.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct SeedMachine {
    pub id: String,
    /// This Mac (`kind == .local`).
    #[serde(default)]
    pub local: bool,
    pub status: String,
    /// The status needs someone to act (`Status.needsAttention`).
    #[serde(default)]
    pub needs_attention: bool,
}

/// One live section, as the seed reads it.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct SeedSection {
    pub id: String,
    #[serde(default)]
    pub machine: Option<SeedMachine>,
    /// It lists at least one workspace.
    #[serde(default)]
    pub has_workspaces: bool,
}

/// The seed's state between merges.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct SeedState {
    /// The saved sections still held, in their saved order.
    #[serde(default)]
    pub saved: Vec<String>,
    #[serde(default)]
    pub settled: bool,
    #[serde(default)]
    pub suppressed: BTreeSet<String>,
    /// The saved sections in their order at the launch's first merge, kept while `saved` spends them: a saved
    /// section the live sidebar does not list yet goes back after the nearest one above it that is shown, so a
    /// pinned or Cloud section never jumps across a band when the section above it goes live (Leo, 2026-12-09:
    /// "there's also a decent amount of layout shift on the sidebar when it comes back"). Empty: nothing was
    /// saved (a fresh profile), the only launch that shows placeholder bars.
    #[serde(default)]
    pub launch_order: Vec<String>,
}

/// How one live section is filled.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Fill {
    /// As it is live.
    Live,
    /// With its saved section's rows.
    Saved,
    /// With placeholder bars when the grace allows it now (`allows` starts its wait); else as it is.
    PlaceholdersIfAllowed,
}

/// What one live section's merge does, in order: grace resets first, then the fill.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct SeedStep {
    pub reset_grace: bool,
    pub fill: Fill,
}

/// One entry of the merged list.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SeedEntry {
    /// Live section `index`, filled as its step says.
    Live(usize),
    /// A saved section the live sidebar does not list yet (kept in place while launching).
    Saved(String),
}

/// A merge's plan.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct SeedPlan {
    pub state: SeedState,
    /// The launch settled in this merge: cancel every pending grace wait first (`grace.keep([])`).
    pub settle_now: bool,
    pub steps: Vec<SeedStep>,
    pub order: Vec<SeedEntry>,
    /// Not launching: the grace forgets every section not listed (`grace.keep(listed)`).
    pub keep_listed: bool,
}

/// The local machine (and the pinned area, which holds its rows) loads until the launch ends; another
/// machine while it connects.
pub fn seed_is_loading(section: &SeedSection, launching: bool) -> bool {
    match &section.machine {
        None => launching,
        Some(machine) if machine.local => launching,
        Some(machine) => machine.status == "connecting",
    }
}

/// `live` with loading sections filled in (see `SidebarSeed.merge`).
pub fn seed_merge(
    mut state: SeedState,
    live: &[SeedSection],
    launching: bool,
    failed: &BTreeSet<String>,
    unloaded: &BTreeSet<String>,
) -> SeedPlan {
    let mut settle_now = false;
    if state.launch_order.is_empty() && !state.settled {
        state.launch_order = state.saved.clone();
    }
    if !launching && !state.settled {
        state.settled = true;
        settle_now = true;
    }
    let mut steps = Vec::with_capacity(live.len());
    let mut order = Vec::with_capacity(live.len());
    for (index, section) in live.iter().enumerate() {
        let machine_failed = section
            .machine
            .as_ref()
            .is_some_and(|machine| failed.contains(&machine.id) || machine.needs_attention);
        let loading = seed_is_loading(section, launching)
            || (!machine_failed
                && section.machine.as_ref().is_some_and(|machine| unloaded.contains(&machine.id)));
        let mut reset_grace = false;
        if machine_failed {
            state.suppressed.insert(section.id.clone());
            reset_grace = true;
        }
        if !loading {
            state.saved.retain(|id| id != &section.id);
            reset_grace = true;
        }
        let mut fill = Fill::Live;
        if loading && !section.has_workspaces {
            if state.saved.contains(&section.id) {
                fill = Fill::Saved;
            } else if let Some(machine) = &section.machine
                && !machine.local
                && launching
                && !state.settled
                && !machine_failed
                && !state.suppressed.contains(&section.id)
                // A relaunch draws what was saved: a section saved with nothing gets no bars, which would push
                // the rows below down and then give way to its live rows (two shifts for one section).
                && state.launch_order.is_empty()
            {
                fill = Fill::PlaceholdersIfAllowed;
            }
        }
        steps.push(SeedStep { reset_grace, fill });
        order.push(SeedEntry::Live(index));
    }
    let listed: BTreeSet<&str> = live.iter().map(|section| section.id.as_str()).collect();
    if launching {
        let unlisted = |id: &String| state.saved.contains(id) && !listed.contains(id.as_str());
        // In the launch's saved order, each after the nearest section above it that is shown.
        for (at_launch, saved) in state.launch_order.iter().enumerate() {
            if !unlisted(saved) {
                continue;
            }
            let after = state.launch_order[..at_launch].iter().rev().find_map(|above| {
                order.iter().position(|entry| seed_entry_id(entry, live) == above.as_str())
            });
            order.insert(after.map_or(0, |at| at + 1), SeedEntry::Saved(saved.clone()));
        }
        // A saved section the launch did not see (a state from before `launch_order`): its saved index.
        for (index, saved) in state.saved.iter().enumerate() {
            if unlisted(saved) && !state.launch_order.contains(saved) {
                order.insert(index.min(order.len()), SeedEntry::Saved(saved.clone()));
            }
        }
    } else {
        state.saved.retain(|id| listed.contains(id.as_str()));
    }
    SeedPlan { state, settle_now, steps, order, keep_listed: !launching }
}

/// The section id of a merged entry.
fn seed_entry_id<'a>(entry: &'a SeedEntry, live: &'a [SeedSection]) -> &'a str {
    match entry {
        SeedEntry::Live(index) => live[*index].id.as_str(),
        SeedEntry::Saved(id) => id.as_str(),
    }
}

/// Whether a launch shows the sidebar now: not launching, no saved rows stand in, or the shown list has
/// a real (non-placeholder) row.
pub fn seed_ready(launching: bool, saved_has_rows: bool, shown_has_real_rows: bool) -> bool {
    !launching || !saved_has_rows || shown_has_real_rows
}

// MARK: launch lead

/// The most rows a lead is read from: blocks above the list's first row are a handful at most.
pub const LEAD_ROWS: usize = 16;

/// One drawn list row, as the lead reads it (`kind` is the row key's kind: `block`, `workspace`, ...).
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct LeadRow {
    pub kind: String,
    #[serde(default)]
    pub id: String,
    pub y: f64,
    pub height: f64,
}

/// A document block drawn above the list's first row, where it drew.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct LeadBlock {
    pub id: String,
    pub y: f64,
    pub height: f64,
}

/// The document's blocks above the list's rows at the quit (Home's `sec_top`, the pins under it) and where the
/// first row below them started. A relaunch draws the saved rows before the document is back; without the lead
/// its blocks arrived a moment later above the first row and pushed every row down by their height (the
/// relaunch bench: `insert block("sec_top")`, then each workspace row 32 pt lower, in every window). With it the
/// first layout already holds their place, so the document's blocks take it and no row moves (Leo, 2026-12-09:
/// "there's also a decent amount of layout shift on the sidebar when it comes back").
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Lead {
    pub blocks: Vec<LeadBlock>,
    /// Where the list's first row below the blocks starts.
    pub rows_start: f64,
}

/// The lead of a drawn list (rows top first): its block rows before its first other row. None when the list
/// starts with a row (nothing to hold), or a block has a frame no layout gives (not finite, not positive height,
/// above the list's top, or out of order).
pub fn lead_capture(rows: &[LeadRow]) -> Option<Lead> {
    let mut blocks = Vec::new();
    let mut rows_start = None;
    let mut bottom = 0.0_f64;
    for row in rows.iter().take(LEAD_ROWS) {
        if row.kind != "block" {
            rows_start = Some(row.y);
            break;
        }
        let sane =
            row.y.is_finite() && row.height.is_finite() && row.height > 0.0 && row.y >= bottom;
        if !sane || row.id.is_empty() {
            return None;
        }
        bottom = row.y + row.height;
        blocks.push(LeadBlock { id: row.id.clone(), y: row.y, height: row.height });
    }
    if blocks.is_empty() {
        return None;
    }
    let rows_start = rows_start.unwrap_or(bottom);
    if !rows_start.is_finite() || rows_start < bottom {
        return None;
    }
    Some(Lead { blocks, rows_start })
}

/// What one layout does with a saved lead.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct LeadVerdict {
    /// The lead this layout draws (its blocks' places, empty until the document fills them).
    pub shown: Option<Lead>,
    /// The lead is done with: forget it (the document's blocks drew, or the launch ended without the document).
    pub spent: bool,
}

/// Whether this layout draws the saved `lead`: while the document's blocks are not drawn yet and the document
/// is awaited (the saved sidebar drew it) or back but its blocks not given to the list. The layout that gets the
/// blocks drops the lead: the blocks take the lead's keys and places, so it moves nothing.
pub fn lead_shown(
    lead: Option<Lead>,
    awaits_document: bool,
    has_document: bool,
    has_blocks: bool,
) -> LeadVerdict {
    let Some(lead) = lead else { return LeadVerdict { shown: None, spent: true } };
    if has_blocks || !(awaits_document || has_document) {
        return LeadVerdict { shown: None, spent: true };
    }
    LeadVerdict { shown: Some(lead), spent: false }
}

// MARK: needs you

/// A row's agent state (`SidebarAgentState`).
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum AgentState {
    Idle,
    FinishedUnread,
    Running,
    Failed,
    Blocked,
}

/// One row the tray visits, in the order the tree draws it with every fold open.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct TrayRow {
    pub id: String,
    pub state: AgentState,
    #[serde(default)]
    pub placeholder: bool,
}

/// Why an item is in the tray.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    Waiting,
    Failed,
}

/// One tray item: the visited row it is (index into the rows sent), why, and the titles of the sessions
/// that started it, top first.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct TrayItem {
    pub row: usize,
    pub reason: Reason,
    pub path: Vec<String>,
}

/// The tray.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct Tray {
    pub items: Vec<TrayItem>,
    pub unread: usize,
    /// The first finished-unread row in drawn order (index into the rows sent).
    pub first_unread: Option<usize>,
}

/// The tray over `rows` (drawn order), with `titles` (each workspace's title, first listing wins) and
/// `parents` (the session tree's parent of each workspace).
pub fn needs_you(
    rows: &[TrayRow],
    titles: &BTreeMap<String, String>,
    parents: &BTreeMap<String, String>,
) -> Tray {
    let mut tray = Tray::default();
    let mut seen: BTreeSet<&str> = BTreeSet::new();
    for (index, row) in rows.iter().enumerate() {
        if row.placeholder || !seen.insert(row.id.as_str()) {
            continue;
        }
        let reason = match row.state {
            AgentState::Blocked => Reason::Waiting,
            AgentState::Failed => Reason::Failed,
            AgentState::FinishedUnread => {
                tray.unread += 1;
                tray.first_unread.get_or_insert(index);
                continue;
            }
            AgentState::Running | AgentState::Idle => continue,
        };
        tray.items.push(TrayItem { row: index, reason, path: path(&row.id, titles, parents) });
    }
    tray
}

fn path(
    id: &str,
    titles: &BTreeMap<String, String>,
    parents: &BTreeMap<String, String>,
) -> Vec<String> {
    let mut path = Vec::new();
    let mut seen: BTreeSet<&str> = BTreeSet::from([id]);
    let mut current = id;
    while let Some(parent) = parents.get(current)
        && let Some(title) = titles.get(parent)
        && seen.insert(parent.as_str())
    {
        path.insert(0, title.clone());
        current = parent;
    }
    path
}

/// One side of a row patch, as the tray reads it.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct PatchSide {
    pub unread: bool,
    pub state: AgentState,
    #[serde(default)]
    pub title: String,
    /// What a hook said the row waits for, when it said.
    #[serde(default)]
    pub kind: Option<String>,
}

/// One row patch.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct Patch {
    pub before: PatchSide,
    pub after: PatchSide,
}

/// Whether a row patch can change the tray's blocked, failed or finished-unread projection.
pub fn needs_you_refresh(changes: &[Patch]) -> bool {
    fn tray_state(state: AgentState) -> Option<AgentState> {
        match state {
            AgentState::Blocked | AgentState::Failed | AgentState::FinishedUnread => Some(state),
            AgentState::Running | AgentState::Idle => None,
        }
    }
    changes.iter().any(|change| {
        // The unread mark can arrive before a lane settles from running to idle.
        if change.before.unread != change.after.unread {
            return true;
        }
        let before = tray_state(change.before.state);
        let after = tray_state(change.after.state);
        if before != after {
            return true;
        }
        // An ancestor's title appears in a blocked child's path, even while that ancestor is idle.
        if after.is_none() {
            return change.before.title != change.after.title;
        }
        change.before.title != change.after.title || change.before.kind != change.after.kind
    })
}

// MARK: pending folds (row edits)

/// One pending fold.
#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct Fold {
    pub collapsed: bool,
    pub serial: u64,
    /// A document fold: it leaves once the live rows show it.
    #[serde(default)]
    pub until_shown: bool,
}

/// A window's pending group folds, held over the live rows until their owner has them.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct Folds {
    #[serde(default)]
    pub folds: BTreeMap<String, Fold>,
    #[serde(default)]
    pub serial: u64,
}

/// A fold the caller writes into its model (`setGroupCollapsed`), and whether it is a confirmed one
/// (`confirmedFold`, the live fold cache).
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct FoldWrite {
    pub group: String,
    pub collapsed: bool,
    pub set_model: bool,
    pub confirmed: bool,
}

impl Folds {
    /// Shows a fold now; returns its serial, which settles only this fold (a later click's is never
    /// settled by this one).
    pub fn fold(&mut self, group: &str, collapsed: bool, until_shown: bool) -> u64 {
        self.serial += 1;
        self.folds.insert(group.to_owned(), Fold { collapsed, serial: self.serial, until_shown });
        self.serial
    }

    /// Settles the fold of `serial`, if it is still `group`'s.
    pub fn settle(&mut self, group: &str, serial: u64) {
        if self.folds.get(group).is_some_and(|fold| fold.serial == serial) {
            self.folds.remove(group);
        }
    }

    /// Whether `group` still shows a pending fold to `collapsed`.
    pub fn holds(&self, group: &str, collapsed: bool) -> bool {
        self.folds.get(group).is_some_and(|fold| fold.collapsed == collapsed)
    }

    /// Drops a refused fold; true when there was one (the caller redraws).
    pub fn drop_fold(&mut self, group: &str) -> bool {
        self.folds.remove(group).is_some()
    }

    /// Over the composed rows (`shown`: each pending fold's group found there, with its shown fold): the
    /// groups to draw folded otherwise. A document fold the rows show already leaves.
    pub fn apply(&mut self, shown: &BTreeMap<String, bool>) -> Vec<(String, bool)> {
        let mut writes = Vec::new();
        let mut done = Vec::new();
        for (group, fold) in &self.folds {
            let Some(&shown) = shown.get(group) else { continue };
            if shown == fold.collapsed {
                if fold.until_shown {
                    done.push(group.clone());
                }
                continue;
            }
            writes.push((group.clone(), fold.collapsed));
        }
        for group in done {
            self.folds.remove(&group);
        }
        writes
    }

    /// The document's fold-only batch (`lastFolds`): what the caller writes. A held click's look is
    /// never replaced by an earlier echo; a document fold whose echo matches leaves and is confirmed.
    pub fn echo(&mut self, last: &[(String, bool)]) -> Vec<FoldWrite> {
        let mut writes = Vec::new();
        for (group, collapsed) in last {
            if let Some(held) = self.folds.get(group) {
                if held.until_shown && held.collapsed == *collapsed {
                    self.folds.remove(group);
                    writes.push(FoldWrite {
                        group: group.clone(),
                        collapsed: *collapsed,
                        set_model: false,
                        confirmed: true,
                    });
                }
                continue;
            }
            writes.push(FoldWrite {
                group: group.clone(),
                collapsed: *collapsed,
                set_model: true,
                confirmed: true,
            });
        }
        writes
    }
}

// MARK: JSON channel

/// One request of the `sidebar_rules` op, by `rule`.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "rule", rename_all = "snake_case")]
pub enum Request {
    JoinPass {
        #[serde(default)]
        held: Held,
        nodes: Vec<JoinNode>,
        #[serde(default)]
        catching_up: bool,
    },
    JoinClaim {
        #[serde(default)]
        held: Held,
        id: String,
    },
    InsertTravel {
        motion: InsertMotion,
        nudge: f64,
        /// The new rows, by the top of their run (None: no run bounds the travel).
        #[serde(default)]
        runs: Option<Vec<RunRow>>,
    },
    /// `travel_within`; a missing `run_height` is an infinite one.
    TravelWithin {
        #[serde(default)]
        travel: Option<f64>,
        #[serde(default)]
        run_height: Option<f64>,
    },
    ShortestRun {
        rows: Vec<RunRow>,
    },
    OpenFrame {
        motion: InsertMotion,
        opening: Rect,
        target: Rect,
        nudge: f64,
    },
    LinkStatus {
        status: String,
        #[serde(default)]
        quiet_resume: bool,
    },
    LabelPlan {
        statuses: Vec<Option<String>>,
        #[serde(default)]
        quiet_resume: bool,
    },
    LeadCapture {
        rows: Vec<LeadRow>,
    },
    LeadShown {
        #[serde(default)]
        lead: Option<Lead>,
        #[serde(default)]
        awaits_document: bool,
        #[serde(default)]
        has_document: bool,
        #[serde(default)]
        has_blocks: bool,
    },
    SeedMerge {
        #[serde(default)]
        state: SeedState,
        live: Vec<SeedSection>,
        launching: bool,
        #[serde(default)]
        failed: BTreeSet<String>,
        #[serde(default)]
        unloaded: BTreeSet<String>,
    },
    SeedLoading {
        section: SeedSection,
        launching: bool,
    },
    SeedReady {
        launching: bool,
        saved_has_rows: bool,
        shown_has_real_rows: bool,
    },
    NeedsYou {
        rows: Vec<TrayRow>,
        #[serde(default)]
        titles: BTreeMap<String, String>,
        #[serde(default)]
        parents: BTreeMap<String, String>,
    },
    NeedsYouRefresh {
        changes: Vec<Patch>,
    },
    FoldAdd {
        #[serde(default)]
        folds: Folds,
        group: String,
        collapsed: bool,
        #[serde(default)]
        until_shown: bool,
    },
    FoldSettle {
        #[serde(default)]
        folds: Folds,
        group: String,
        serial: u64,
    },
    FoldHolds {
        #[serde(default)]
        folds: Folds,
        group: String,
        collapsed: bool,
    },
    FoldDrop {
        #[serde(default)]
        folds: Folds,
        group: String,
    },
    FoldApply {
        #[serde(default)]
        folds: Folds,
        shown: BTreeMap<String, bool>,
    },
    FoldEcho {
        #[serde(default)]
        folds: Folds,
        last: Vec<(String, bool)>,
    },
}

/// The answer to one request.
pub fn respond(request: Request) -> Value {
    match request {
        Request::JoinPass { mut held, nodes, catching_up } => {
            let (hidden, due) = join_pass(&mut held, &nodes, catching_up);
            json!({ "held": held, "hidden": hidden, "due": due })
        }
        Request::JoinClaim { mut held, id } => {
            let claimed = join_claim(&mut held, &id);
            json!({ "held": held, "claimed": claimed })
        }
        Request::InsertTravel { motion, nudge, runs } => {
            let travel = travel(motion, nudge);
            let travel = match runs {
                Some(runs) => match shortest_run(&runs) {
                    Some(height) => travel_within(travel, height),
                    None => travel,
                },
                None => travel,
            };
            json!({ "travel": travel })
        }
        Request::TravelWithin { travel, run_height } => {
            let travel = match run_height {
                Some(height) => travel_within(travel, height),
                None => travel,
            };
            json!({ "travel": travel })
        }
        Request::ShortestRun { rows } => json!({ "height": shortest_run(&rows) }),
        Request::OpenFrame { motion, opening, target, nudge } => {
            json!({ "frame": open_frame(motion, opening, target, nudge) })
        }
        Request::LinkStatus { status, quiet_resume } => json!({
            "on_its_way": is_on_its_way(&status),
            "heals": heals_on_its_own(&status, quiet_resume),
        }),
        Request::LabelPlan { statuses, quiet_resume } => {
            json!({ "verdicts": label_plan(&statuses, quiet_resume) })
        }
        Request::LeadCapture { rows } => json!({ "lead": lead_capture(&rows) }),
        Request::LeadShown { lead, awaits_document, has_document, has_blocks } => {
            json!(lead_shown(lead, awaits_document, has_document, has_blocks))
        }
        Request::SeedMerge { state, live, launching, failed, unloaded } => {
            json!(seed_merge(state, &live, launching, &failed, &unloaded))
        }
        Request::SeedLoading { section, launching } => {
            json!({ "loading": seed_is_loading(&section, launching) })
        }
        Request::SeedReady { launching, saved_has_rows, shown_has_real_rows } => {
            json!({ "ready": seed_ready(launching, saved_has_rows, shown_has_real_rows) })
        }
        Request::NeedsYou { rows, titles, parents } => json!(needs_you(&rows, &titles, &parents)),
        Request::NeedsYouRefresh { changes } => json!({ "refresh": needs_you_refresh(&changes) }),
        Request::FoldAdd { mut folds, group, collapsed, until_shown } => {
            let serial = folds.fold(&group, collapsed, until_shown);
            json!({ "folds": folds, "serial": serial })
        }
        Request::FoldSettle { mut folds, group, serial } => {
            folds.settle(&group, serial);
            json!({ "folds": folds })
        }
        Request::FoldHolds { folds, group, collapsed } => {
            json!({ "holds": folds.holds(&group, collapsed) })
        }
        Request::FoldDrop { mut folds, group } => {
            let dropped = folds.drop_fold(&group);
            json!({ "folds": folds, "dropped": dropped })
        }
        Request::FoldApply { mut folds, shown } => {
            let writes = folds.apply(&shown);
            json!({ "folds": folds, "writes": writes })
        }
        Request::FoldEcho { mut folds, last } => {
            let writes = folds.echo(&last);
            json!({ "folds": folds, "writes": writes })
        }
    }
}

#[cfg(test)]
#[path = "sidebar_rules_tests.rs"]
mod tests;
