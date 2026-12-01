//! The `wrap_up` ask gate: an `ask` that hands the person a reversible decision the agent can
//! make itself ("Should I merge it?", "Want me to restart it?", "Still yours to decide") is
//! refused before the box is drawn, with the reason the agent reads, so it decides and acts in
//! the same turn instead of waiting on an answer. An ask that is irreversible (a delete, an
//! erase, "can't be undone"), spends money, goes outward or needs the person's hands or
//! credentials is drawn as before, and so is any ask that is not a decision form at all (a fact
//! only the person holds).
//!
//! Why: asking the person to decide something the agent could decide itself is the largest kind
//! of remedial message (31 of 89 in a 24 h count at 2026-11-29 04:08Z), and most of those are
//! reversible technical decisions sent as wrap_up ask buttons. A check at the end of the turn
//! fires only at the next prompt, after the person has already been asked; this refuses the ask
//! itself. Leo, 2026-11-28:
//! "Ok well we can't be letting important rfds like that take breaks unless I put in fleet wide
//! pauses, esp when this is stuff that materially improves the app".
//!
//! Off unless [`SWITCH_ENV`] or the [`SETTING`] in the settings file is on, because it changes
//! what every chat's wrap_up accepts. The setting is how an owner opts a set of hosts in (the
//! fleet's machines/fleet-cmux-settings.json) without a daemon env of its own on each.

use regex::Regex;
use std::sync::LazyLock;

/// `1`, `on` or `true` turns the gate on for the chat's tool server (read through `tool_env`, so
/// a gateway-served chat's own env counts).
pub(crate) const SWITCH_ENV: &str = "ACPMUX_WRAP_UP_ASK_GATE";

/// What the agent reads when its ask is refused.
pub(crate) const REFUSAL: &str = "ask refused: decide it yourself, it is reversible. The person \
is asked only what is irreversible, spends money, goes outward or needs their hands. Pick one, \
put the reason in the recap, do it, and call wrap_up again without ask; if it really is one of \
those, say so in the ask (for example [irreversible], [money], [outward] or [physical]).";

/// The settings-file switch (`cmux-next.json`): `true` turns the gate on where [`SWITCH_ENV`]
/// is unset.
pub(crate) const SETTING: &str = "agents.wrapUpAskGate.enabled";

pub(crate) fn on() -> bool {
    let env = crate::tool_env::var(SWITCH_ENV);
    if env.is_some() {
        return on_in(None, env.as_deref());
    }
    let doc = match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => Some(doc),
        _ => None,
    };
    on_in(doc.as_ref(), None)
}

/// Whether the gate is on, given the settings file (`doc`) and [`SWITCH_ENV`] (`env`): the env
/// wins when it says on or off; else the [`SETTING`]; else off.
pub(crate) fn on_in(doc: Option<&serde_json::Value>, env: Option<&str>) -> bool {
    match env.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("1" | "on" | "true" | "yes") => return true,
        Some("0" | "off" | "false" | "no") => return false,
        _ => {}
    }
    doc.and_then(|d| crate::user_settings::value(d, SETTING))
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
}

/// The forms of a decision handed to the person, plus the wrap_up shapes: a choice list and a
/// bare yes/no imperative.
static DECISION: LazyLock<Option<Regex>> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?i)",
        r"\b(?:should|shall|may) (?:i|we)\b|\bcan i\b",
        r"|(?:^|[.!:)]\s+)should (?:you|it|this|that|the|ci|our)\b",
        r"|(?:^|[,.;:]\s*)(?:do you want|would you like|would you prefer)\b|\b(?:want me to|you'?d (?:rather|prefer))\b",
        r"|\bwhich (?:one|option|of these|do you|would you|should)\b",
        r"|\b(?:ok|okay|fine|good) to\b",
        r"|\b(?:still )?yours to (?:decide|call|pick)\b",
        r"|\bi can\b[^.?\n]{0,120}\bif you(?:'d| would) (?:rather|prefer|like)\b",
        r"|^\s*(?:choices?|options?)\s*:",
        r"|\b(?:approve|sign off on)\b",
        r"|^\s*(?:merge|land|ship|open|revert|restart|retry|rerun|proceed|go ahead|continue|keep",
        r"|switch|enable|disable|turn (?:on|off)|flip|roll (?:back|out)|deploy|push|close|start",
        r"|stop|cancel|use|pick|move|wait)\b[^?\n]{0,160}\?",
    ))
    .ok()
});

/// What only the person can or should decide: irreversible, money, outward, physical or a
/// credential only they hold.
static THEIRS: LazyLock<Option<Regex>> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?i)",
        r"\[(?:irreversible|money|outward|physical)\]",
        r"|\b(?:delet\w*|eras\w*|wip(?:e|es|ed|ing)|reinstall\w*|purchas\w*|buy\w*|pay(?:s|ing|ment)?",
        r"|refund\w*|subscri\w*|invoice\w*|spend\w*)\b",
        r"|\b(?:can'?t|cannot) be undone\b|\birreversibl\w*|\bpermanent(?:ly)?\b|\bforce[- ]push\w*",
        r"|\b(?:publicly|public post|announce\w*|tweet\w*)\b",
        r"|\b(?:physical\w*|plug\w*|unplug\w*|cable|power[- ]cycle|press(?:ing)? the|hold(?:ing)? the",
        r"|at the office|in person|on your (?:phone|mac|desk)|touch ?id|face ?id|password|passcode",
        r"|2fa|one-time code|verification code|sign(?:ed|ing)? in|log(?:ged|ging)? in|cookies?)\b",
    ))
    .ok()
});

/// The refusal for `ask`, when it hands the person a decision that is the agent's to make.
/// A pattern that does not compile (a test guards it) never refuses: the ask is drawn.
pub(crate) fn refusal(ask: &str) -> Option<&'static str> {
    let (Some(decision), Some(theirs)) = (DECISION.as_ref(), THEIRS.as_ref()) else {
        return None;
    };
    (decision.is_match(ask) && !theirs.is_match(ask)).then_some(REFUSAL)
}

/// Both patterns compile (the gate's own test).
#[cfg(test)]
pub(crate) fn compiles() -> bool {
    DECISION.is_some() && THEIRS.is_some()
}
