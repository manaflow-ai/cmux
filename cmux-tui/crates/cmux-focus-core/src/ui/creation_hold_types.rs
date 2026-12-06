//! Data types and explicit wait phase used by [`super::creation_hold::CreationHold`].

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// The longest a creation's reply keeps the window's keys (cmux-ad m12): 10 s.
pub const REPLY_WAIT_BOUND_NS: i64 = 10_000_000_000;

/// What a held key's action does to the focused pane's tabs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TabKey {
    Makes,
    Closes,
}

const MAKERS: [&str; 7] = [
    "newTab.default",
    "newTab.afterCurrent",
    "newTab.atStart",
    "newTab.atEnd",
    "newTab.toRight",
    "newSurface",
    "openBrowser",
];

impl TabKey {
    /// What `action` (a key binding's action id) does to the tabs; None: neither.
    pub fn of_action(action: Option<&str>) -> Option<TabKey> {
        let action = action?;
        if action == "closeTab" {
            Some(TabKey::Closes)
        } else if MAKERS.contains(&action) {
            Some(TabKey::Makes)
        } else {
            None
        }
    }
}

/// The terminal a lane's keys are for.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HeldLane {
    pub tab: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub made_surface: Option<u64>,
}

/// One held key: the app's event id, whether it is a chord, its creation and the
/// pane that had the focus at its press.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Held {
    pub event: u64,
    #[serde(default)]
    pub chord: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub creation: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pane: Option<String>,
}

/// A held key at the hold's end, in typing order.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum HeldKey {
    /// Keys of a lane whose terminal is not the focused one, typed as one run.
    Type { events: Vec<u64>, lane: HeldLane, panes: Vec<Option<String>> },
    /// An app shortcut typed for a lane whose terminal is not the focused one.
    Command { event: u64, lane: HeldLane, pane: Option<String> },
    /// A key that runs again as typed.
    Run { event: u64, lane: Option<HeldLane>, pane: Option<String> },
}

/// A key handed back to be held again (`prepend`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Earlier {
    pub event: u64,
    #[serde(default)]
    pub chord: bool,
    #[serde(default)]
    pub lane: Option<HeldLane>,
    #[serde(default)]
    pub pane: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PressLane {
    pub lane: HeldLane,
    pub person_moves: u64,
}

/// New Terminal Tab's creations of the hold (`NewTerminalKeys`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NewTerminals {
    pub tickets: BTreeSet<i64>,
    pub silent_stand_ins: BTreeSet<i64>,
    /// The tickets whose create made a terminal (the app keeps its `madeTab` read).
    pub made: BTreeSet<i64>,
    pub surfaces: BTreeMap<i64, u64>,
}

/// What the app reads live for a call.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Live {
    pub now_ns: i64,
    pub listed: BTreeMap<i64, String>,
    pub kinds: BTreeMap<u64, TabKey>,
}

impl NewTerminals {
    pub fn phase_label(&self) -> &'static str {
        if !self.made.is_empty() {
            "made"
        } else if !self.tickets.is_empty() {
            "pending"
        } else {
            "idle"
        }
    }

    pub(super) fn remove_ticket(&mut self, ticket: i64) {
        self.tickets.remove(&ticket);
        self.silent_stand_ins.remove(&ticket);
        self.made.remove(&ticket);
        self.surfaces.remove(&ticket);
    }

    pub(super) fn ticket(&self, newest: i64, own: Option<i64>) -> Option<i64> {
        (self.tickets.contains(&newest) && own.unwrap_or(0) <= newest).then_some(newest)
    }

    pub(super) fn resolve(
        &mut self,
        ticket: i64,
        landed: bool,
        made_tab: bool,
        made_surface: Option<u64>,
    ) -> bool {
        if !self.tickets.contains(&ticket) {
            return false;
        }
        if !landed {
            self.remove_ticket(ticket);
            return true;
        }
        if made_tab {
            self.made.insert(ticket);
        } else {
            self.made.remove(&ticket);
        }
        set(&mut self.surfaces, ticket, made_surface);
        false
    }

    pub(super) fn tab<'a>(&self, ticket: i64, live: &'a Live) -> Option<&'a String> {
        if self.made.contains(&ticket) { live.listed.get(&ticket) } else { None }
    }

    pub(super) fn lost(&self, ticket: i64, live: &Live) -> bool {
        self.made.contains(&ticket) && !live.listed.contains_key(&ticket)
    }

    pub(super) fn waits_for_tab(&self, ticket: i64, stand_in: bool, live: &Live) -> bool {
        (!stand_in || self.silent_stand_ins.contains(&ticket)) && self.lost(ticket, live)
    }
}

pub(super) fn set<K: Ord, V>(map: &mut BTreeMap<K, V>, key: K, value: Option<V>) {
    match value {
        Some(value) => {
            map.insert(key, value);
        }
        None => {
            map.remove(&key);
        }
    }
}

/// Explicit awaited-target phase coupling a tab id with whether the hold waits
/// for a non-terminal page or a terminal surface.
///
/// [`super::creation_hold::CreationHold::set_awaited`] is the sole writer to the wire/FFI-compatible
/// `awaited_tab` and `awaits_page` fields so switching from a page wait to a
/// terminal wait can never leave `awaits_page` stuck `true`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Awaited {
    #[default]
    None,
    Terminal(String),
    Page(String),
}

impl Awaited {
    pub fn from_parts(tab: Option<String>, awaits_page: bool) -> Self {
        match (tab, awaits_page) {
            (None, _) => Self::None,
            (Some(tab), true) => Self::Page(tab),
            (Some(tab), false) => Self::Terminal(tab),
        }
    }

    pub fn phase_label(&self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Terminal(_) => "terminal",
            Self::Page(_) => "page",
        }
    }

    pub fn is_page(&self) -> bool {
        match self {
            Self::Page(_) => true,
            Self::None | Self::Terminal(_) => false,
        }
    }

    pub fn tab(&self) -> Option<&str> {
        match self {
            Self::None => None,
            Self::Terminal(tab) | Self::Page(tab) => Some(tab.as_str()),
        }
    }
}

/// Held keys dropped, for the app's log.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Dropped {
    pub count: usize,
    pub why: String,
}

/// What `open` asks the app to arm: the reply bound of creation `opened`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplyBound {
    pub opened: i64,
    pub bound_ns: i64,
}

/// What a new creation opened.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Opened {
    pub ticket: i64,
    pub arm: ReplyBound,
}

/// `open`'s arguments.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Open {
    pub generation: u64,
    pub early_tab: Option<String>,
    pub tab: Option<String>,
    pub machine: Option<String>,
    pub new_workspace: bool,
    pub new_terminal: bool,
    #[serde(default = "yes")]
    pub stand_in_sends: bool,
    #[serde(default = "yes")]
    pub types_into_tab: bool,
    pub press_terminal: Option<HeldLane>,
    pub person_moves: u64,
    pub at_ns: Option<i64>,
}

fn yes() -> bool {
    true
}

impl Open {
    pub fn generation(generation: u64) -> Self {
        Open { generation, stand_in_sends: true, types_into_tab: true, ..Open::default() }
    }
}
