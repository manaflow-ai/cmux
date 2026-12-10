//! The request facts of the smaller window handlers' ops (split out of `window_rules_misc.rs`
//! so the op table stays under the file-size budget).

use super::*;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Unread {
    pub(super) verb: notifications::Verb,
    #[serde(default)]
    pub(super) unread: Vec<notifications::UnreadTab>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Arriving {
    #[serde(default)]
    pub(super) prefs: notification_policy::Prefs,
    pub(super) arrival: notification_policy::Arrival,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SoundAdmit {
    pub(super) last: Option<notification_policy::LastSound>,
    pub(super) event: notification_policy::SoundEvent,
    pub(super) now_ms: i64,
    #[serde(default)]
    pub(super) cooldown_ms: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SoundChoosing {
    #[serde(default)]
    pub(super) sounds: notification_policy::SoundPrefs,
    pub(super) event: notification_policy::SoundEvent,
    #[serde(default)]
    pub(super) scope: notification_policy::SoundScope,
    #[serde(default)]
    pub(super) fallback: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SoundOf {
    #[serde(default)]
    pub(super) source: notification_policy::Source,
    #[serde(default)]
    pub(super) level: notification_policy::Level,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Prompts {
    #[serde(default)]
    pub(super) prompts: Vec<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Mute {
    #[serde(default)]
    pub(super) muted: Vec<String>,
    pub(super) key: String,
    pub(super) legacy: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Banners {
    pub(super) desktop: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Undo {
    pub(super) confirmation_required: bool,
    pub(super) revision: Option<u64>,
    pub(super) closes_panes: Option<usize>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Machines {
    pub(super) target: Option<String>,
    pub(super) machines: Vec<remote::Machine>,
    pub(super) active: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct TerminalHere {
    pub(super) direction: Option<String>,
    pub(super) same_machine: bool,
    pub(super) cwd: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Fit {
    pub(super) fixed: Option<String>,
    pub(super) asked: Option<String>,
    pub(super) current: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct MenuFits {
    pub(super) fit: bool,
    pub(super) fit_width: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Device {
    pub(super) device: Option<String>,
    pub(super) orientation: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Markdown {
    pub(super) path: Option<String>,
    pub(super) local: bool,
    pub(super) shows_chat: bool,
    pub(super) allows_view_change: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct DiffFailed {
    pub(super) local: bool,
    pub(super) allows_view_change: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct EditorActions {
    pub(super) actions: Vec<files::EditorAction>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct OpenWith {
    pub(super) app: Option<String>,
    pub(super) by_person: bool,
    pub(super) selection: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct RingStyle {
    pub(super) style: String,
    pub(super) was_enabled: bool,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct Keymap {
    pub(super) preset: String,
    pub(super) changed: Vec<String>,
}

/// `window_launch_current_registry`: the home's `Library/Application Support` and the daemon session name.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct CurrentRegistry {
    pub(super) app_support: String,
    pub(super) session: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RestoreOrder {
    #[serde(default)]
    pub(super) windows: Vec<restore::SavedWindow>,
    pub(super) adopted: Option<String>,
}

/// The facts of a `window_sidebar_doc_drag_*` op (each op reads the fields it needs).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DocDragFacts {
    #[serde(default)]
    pub(super) slots: Vec<sidebar_doc_drag::Slot>,
    #[serde(default)]
    pub(super) acceptance: std::collections::HashMap<String, sidebar_doc_drag::Acceptance>,
    pub(super) x: Option<f64>,
    pub(super) y: Option<f64>,
    pub(super) key: Option<String>,
    pub(super) after: Option<bool>,
    pub(super) top: Option<f64>,
    pub(super) bottom: Option<f64>,
    pub(super) moving_up: Option<bool>,
    pub(super) gap_y: Option<f64>,
    pub(super) gap_height: Option<f64>,
    pub(super) current: Option<sidebar_doc_drag::Target>,
    pub(super) reversing: Option<bool>,
}
