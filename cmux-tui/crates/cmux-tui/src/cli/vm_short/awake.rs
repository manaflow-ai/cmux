//! `vm status`'s Awake line: why a running VM is not paused, and until when, in a person's words.
//! The platform says it with fixed words (cmux-platform `AwakeWhy.ts`), and may add new ones.

use serde_json::Value;

/// `why` is a machine read's `awake`; `now` is unix seconds. `None` for an answer that has neither
/// a reason nor an end.
pub(super) fn line(why: &Value, now: i64) -> Option<String> {
    if why.is_null() {
        return Some("not known".to_owned());
    }
    let mut reasons: Vec<String> = Vec::new();
    for word in why.get("reasons")?.as_array()?.iter().filter_map(Value::as_str) {
        let reason = in_words(word);
        if !reasons.contains(&reason) {
            reasons.push(reason);
        }
    }
    let reasons = reasons.join(", ");
    // An end that has passed says nothing: the platform has not decided again yet.
    let until = why
        .get("until")
        .and_then(Value::as_i64)
        .map(|ms| ms / 1000)
        .filter(|end| *end > now)
        .and_then(|end| until(end, now));
    match (until, reasons.is_empty()) {
        (Some(until), true) => Some(format!("until {until}")),
        (Some(until), false) => Some(format!("until {until} ({reasons})")),
        (None, false) => Some(reasons),
        (None, true) => None,
    }
}

/// `15:40` in the person's own time, with the day when it is not within the next half day.
fn until(end: i64, now: i64) -> Option<String> {
    let clock = super::super::stale_app::local_clock(end)?;
    if end - now < 12 * 3600 {
        return Some(clock);
    }
    Some(format!("{} {clock}", super::super::stale_app::local_date(end)?))
}

/// One reason; a word this version does not know is shown as it is.
fn in_words(word: &str) -> String {
    let known = match word {
        "start_grace" => "it just started",
        "post_chat" => "a chat just ended",
        "attached" => "someone was just connected",
        "exec" | "workload" => "a program is running",
        "update" => "cmux is updating on it",
        "warm" | "standby" => "kept ready for you",
        "person" => "set to stay awake",
        "keep_warm" => "an agent asked to keep it awake",
        "rewoken" | "woke" => "it was just woken",
        "breaker" => "automatic pause is held back",
        "not_allowed" => "automatic pause is off",
        "changing" | "changed" | "state" | "state_check" => "a change is under way",
        "no_report" => "it has not reported yet",
        "no_activity" | "no_turns" => "it does not say what runs on it",
        "sessions" => "a chat is working",
        "recent" | "recent_activity" | "owner_window" => "it was used a moment ago",
        "rate_limited" | "refused" | "pause_failed" => "a pause did not work and is tried again",
        other => return super::super::wire::sanitize_remote_text(other),
    };
    known.to_owned()
}
