//! The app actions that wait for a person (`waitsForPerson`: a consent card, a dialog the person
//! answers), so the CLI and `cmux mcp` wait for their runs as long as the app does
//! (`PERSON_RUN_TIMEOUT`); kept out of app.rs for its line budget.

use std::time::Duration;

use super::{PERSON_RUN_TIMEOUT, WAITING_RUN_TIMEOUT};

/// Names/ids of `waitsForPerson` actions (`personDeadline`). A missing one quits at
/// 45 s: `cloud start-session` gave `mutation.outcome_unknown`, no chat opened.
const PERSON_ACTIONS: &[&str] = &[
    "browser import-cookies",
    "browser.importCookies",
    "home invite-to-team",
    "home.inviteToTeam",
    "cloud start-session",
    "cloudStartSession",
    "apps install",
    "app.install",
    "apps remove",
    "app.remove",
    "workspace import-classic",
    "workspace.importClassic",
    "share chat",
    "agent.share",
    "share invite",
    "agent.share.invite",
    "helper open",
    "helper.open",
    "helper open-named",
    "helper.openNamed",
    "helper add",
    "helper.add",
    "helper access",
    "helper.access",
    "helper allow-shortcuts",
    "helper.allowShortcuts",
];

/// Whether `action` (an action id or CLI name) waits for a person.
pub(super) fn waits_for_person(action: &str) -> bool {
    PERSON_ACTIONS.contains(&action)
}

/// How long the CLI or `cmux mcp` waits for a waiting `action.run` of `action`.
pub(in crate::cli) fn waiting_run_timeout(action: &str) -> Duration {
    if waits_for_person(action) { PERSON_RUN_TIMEOUT } else { WAITING_RUN_TIMEOUT }
}
