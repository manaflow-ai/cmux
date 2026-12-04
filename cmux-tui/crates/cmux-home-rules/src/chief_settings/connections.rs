//! The Chief Settings card's Connections section (`HomeChiefConnectionsSection.swift`): each account's
//! title, status words and link, which rows show, and whether the section shows at all. The rows' reads,
//! the views and their resizing stay in Swift.

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// The words the section shows (`home.engine.connection.*`), over the English ones.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Texts {
    pub gmail: String,
    pub calendar: String,
    pub signed_out: String,
    pub unavailable: String,
    pub not_connected: String,
    pub pending: String,
    pub needs_reauth: String,
    pub connect: String,
    pub reconnect: String,
    pub disconnect: String,
}

impl Default for Texts {
    fn default() -> Self {
        Texts {
            gmail: "Gmail".into(),
            calendar: "Google Calendar".into(),
            signed_out: "Sign in to cmux".into(),
            unavailable: "Not available".into(),
            not_connected: "Not connected".into(),
            pending: "Finish in your browser".into(),
            needs_reauth: "Access ended".into(),
            connect: "Connect".into(),
            reconnect: "Connect Again".into(),
            disconnect: "Disconnect".into(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Provider {
    #[serde(rename = "gmail")]
    Gmail,
    #[serde(rename = "google_calendar")]
    GoogleCalendar,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum State {
    SignedOut,
    Unavailable,
    NotConnected,
    Pending,
    Connected { account: String },
    NeedsReauth,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Row {
    pub provider: Provider,
    pub state: State,
    #[serde(default)]
    pub can_disconnect: bool,
    #[serde(default)]
    pub working: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    Connect,
    Reconnect,
    Disconnect,
}

/// The gesture the row's link runs, or none when it shows none.
pub fn action(row: &Row) -> Option<Action> {
    if row.working {
        return None;
    }
    match row.state {
        State::SignedOut | State::Unavailable => None,
        State::NotConnected | State::Pending => Some(Action::Connect),
        State::NeedsReauth => Some(Action::Reconnect),
        State::Connected { .. } => row.can_disconnect.then_some(Action::Disconnect),
    }
}

/// Whether a row in `state` shows: the person can connect it, or it is connected or connecting.
pub fn is_offered(state: &State) -> bool {
    !matches!(state, State::SignedOut | State::Unavailable)
}

fn title(provider: Provider, texts: &Texts) -> String {
    match provider {
        Provider::Gmail => texts.gmail.clone(),
        Provider::GoogleCalendar => texts.calendar.clone(),
    }
}

fn status(state: &State, texts: &Texts) -> String {
    match state {
        State::SignedOut => texts.signed_out.clone(),
        State::Unavailable => texts.unavailable.clone(),
        State::NotConnected => texts.not_connected.clone(),
        State::Pending => texts.pending.clone(),
        State::Connected { account } => account.clone(),
        State::NeedsReauth => texts.needs_reauth.clone(),
    }
}

fn action_title(action: Action, texts: &Texts) -> String {
    match action {
        Action::Connect => texts.connect.clone(),
        Action::Reconnect => texts.reconnect.clone(),
        Action::Disconnect => texts.disconnect.clone(),
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RowView {
    pub provider: Provider,
    pub title: String,
    pub status: String,
    pub offered: bool,
    pub action: Option<Action>,
    pub action_title: Option<String>,
    /// What a click on the link asks: connect (true) or disconnect (false); none when it shows no link.
    pub connect: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    pub rows: Vec<RowView>,
    /// The failure note shows.
    pub failure_shown: bool,
    /// The rows' group hides (no row is offered).
    pub group_hidden: bool,
    /// The whole section hides (nothing to connect and nothing failed).
    pub hidden: bool,
}

/// What the section shows for `rows` and a failed read.
pub fn view(rows: &[Row], failed: bool, texts: &Texts) -> View {
    let any_offered = rows.iter().any(|row| is_offered(&row.state));
    View {
        rows: rows
            .iter()
            .map(|row| {
                let action = action(row);
                RowView {
                    provider: row.provider,
                    title: title(row.provider, texts),
                    status: status(&row.state, texts),
                    offered: is_offered(&row.state),
                    action,
                    action_title: action.map(|action| action_title(action, texts)),
                    connect: action.map(|action| action != Action::Disconnect),
                }
            })
            .collect(),
        failure_shown: failed,
        group_hidden: !any_offered,
        hidden: !failed && !any_offered,
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ViewRequest {
    #[serde(default)]
    rows: Vec<Row>,
    #[serde(default)]
    failed: bool,
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let object = match request {
        Value::Object(_) => request.clone(),
        _ => Value::Object(Map::new()),
    };
    match name {
        "connectionsView" => {
            let parsed: ViewRequest = ops::parse(&object)?;
            let texts = object
                .get("strings")
                .and_then(|value| Texts::deserialize(value).ok())
                .unwrap_or_default();
            ops::reply(&view(&parsed.rows, parsed.failed, &texts))
        }
        _ => Err(OpError::Unknown),
    }
}
