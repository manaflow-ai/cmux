//! One Cloud create for every place a Cloud chat or machine starts (Leo, 2026-12-01, on a chat from the
//! CLI that took minutes where the app's New Cloud Chat took 32 s: "creating a machine in gui is not that
//! slow? i think? so what's happening?").
//!
//! Every entry point ends in the app's one create (`CloudService.createMachine`), which sends
//! `cloud.machine.create` with the args [`crate::create_flow::create_params`] builds. What differed was how
//! the op reached the Cloud API:
//!
//! - the composer's Send went **direct**: one call as the signed-in person, which the server runs at once;
//! - `cmux chat --on vm:new`, `cmux cloud start-chat`, `cmux cloud start-session`, `cmux cloud new-machine`,
//!   `cmux vm new`, the MCP tools and an agent's own start went over the **relay**: the Mac's install sends
//!   the op, the server holds it for the person's approval, the app answers that approval as the person,
//!   and then asks again with the same key until the held create answers.
//!
//! The relay's hold protects nothing when the app answers it by itself: a start that shows the person no
//! question (their own gesture, or a start they let agents and the CLI make without asking,
//! `cloud.agentsStartWithoutAsking`) is approved with the same session the direct call uses, for the same
//! op and args. So the rule is the same for every entry point: a create that asks the person nothing goes
//! direct, and one that must ask them first stays on the relay, whose hold is that question's server side.
//! Nothing here reads which entry point asked.

use serde::{Deserialize, Serialize};

/// How a create's idempotency key reaches the Cloud API (the app's `CloudCreateRoute`).
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Route {
    /// `/v1/ops` as the signed-in person: one call, no hold.
    Direct,
    /// `apps-run` with the Mac's install token: held for the person's approval.
    Relay,
}

/// Who started a create, as the app's `createMachine` knows it.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct Starter {
    /// It runs as the person: their own gesture in the app, or a start they delegated
    /// (`moves::wait::starts_as_person`).
    pub started_by_person: bool,
    /// The person's policy asks them first about a create they did not start (`agentCreatePolicy`).
    pub policy_asks_first: bool,
    /// The caller can take the direct route: false for a ledger that keeps no route, and after the direct
    /// route refused this start once.
    pub direct_allowed: bool,
}

/// Whether the create shows the person its confirmation first: only one they did not start, under a
/// policy that asks.
pub fn asks_first(starter: &Starter) -> bool {
    !starter.started_by_person && starter.policy_asks_first
}

/// Whether a create goes to the Cloud API as the person: every one that asks them nothing and whose
/// caller can take the direct route.
pub fn goes_as_person(starter: &Starter) -> bool {
    starter.direct_allowed && !asks_first(starter)
}

/// One send of a create's key.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", default)]
pub struct Send {
    /// The route the key's first send took; a key keeps it.
    pub route: Option<Route>,
    /// The key was sent at least once.
    pub was_sent: bool,
    /// An approval was answered, or is being answered, for the key.
    pub approval: bool,
    /// [`goes_as_person`].
    pub as_person: bool,
    /// A `cloud.environment.boot`: the platform's ensure, never the plain create.
    pub environment: bool,
    /// The team the create bills; empty when unknown.
    pub team: String,
}

/// The route a send takes. A key that went out keeps its first route, since the server keeps each key
/// per caller and the other route would be a second machine. One sent or approved before routes were
/// kept went on the relay. A fresh key goes direct when the create goes as the person, is a plain create
/// and its team is known.
pub fn route(send: &Send) -> Route {
    if let Some(route) = send.route {
        return route;
    }
    if send.was_sent || send.approval {
        return Route::Relay;
    }
    if send.as_person && !send.environment && !send.team.is_empty() {
        Route::Direct
    } else {
        Route::Relay
    }
}

#[cfg(test)]
mod tests;
