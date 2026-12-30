//! What an agent's action costs the person, and whether it needs their yes: four classes hung
//! off the one table of what an agent may call ([`super::agent_scope::VERBS`]).
//!
//! Leo, 2026-12-01: "how much do people REALLY want to customize vs just letting the harness
//! decide for them?", then "then ppl can customize it if they want, and esp autocloud will work
//! even more auto". So almost nobody sets anything:
//!
//! - [`Class::Free`]: contained and free. It just happens: no card, no setting shown.
//! - [`Class::Money`]: automatic inside the person's Cloud budget; a card only when the action
//!   would cross the budget or is larger than one action may be. The budget is the one visible
//!   setting.
//! - [`Class::Outside`]: reaches past the person's own machines. A card the first time, naming
//!   the action, the target and the cost, with "always allow for this chat / for me";
//!   remembered. Controlling the Mac is remembered for its chat only, never for the person.
//! - [`Class::Destroy`]: always a card, never remembered.
//!
//! The chat's own mode still applies on top: a chat that asks about everything asks for the
//! money class too, and a chat in auto mode never skips the outside or destroy classes.
//! AutoCloud is a caller of the same table ([`Caller::AutoCloud`]): its creates, resizes and
//! moves are the money class.
//!
//! [`decide`] is the one rule. The daemon asks it before it sends an action, and the platform
//! applies the same classes again to what a machine's credential asks for, so the card is the
//! person's convenience and the server is the guard.

use super::agent_scope::{State, VERBS};

/// What an action can cost the person.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Class {
    Free,
    Money,
    Outside,
    Destroy,
}

/// One thing an agent (or AutoCloud for it) does, with its class.
#[derive(Debug)]
pub struct Action {
    pub id: &'static str,
    /// The [`VERBS`] entry it is a case of, or None for an action no agent verb reaches yet
    /// (AutoCloud's own, and what only the app does today).
    pub verb: Option<&'static str>,
    pub class: Class,
    /// The card's first words: "{what} {target}?".
    pub what: &'static str,
}

/// Every action, grouped by class. A verb whose cost depends on what is asked has one action
/// per case (a preview link for the person's own use is free, a public one reaches outside).
pub const ACTIONS: &[Action] = &[
    Action { id: "where", verb: Some("where"), class: Class::Free, what: "Read where it is" },
    Action {
        id: "rename-chat",
        verb: Some("rename-chat"),
        class: Class::Free,
        what: "Rename the chat",
    },
    Action {
        id: "keep-awake",
        verb: Some("keep-awake"),
        class: Class::Free,
        what: "Keep the machine awake",
    },
    Action {
        id: "preview-own",
        verb: Some("preview"),
        class: Class::Free,
        what: "Open a preview link for you",
    },
    // The machine's own headless browser (the browser host the image bakes): contained there.
    Action {
        id: "browser",
        verb: Some("browser"),
        class: Class::Free,
        what: "Browse in this machine's browser",
    },
    // Reads GitHub's checks and runs; changes nothing.
    Action { id: "wait-ci", verb: Some("wait-ci"), class: Class::Free, what: "Wait on CI for" },
    // Adds or lists a checkout on this machine. The verb has no way to remove one (`agent_scope.rs`).
    Action {
        id: "worktree",
        verb: Some("worktree"),
        class: Class::Free,
        what: "Add a worktree of",
    },
    Action {
        id: "message-own-agents",
        verb: Some("message-agent"),
        class: Class::Free,
        what: "Message your agent",
    },
    Action {
        id: "keep-awake-long",
        verb: Some("keep-awake"),
        class: Class::Money,
        what: "Keep the machine awake",
    },
    Action { id: "resize", verb: Some("resize"), class: Class::Money, what: "Grow" },
    Action { id: "create-machine", verb: None, class: Class::Money, what: "Create the machine" },
    Action {
        id: "move-chat",
        verb: Some("move-chat"),
        class: Class::Money,
        what: "Move this chat to",
    },
    Action {
        id: "message-team-agents",
        verb: Some("message-agent"),
        class: Class::Outside,
        what: "Message a teammate's agent",
    },
    Action {
        id: "preview-public",
        verb: Some("preview"),
        class: Class::Outside,
        what: "Share a public link to",
    },
    Action {
        id: "publish-app",
        verb: Some("apps"),
        class: Class::Outside,
        what: "Publish the app",
    },
    Action {
        id: "mac-folder",
        verb: Some("folders"),
        class: Class::Outside,
        what: "Read the Mac folder",
    },
    Action {
        id: "mac-control",
        verb: None,
        class: Class::Outside,
        what: "Start or control a chat on your Mac",
    },
    Action { id: "delete-machine", verb: None, class: Class::Destroy, what: "Delete the machine" },
    Action {
        id: "discard-changes",
        verb: None,
        class: Class::Destroy,
        what: "Discard the uncommitted changes in",
    },
];

/// A keep-awake of at most this many hours is free of a card; a longer one is the money class.
pub const KEEP_AWAKE_FREE_HOURS: f64 = 4.0;

/// The action with `id`.
pub fn action(id: &str) -> Option<&'static Action> {
    ACTIONS.iter().find(|a| a.id == id)
}

/// Who asks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Caller {
    /// An agent in a chat.
    Agent,
    /// AutoCloud, placing or moving a chat for the person.
    AutoCloud,
}

/// The chat's own mode, which applies on top of the classes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChatMode {
    /// The chat asks before everything: the money class asks too.
    AskEverything,
    Default,
    /// The chat runs on its own: the money class is automatic inside the budget, and the
    /// outside and destroy classes still ask.
    Auto,
}

/// The advanced, per-class setting of the money class ("Agents can create and resize
/// machines"). Under Advanced; the default needs no setup.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum MoneySetting {
    Ask,
    #[default]
    WithinBudget,
    Never,
}

/// The advanced, per-class setting of the outside class ("Agents can reach outside my
/// machines").
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum OutsideSetting {
    /// A card the first time, then what the person chose to remember.
    #[default]
    AskFirst,
    Never,
}

/// The person's Cloud budget: the one visible setting. Its default comes from the plan.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Budget {
    /// What the person lets Cloud cost in the month, in dollars.
    pub month_usd: f64,
    /// What this month has cost so far.
    pub spent_usd: f64,
    /// The most one action may add per hour without a card (a size far past the usual).
    pub action_usd_per_hour: f64,
}

/// What an action adds.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Cost {
    /// Dollars per hour while it runs (0: none).
    pub usd_per_hour: f64,
    /// How long it is expected to run, when the action says (a keep-awake's hours).
    pub hours: Option<f64>,
}

/// Hours a machine with no stated end is counted for, against the budget.
pub const UNBOUNDED_HOURS: f64 = 8.0;

impl Cost {
    /// What the action is expected to add to the month.
    pub fn expected_usd(self) -> f64 {
        self.usd_per_hour.max(0.0) * self.hours.unwrap_or(UNBOUNDED_HOURS).max(0.0)
    }
}

/// How long a yes is remembered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Remember {
    ThisChat,
    /// Every chat of the person.
    Me,
}

/// A yes the person chose to remember for an outside action.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Grant {
    pub action: String,
    pub scope: Remember,
    /// The chat it was given in ([`Remember::ThisChat`] holds only there).
    pub chat: String,
}

/// One ask.
#[derive(Clone, Debug)]
pub struct Request<'a> {
    pub action: &'static Action,
    pub caller: Caller,
    pub chat: &'a str,
    /// What it acts on, as the card names it: a machine's name, a folder, a teammate.
    pub target: &'a str,
    pub cost: Cost,
}

/// What the person has set, and what they said before.
#[derive(Clone, Debug)]
pub struct Policy<'a> {
    pub mode: ChatMode,
    pub money: MoneySetting,
    pub outside: OutsideSetting,
    pub budget: Budget,
    pub grants: &'a [Grant],
}

/// A card's button.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Button {
    AllowOnce,
    AlwaysThisChat,
    AlwaysMe,
    RaiseBudget,
    Deny,
}

impl Button {
    /// The button's words. A destroy card says what it does instead of "Allow once".
    pub fn label(self, class: Class) -> &'static str {
        match (self, class) {
            (Self::AllowOnce, Class::Destroy) => "Yes, do it",
            (Self::AllowOnce, _) => "Allow once",
            (Self::AlwaysThisChat, _) => "Always allow for this chat",
            (Self::AlwaysMe, _) => "Always allow for me",
            (Self::RaiseBudget, _) => "Change budget…",
            (Self::Deny, Class::Destroy) => "Keep it",
            (Self::Deny, _) => "Don't allow",
        }
    }
}

/// The approval card: the action, the target and the cost, in plain words.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Card {
    pub action: &'static str,
    pub class: Class,
    /// "Grow dev-box?"
    pub title: String,
    /// Why it asks.
    pub why: String,
    /// "$0.34 per hour, about $2.72." or "No added cost."
    pub cost: String,
    pub buttons: Vec<Button>,
}

/// What happens to an ask.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Decision {
    /// It just happens.
    Allow,
    /// The person is asked, with this card.
    Ask(Card),
    /// It does not happen, and this sentence says why.
    Refuse(String),
}

fn cost_line(cost: Cost) -> String {
    if cost.usd_per_hour <= 0.0 {
        return "No added cost.".to_owned();
    }
    match cost.hours {
        Some(hours) => format!(
            "${:.2} per hour for {hours:.0} h, about ${:.2}.",
            cost.usd_per_hour,
            cost.expected_usd()
        ),
        None => format!("${:.2} per hour while it runs.", cost.usd_per_hour),
    }
}

fn who(caller: Caller) -> &'static str {
    match caller {
        Caller::Agent => "The agent in this chat",
        Caller::AutoCloud => "AutoCloud",
    }
}

fn concat2(a: &str, b: &str) -> String {
    let mut out = String::with_capacity(a.len().saturating_add(b.len()));
    out.push_str(a);
    out.push_str(b);
    out
}

fn card(request: &Request<'_>, why: String, buttons: Vec<Button>) -> Decision {
    let mut title = String::with_capacity(
        request.action.what.len().saturating_add(request.target.len()).saturating_add(2),
    );
    title.push_str(request.action.what);
    title.push(' ');
    title.push_str(request.target);
    title.push('?');
    Decision::Ask(Card {
        action: request.action.id,
        class: request.action.class,
        title,
        why,
        cost: cost_line(request.cost),
        buttons,
    })
}

/// Whether a remembered yes covers `request`. Controlling the Mac is never covered for the
/// person as a whole: a yes there holds for its chat only.
fn granted(request: &Request<'_>, grants: &[Grant]) -> bool {
    grants.iter().any(|grant| {
        grant.action == request.action.id
            && match grant.scope {
                Remember::ThisChat => grant.chat == request.chat,
                Remember::Me => request.action.id != "mac-control",
            }
    })
}

/// The one rule: what happens to `request` under `policy`.
pub fn decide(request: &Request<'_>, policy: &Policy<'_>) -> Decision {
    match request.action.class {
        Class::Free => Decision::Allow,
        Class::Money => money(request, policy),
        Class::Outside => {
            if policy.outside == OutsideSetting::Never {
                return Decision::Refuse(concat2(
                    request.action.what,
                    " is turned off: your settings keep agents inside your own machines.",
                ));
            }
            if granted(request, policy.grants) {
                return Decision::Allow;
            }
            let buttons = if request.action.id != "mac-control" {
                vec![Button::AllowOnce, Button::AlwaysThisChat, Button::AlwaysMe, Button::Deny]
            } else {
                vec![Button::AllowOnce, Button::AlwaysThisChat, Button::Deny]
            };
            card(
                request,
                concat2(who(request.caller), " wants to reach outside your own machines."),
                buttons,
            )
        }
        Class::Destroy => card(
            request,
            concat2(who(request.caller), " asked for this. It cannot be undone."),
            vec![Button::AllowOnce, Button::Deny],
        ),
    }
}

fn money(request: &Request<'_>, policy: &Policy<'_>) -> Decision {
    if policy.money == MoneySetting::Never {
        return Decision::Refuse(concat2(
            request.action.what,
            " is turned off: your settings do not let agents create or resize machines.",
        ));
    }
    if policy.money == MoneySetting::Ask || policy.mode == ChatMode::AskEverything {
        return card(
            request,
            concat2(who(request.caller), " wants to do this, and this chat asks first."),
            vec![Button::AllowOnce, Button::Deny],
        );
    }
    let budget = policy.budget;
    let after = budget.spent_usd + request.cost.expected_usd();
    if after > budget.month_usd {
        return card(
            request,
            format!(
                "{} stopped here: this would pass your Cloud budget of ${:.2} for the month (${:.2} used).",
                who(request.caller),
                budget.month_usd,
                budget.spent_usd
            ),
            vec![Button::AllowOnce, Button::RaiseBudget, Button::Deny],
        );
    }
    if request.cost.usd_per_hour > budget.action_usd_per_hour {
        return card(
            request,
            format!(
                "{} wants a size past what one action may add without asking (${:.2} per hour).",
                who(request.caller),
                budget.action_usd_per_hour
            ),
            vec![Button::AllowOnce, Button::Deny],
        );
    }
    Decision::Allow
}

/// The action a keep-awake of `hours` is.
pub fn keep_awake(hours: f64) -> &'static str {
    if hours > KEEP_AWAKE_FREE_HOURS { "keep-awake-long" } else { "keep-awake" }
}

/// Every working verb of the table has an action, and every action's verb is in the table: the
/// drift check, as a function so the test and a caller's start-up assertion share it.
pub fn drift() -> Vec<String> {
    let mut out = Vec::new();
    for verb in VERBS.iter().filter(|v| v.state == State::Works) {
        if !ACTIONS.iter().any(|a| a.verb == Some(verb.id)) {
            out.push(format!("verb `{}` has no risk class", verb.id));
        }
    }
    for action in ACTIONS {
        if let Some(verb) = action.verb
            && !VERBS.iter().any(|v| v.id == verb)
        {
            out.push(format!("action `{}` names no verb of the table (`{verb}`)", action.id));
        }
    }
    out
}

#[cfg(test)]
#[path = "agent_risk_tests.rs"]
mod tests;
