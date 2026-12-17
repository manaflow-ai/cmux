//! A row's pending items, most urgent first (moved from Swift `WorkspaceRowBadges`,
//! `SidebarRowBadgeStyle.swift`).

use serde::{Deserialize, Serialize};

/// `StatusBlockedKind`'s raw values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BlockedKind {
    Permission,
    Question,
    Auth,
}

/// `StatusIndicatorState` on the wire, tagged by `state`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum State {
    Idle,
    Busy {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        progress: Option<f64>,
    },
    Paused {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        progress: Option<f64>,
    },
    Working {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        progress: Option<f64>,
    },
    Waiting {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        kind: Option<BlockedKind>,
    },
    Error,
    Success,
}

impl State {
    fn spins(self) -> bool {
        matches!(self, State::Working { .. } | State::Busy { .. } | State::Paused { .. })
    }
}

/// `UnreadState`: none, a dot, or a count.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "unread", rename_all = "snake_case")]
pub enum Unread {
    None,
    Dot,
    Count { count: i64 },
}

/// The badge's items, every pending item and the unread count (`WorkspaceRowBadges`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Badges {
    pub items: Vec<State>,
    pub pending: Vec<State>,
    pub unread_count: i64,
}

/// `rank`: a failure, a permission or sign-in, a question, work, done, idle.
pub fn rank(state: State) -> u8 {
    match state {
        State::Error => 0,
        State::Waiting { kind: Some(BlockedKind::Permission | BlockedKind::Auth) } => 1,
        State::Waiting { .. } => 2,
        State::Working { .. } | State::Busy { .. } | State::Paused { .. } => 3,
        State::Success => 4,
        State::Idle => 5,
    }
}

/// The row's badges for its unread state and activity.
pub fn badges(unread: Unread, activity: State, detailed: bool) -> Badges {
    let unread_count = match unread {
        Unread::None => 0,
        Unread::Dot => 1,
        Unread::Count { count } => count.max(0),
    };
    let mut items: Vec<State> =
        if matches!(activity, State::Idle | State::Success) { Vec::new() } else { vec![activity] };
    let done = if unread_count == 0 && activity == State::Success { 1 } else { unread_count };
    items.extend(std::iter::repeat_n(State::Success, usize::try_from(done).unwrap_or(0)));
    // A stable sort, as Swift's `sorted` keeps equal ranks in order here.
    items.sort_by_key(|state| rank(*state));
    let shown = if detailed { items.clone() } else { simple(&items).into_iter().collect() };
    Badges { items: shown, pending: items, unread_count }
}

/// The one state a row shows without detailed icons (`simple`).
pub fn simple(items: &[State]) -> Option<State> {
    if items.contains(&State::Error) {
        return Some(State::Error);
    }
    if items.iter().any(|s| matches!(s, State::Waiting { .. })) {
        return Some(State::Waiting { kind: None });
    }
    if items.contains(&State::Success) {
        return Some(State::Success);
    }
    items.iter().copied().find(|s| s.spins())
}

/// The badge going from `old` to `new` is its work finishing (`settles`).
pub fn settles(old: &[State], new: &[State]) -> bool {
    old.iter().any(|s| s.spins()) && !new.iter().any(|s| s.spins()) && new.contains(&State::Success)
}
