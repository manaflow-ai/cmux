//! A workspace row's content rules, moved from Swift (`CmuxNextSidebar/Logic`): its name
//! ([`title`], `SidebarRowTitle.swift`), its badge ([`badges`], `SidebarRowBadgeStyle.swift`),
//! its lines ([`row`], `WorkspaceRowContent.swift`) and the profile bar ([`profile_bar`],
//! `ProfileBarLogic.swift`). One JSON op, `sidebar_row_content`, tagged by `op`; Swift keeps
//! the views, the localized words and the date formatters.

pub mod badges;
pub mod profile_bar;
pub mod row;
pub mod title;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use badges::{State, Unread};
use profile_bar::{Phase, Rect, StripRequest, Swipe};

fn yes() -> bool {
    true
}

fn swipe_threshold() -> f64 {
    60.0
}

/// One `sidebar_row_content` call.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Request {
    RowTitle(title::TitleRequest),
    Badges {
        #[serde(flatten)]
        unread: Unread,
        activity: State,
        #[serde(default = "yes")]
        detailed: bool,
    },
    Simple {
        items: Vec<State>,
    },
    Settles {
        old: Vec<State>,
        new: Vec<State>,
    },
    Row(row::RowRequest),
    Expanded(row::ExpandedRequest),
    Layout(row::LayoutRequest),
    Detail {
        #[serde(default)]
        detail: Option<String>,
        title: String,
    },
    SameTitle {
        a: String,
        b: String,
    },
    RowChip {
        #[serde(default)]
        state: Option<String>,
    },
    DescriptionLine {
        #[serde(default)]
        description: Option<String>,
    },
    Step {
        #[serde(default)]
        current: Option<usize>,
        delta: i64,
        count: usize,
    },
    Strip(StripRequest),
    ChipRect {
        slot: Rect,
        inset: f64,
    },
    DropPosition {
        from: i64,
        x: f64,
        centers: Vec<f64>,
    },
    MoveInsertion {
        from: i64,
        to: i64,
        count: i64,
        #[serde(default)]
        allows_stay: bool,
    },
    FinalIndex {
        from: i64,
        index: i64,
        count: i64,
    },
    Swipe {
        #[serde(default)]
        swipe: Swipe,
        dx: f64,
        dy: f64,
        phase: Phase,
        #[serde(default = "swipe_threshold")]
        threshold: f64,
    },
}

/// The op's answer.
pub fn respond(request: Request) -> Value {
    match request {
        Request::RowTitle(r) => {
            let shown = title::row_title(&r);
            let spoken = title::spoken_row_title(&r.title, &shown);
            json!({ "title": shown, "spoken": spoken })
        }
        Request::Badges { unread, activity, detailed } => {
            json!(badges::badges(unread, activity, detailed))
        }
        Request::Simple { items } => json!({ "state": badges::simple(&items) }),
        Request::Settles { old, new } => json!({ "settles": badges::settles(&old, &new) }),
        Request::Row(r) => json!(row::row(&r)),
        Request::Expanded(r) => json!(row::expanded(&r)),
        Request::Layout(r) => json!(row::layout(&r)),
        Request::Detail { detail, title } => {
            json!({ "detail": row::non_redundant_detail(detail.as_deref(), &title) })
        }
        Request::SameTitle { a, b } => json!({ "same": row::same_title(&a, &b) }),
        Request::RowChip { state } => json!({ "state": row::row_chip(state.as_deref()) }),
        Request::DescriptionLine { description } => {
            json!({ "line": row::description_line(description.as_deref()) })
        }
        Request::Step { current, delta, count } => {
            json!({ "index": profile_bar::step(current, delta, count) })
        }
        Request::Strip(r) => json!(profile_bar::strip(&r)),
        Request::ChipRect { slot, inset } => json!(profile_bar::chip_rect(slot, inset)),
        Request::DropPosition { from, x, centers } => {
            json!({ "index": profile_bar::drop_position(from, x, &centers) })
        }
        Request::MoveInsertion { from, to, count, allows_stay } => {
            json!({ "index": profile_bar::move_insertion(from, to, count, allows_stay) })
        }
        Request::FinalIndex { from, index, count } => {
            json!({ "index": profile_bar::final_index(from, index, count) })
        }
        Request::Swipe { mut swipe, dx, dy, phase, threshold } => {
            let step = swipe.feed(dx, dy, phase, threshold);
            json!({
                "swipe": swipe,
                "step": step,
                "horizontal": swipe.is_horizontal(),
                "vertical": swipe.is_vertical(),
            })
        }
    }
}

#[cfg(test)]
mod tests;
