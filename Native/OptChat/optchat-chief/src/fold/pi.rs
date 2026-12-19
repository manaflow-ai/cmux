//! pi-acp 0.0.33 writes automatic retry progress as anonymous ACP
//! assistant chunks, even when every attempt fails and the prompt
//! returns end_turn. Never turn those notices into Chief's answer.
//! Only the resolved pi-acp executable enables this recognizer.

use serde_json::Value;

#[derive(Debug, Default)]
pub(super) struct Retry {
    pub(super) after: Option<u64>,
    open: bool,
    awaiting_answer: bool,
}

impl Retry {
    pub(super) fn notice(&mut self, update: Option<&Value>, text: &str, seq: u64) -> bool {
        let anonymous = update.is_some_and(|u| {
            u.get("messageId").is_none()
                && u.get("_meta").is_none()
                && u.get("content")
                    .and_then(Value::as_object)
                    .is_some_and(|o| o.len() == 2)
        });
        if anonymous && is_start(text) {
            self.after.get_or_insert(seq.saturating_sub(1));
            self.open = true;
            self.awaiting_answer = true;
            return true;
        }
        if anonymous && self.open && text == "Retry finished, resuming." {
            self.open = false;
            if !self.awaiting_answer {
                self.after = None;
            }
            return true;
        }
        if !text.trim().is_empty() {
            self.awaiting_answer = false;
            if !self.open {
                self.after = None;
            }
        }
        false
    }

    pub(super) fn failure(&self) -> Option<String> {
        // Losing a request is not proof of a particular provider error.
        // Never advertise a cooldown or retry the person's tools from this.
        self.awaiting_answer
            .then(|| "Pi retried the request but returned no answer.".to_owned())
    }
}

fn is_start(text: &str) -> bool {
    let Some(parts) = text
        .strip_prefix("Retrying (attempt ")
        .and_then(|s| s.strip_suffix("s)..."))
    else {
        return false;
    };
    let Some((attempts, wait)) = parts.split_once(", waiting ") else {
        return false;
    };
    let Some((at, limit)) = attempts.split_once('/') else {
        return false;
    };
    let number = |s: &str| s.parse::<u32>().ok().filter(|n| n.to_string() == s);
    matches!((number(at),number(limit),number(wait)),(Some(at),Some(max),Some(_)) if at>0 && at<=max)
}
