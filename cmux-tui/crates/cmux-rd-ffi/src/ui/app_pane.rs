//! The app pane's rules for the app (`CmuxNextMacScreen/MacScreenLocalWindows.swift`,
//! `MacScreenAppPaneActions.swift`), over cmux-rd-proto `app_pane`. See `ui/mod.rs`.
//!
//! - `appPane.offered` `{candidates: [Candidate], ownPids: [i32]}` → `[Window]`: the windows This
//!   Mac offers, front to back (the window server's order), as `{id, pid, app?, bundle?, title, width,
//!   height}`.
//! - `appPane.match`, `appPane.follow`, `appPane.resize`: a pane that follows its app through relaunches
//!   and resizes (`ui/app_pane_follow.rs`).
//! - `appPane.resolve` `{windows: [Window], app?: String, window?: u32}` → `{id}` or
//!   `{failure: {key, value}}`; `window` wins over `app`, and neither is
//!   `{failure: {key: "appPane.error.nothingNamed"}}`.

use cmux_rd_proto::app_pane::{self, OfferedWindow, Query};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{Answer, RawArgs, answer, args};

pub(crate) fn handle_raw(name: &str, a: RawArgs<'_>) -> Answer {
    Some(match name {
        "offered" => args::<OfferedArgs>(a).and_then(|o| answer(&offered(&o))),
        "resolve" => args::<ResolveArgs>(a).and_then(|r| answer(&resolve(&r))),
        _ => return super::app_pane_follow::handle_raw(name, a),
    })
}

/// One window as the window server lists it (CGWindowListCopyWindowInfo, the app's NSRunningApplication).
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Candidate {
    pub id: u32,
    pub layer: i64,
    pub on_screen: bool,
    pub title: Option<String>,
    pub pid: i32,
    pub bundle: Option<String>,
    pub app: Option<String>,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Window {
    pub id: u32,
    /// The owning process (0 when not known).
    pub pid: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bundle: Option<String>,
    pub title: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct OfferedArgs {
    candidates: Vec<Candidate>,
    own_pids: Vec<i32>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct ResolveArgs {
    windows: Vec<Window>,
    app: Option<String>,
    window: Option<u32>,
}

fn offered(a: &OfferedArgs) -> Vec<Window> {
    a.candidates
        .iter()
        .filter(|c| {
            app_pane::offered(
                c.on_screen,
                c.layer,
                c.title.as_deref(),
                c.pid,
                c.bundle.as_deref(),
                &a.own_pids,
            )
        })
        .filter(|c| c.width >= 2.0 && c.height >= 2.0)
        .map(|c| Window {
            id: c.id,
            pid: c.pid,
            app: c.app.clone(),
            bundle: c.bundle.clone(),
            title: c.title.clone().unwrap_or_default(),
            width: c.width.round() as u32,
            height: c.height.round() as u32,
        })
        .collect()
}

fn resolve(a: &ResolveArgs) -> Value {
    let windows: Vec<OfferedWindow> = a
        .windows
        .iter()
        .map(|w| OfferedWindow {
            id: w.id,
            app: w.app.clone(),
            bundle: w.bundle.clone(),
            title: w.title.clone(),
            width: w.width,
            height: w.height,
        })
        .collect();
    let query = match (a.window, a.app.as_deref()) {
        (Some(id), _) => Query::Window(id),
        (None, Some(app)) => Query::App(app),
        (None, None) => {
            return json!({"failure": {"key": "appPane.error.nothingNamed", "value": ""}});
        }
    };
    match app_pane::resolve(&windows, query) {
        Ok(window) => json!({"id": window.id}),
        Err(why) => json!({"failure": {"key": why.key(), "value": why.value()}}),
    }
}

#[cfg(test)]
pub(crate) fn handle(name: &str, raw: &Value) -> Option<Result<Value, String>> {
    super::handle_value(handle_raw(name, RawArgs::Value(raw)))
}

#[cfg(test)]
#[path = "app_pane_tests.rs"]
mod tests;
