//! Who a notification's follow-ups belong to and what a press or click does, moved from the
//! macOS app's `NotificationCenterService` extensions (`+StripPress`, `+ProgramStatus`,
//! `+ProgramStatusSeen`, `+Approvals`, `+ChiefPet`) and `WebNotificationClicks` (step A of the
//! Swift-to-Rust move; the Swift stays until the app-ffi re-pin, then goes). Pure decisions, no I/O.
//!
//! - A strip press ([`press_drags`], [`press_release`], [`press_resolves_at_once`],
//!   [`holds_end`], [`unheld`], [`view_pass`]): a click on a pane's tab strip reads its pane, a
//!   drag reads nothing, and a tab a press moved is held (focused, not looked at) until the
//!   person's next input.
//! - A held OSC 7501 alert ([`alert_settles`]): delivered once, by its record or its deadline.
//! - Where a tab is for the user ([`seen`]).
//! - An agent approval banner ([`approval_applies`], [`approval_still_unread`],
//!   [`approval_route`], [`approval_step`]).
//! - The Chief pet ([`pet_takes`], [`pet_reply_allowed`], [`reply_types`], [`pet_keeps`]).
//! - The page handlers of the last web notifications ([`web_click_added`]).
//!
//! `NotificationOwnerKey` (machine, session, id) is a plain `Hashable` and `ToastActions` and
//! `NotificationsPanelList` only register actions and draw rows, so they have no rule to move.
//! The ring, lookup and banner-burst rules live in `notification_rings`, `notification_policy`
//! and `notification_notices`.

use serde::{Deserialize, Serialize};

/// Whether a pointer at `(x, y)` is past `distance` (the tab drag distance) from `(down_x, down_y)`.
pub fn beyond_drag_distance(down: (f64, f64), at: (f64, f64), distance: f64) -> bool {
    (at.0 - down.0).hypot(at.1 - down.1) > distance
}

/// A left-button drag event: whether the press is a drag now. Once a drag, always one, even if
/// the pointer comes back.
pub fn press_drags(dragged: bool, down: (f64, f64), at: (f64, f64), distance: f64) -> bool {
    dragged || beyond_drag_distance(down, at, distance)
}

/// What a left mouse-up does for a strip press.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Click {
    /// Nothing is read.
    None,
    /// Go into the pressed pane (its ring blinks out); when that refuses, read the tab as
    /// [`Click::Tab`] does.
    Pane,
    /// Read the tab the press left selected.
    Tab,
}

/// The answer to a mouse-up.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Release {
    /// The press's hold on its tab ends here. A drag keeps it until the next input.
    pub hold_ends: bool,
    /// What the click reads.
    pub click: Click,
}

/// A left mouse-up for the strip press: a press that never left the drag distance is a click,
/// which ends the hold (also for a tab the click closed) and reads only while its request is the
/// current one (`target_current`). It goes into the pressed pane (`pane_ready`: the pane has its
/// content and its strip still selects the pressed tab) or else reads the tab.
pub fn press_release(
    dragged: bool,
    down: (f64, f64),
    up: (f64, f64),
    distance: f64,
    target_current: bool,
    pane_ready: bool,
) -> Release {
    if press_drags(dragged, down, up, distance) {
        return Release { hold_ends: false, click: Click::None };
    }
    let click = if !target_current {
        Click::None
    } else if pane_ready {
        Click::Pane
    } else {
        Click::Tab
    };
    Release { hold_ends: true, click }
}

/// Whether a press resolves as soon as it begins: a press whose mouse-up a tracking loop took
/// first (the titlebar row's window drag) is already over, unless the app's own input made it
/// (`synthetic`: no hardware button to ask).
pub fn press_resolves_at_once(synthetic: bool, left_button_down: bool) -> bool {
    !synthetic && !left_button_down
}

/// Whether the person's next input ends every hold: not while a strip press is still down.
pub fn holds_end(any_holds: bool, press_active: bool) -> bool {
    any_holds && !press_active
}

/// The `viewed` tabs whose view counts as a look: the ones no strip press holds.
pub fn unheld(viewed: &[String], holds: &[String]) -> Vec<String> {
    if holds.is_empty() {
        return viewed.to_vec();
    }
    viewed.iter().filter(|tab| !holds.contains(tab)).cloned().collect()
}

/// One pass over the viewed tabs.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ViewPass {
    /// The viewed tabs no press holds: each one reads on focus.
    pub looked: Vec<String>,
    /// The viewed tabs a press holds: in view all along, so they keep their manual mark.
    pub held: Vec<String>,
    /// The looked tabs that came into view since `previous`: each clears its manual mark.
    pub entered: Vec<String>,
    /// The tabs to remember as viewed for the next pass.
    pub next: Vec<String>,
}

/// What a change of the viewed tabs (`all`) does, given the holds and the tabs viewed last pass.
pub fn view_pass(all: &[String], holds: &[String], previous: &[String]) -> ViewPass {
    let looked = unheld(all, holds);
    let held: Vec<String> = all.iter().filter(|tab| !looked.contains(tab)).cloned().collect();
    let mut before = previous.to_vec();
    before.extend(held.iter().cloned());
    let entered = crate::notification_notices::entered(&looked, &before);
    let mut next = looked.clone();
    for tab in &held {
        if !next.contains(tab) {
            next.push(tab.clone());
        }
    }
    ViewPass { looked, held, entered, next }
}

/// How long an OSC 7501 alert waits for its record before it shows without one, in milliseconds.
pub const PROGRAM_ALERT_WAIT_MS: u64 = 1500;

/// A held alert finishes (by its record or its deadline): whether this finish delivers. It
/// delivers once; the second finish does nothing.
pub fn alert_settles(delivered: bool) -> bool {
    !delivered
}

/// Where a terminal is for the user now, from the platform's answers: whether one window draws
/// it and is visible (`shown`), cmux is active, and the tab is the key window's focused content.
/// Facts from different windows never combine; a tab no window shows is hidden whatever else holds.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Seen {
    pub tab_selected: bool,
    pub pane_on_screen: bool,
    pub window_shown: bool,
    pub focused: bool,
    pub app_active: bool,
}

/// See [`Seen`].
pub fn seen(app_active: bool, shown: bool, focused: bool) -> Seen {
    Seen {
        app_active,
        tab_selected: shown,
        pane_on_screen: shown,
        window_shown: shown,
        focused: shown && focused,
    }
}

/// What the agent approval wiring does with an arriving notification.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Approval {
    /// No tab: a plain banner.
    NoTab,
    /// Not an ask this Mac can answer: forget the tab's approvals (without retiring) and post plainly.
    Plain,
    /// An agent's ask on a chat of this Mac: read its pending permission and post with it.
    Read,
}

/// The facts of an arrival for [`approval_applies`].
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ApprovalFacts {
    pub has_tab: bool,
    pub has_answerer: bool,
    /// The notification's source is `agent`.
    pub from_agent: bool,
    /// Its level is a warning.
    pub warning: bool,
    /// The tab is a chat with an agent session.
    pub has_session: bool,
    /// The chat's host is this Mac's agent host.
    pub on_local_host: bool,
}

/// Whether an arrival is an agent's ask on a chat of this Mac (a terminal agent's hook approval
/// has no prompt this app can answer).
pub fn approval_applies(facts: ApprovalFacts) -> Approval {
    if !facts.has_tab {
        return Approval::NoTab;
    }
    if facts.has_answerer
        && facts.from_agent
        && facts.warning
        && facts.has_session
        && facts.on_local_host
    {
        Approval::Read
    } else {
        Approval::Plain
    }
}

/// Whether notification `id` is still its tab's unread one (the banner it posts is still due):
/// a tab with no marker still needs it; an older marker, or the same one unread, does too.
pub fn approval_still_unread(marker: Option<(i64, bool)>, id: i64) -> bool {
    match marker {
        None => true,
        Some((marker, unread)) => marker < id || (marker == id && unread),
    }
}

/// Where an approval banner's answer goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Route {
    /// A Chief hand's waiting request: the hands service answers it.
    Hand,
    /// A chat's pending permission, taken from the launch's banners (refused when it is not one).
    Take,
}

/// A banner `id` is a hand's (`hand-approval.` prefix) and answered Allow once or Deny while the
/// hands service is there; Always allow never goes to a hand.
pub fn approval_route(banner: &str, always: bool, hands_wired: bool) -> Route {
    if banner.starts_with("hand-approval.") && !always && hands_wired {
        Route::Hand
    } else {
        Route::Take
    }
}

/// What follows an answered banner.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Step {
    /// The prompt ended or changed: open the tab, where the chat shows what it waits on now.
    Open,
    /// The prompt was answered: the tab is read.
    Acknowledge,
}

/// See [`Step`].
pub fn approval_step(answered: bool) -> Step {
    if answered { Step::Acknowledge } else { Step::Open }
}

/// Whether the Chief pet takes an arrival: it would alert here, by a banner's rules, and the pet
/// is on.
pub fn pet_takes(alerts: bool, pet_on: bool) -> bool {
    alerts && pet_on
}

/// The facts of a pet reply for [`pet_reply_allowed`].
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ReplyFacts {
    pub text_empty: bool,
    /// The notice's reply is of the `type` kind.
    pub types: bool,
    pub has_surface: bool,
    /// The surface is on a tab of this app.
    pub located: bool,
    /// That tab is a terminal.
    pub terminal: bool,
    /// The tab holds a notification marker that is still unread.
    pub marker_unread: bool,
    /// The marker is the notice's own notification.
    pub marker_is_notice: bool,
}

/// The pet's typed reply goes only while the notice is still its tab's unread notification (a
/// notice read meanwhile must not type into whatever runs there now).
pub fn pet_reply_allowed(facts: ReplyFacts) -> bool {
    !facts.text_empty
        && facts.types
        && facts.has_surface
        && facts.located
        && facts.terminal
        && facts.marker_unread
        && facts.marker_is_notice
}

/// A reply typed into a tab: non-empty text into a terminal.
pub fn reply_types(text_empty: bool, terminal: bool) -> bool {
    !text_empty && terminal
}

/// A pet notice stays while its tab still holds an unread notification.
pub fn pet_keeps(tab_unread: bool) -> bool {
    tab_unread
}

/// How many web notifications' page handlers are kept.
pub const WEB_CLICK_LIMIT: usize = 32;

/// The handlers' order after adding `banner`, and the banner whose handler goes (the oldest
/// entry, once more than `limit` are held). A banner added again stays in the order twice, so
/// the earlier entry's eviction also drops the newer handler, as the app does.
pub fn web_click_added(
    order: &[String],
    banner: &str,
    limit: usize,
) -> (Vec<String>, Option<String>) {
    let mut order = order.to_vec();
    order.push(banner.to_string());
    let evicted = (order.len() > limit).then(|| order.remove(0));
    (order, evicted)
}

#[cfg(test)]
#[path = "notification_routing_tests.rs"]
mod tests;
