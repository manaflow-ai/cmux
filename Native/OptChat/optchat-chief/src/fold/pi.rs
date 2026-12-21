//! pi-acp 0.0.33 writes automatic retry progress as anonymous ACP
//! assistant chunks, even when every attempt fails and the prompt
//! returns end_turn. Never turn those notices into Chief's answer.
//! Only the resolved pi-acp executable enables this recognizer.

use serde_json::Value;

#[derive(Debug, Default)]
pub(super) struct Retry {
    pub(super) after: Option<u64>,
    // Keep the last tool boundary across pages. A sentence *before*
    // a tool is progress, even if the adapter reports end_turn.
    pub(super) tool_after: Option<u64>,
    pub(super) spoke_after_tool: bool,
    open: bool,
    awaiting_answer: bool,
    pub(super) sealed: bool,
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
        // pi-acp multiplexes extension notifications and progress
        // through the very same text stream as assistant answers.
        if update
            .and_then(|u| u.pointer("/_meta/piAcp/notify"))
            .is_some_and(Value::is_object)
            || (anonymous
                && (self.awaiting_answer || self.tool_after.is_some())
                && is_progress(text))
        {
            return true;
        }
        if anonymous && is_start(text) {
            self.after.get_or_insert(seq.saturating_sub(1));
            self.open = true;
            self.awaiting_answer = true;
            return true;
        }
        if anonymous && self.open && text == "Retry finished, resuming." {
            self.open = false;
            // Keep the receipt cursor until the terminal record, even
            // if the next answer and its end arrive on different pages.
            return true;
        }
        if !text.trim().is_empty() {
            self.awaiting_answer = false;
            self.spoke_after_tool = true;
        }
        false
    }

    pub(super) fn failure(&self) -> Option<String> {
        // Losing a request is not proof of a particular provider error.
        // Never advertise a cooldown or retry the person's tools from this.
        if self.awaiting_answer {
            Some("Pi retried the request but returned no answer.".to_owned())
        } else if self.sealed && self.tool_after.is_some() && !self.spoke_after_tool {
            Some("Pi finished without an answer after using a tool.".to_owned())
        } else {
            None
        }
    }
}

fn is_progress(text: &str) -> bool {
    matches!(
        text,
        "Context nearing limit, running automatic compaction..."
            | "Automatic compaction finished; context was summarized to continue the session."
            | "Pi input UI request is not supported in ACP yet; cancelling it."
            | "Pi editor UI request is not supported in ACP yet; cancelling it."
    ) || text
        .strip_prefix("Starting queued message. (")
        .and_then(|n| n.strip_suffix(" remaining)"))
        .is_some_and(|n| n.parse::<usize>().is_ok_and(|v| v.to_string() == n))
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

/// Profile names only, from the admission that actually started this
/// turn. A failover can switch the adapter within one ACP session.
/// Do not consult today's catalog when replaying yesterday's events.
#[derive(Debug, Default, serde::Deserialize, serde::Serialize)]
pub(super) struct Routes {
    profiles: std::collections::BTreeSet<String>,
    initial: bool,
    changes: Vec<(u64, bool)>,
}

impl Routes {
    pub(super) fn new(catalog: &Value, executable: &str) -> Self {
        let stock = |exe: &str| {
            std::path::Path::new(exe)
                .file_name()
                .is_some_and(|n| n == "pi-acp")
        };
        let profiles = catalog["harnesses"]
            .as_object()
            .into_iter()
            .flatten()
            .filter_map(|(name, row)| {
                row.pointer("/argv/0")
                    .and_then(Value::as_str)
                    .filter(|exe| stock(exe))
                    .map(|_| name.clone())
            })
            .collect();
        Self {
            profiles,
            initial: stock(executable),
            changes: Vec::new(),
        }
    }

    pub(super) fn restore(value: &str) -> Result<Self, String> {
        if value == "1" {
            return Ok(Self {
                initial: true,
                ..Self::default()
            });
        }
        serde_json::from_str(value).map_err(|_| "invalid Pi adapter history".into())
    }

    fn active(&self, at: u64) -> bool {
        self.changes
            .iter()
            .rev()
            .find(|(seq, _)| *seq <= at)
            .map_or(self.initial, |(_, value)| *value)
    }
}

impl super::TurnFold {
    pub(crate) fn set_profiles(&mut self, catalog: &Value, executable: &str) {
        self.routes = Routes::new(catalog, executable);
        self.pi = self.routes.initial.then(Retry::default);
    }

    pub(crate) fn restore_profiles(&mut self, value: &str) -> Result<(), String> {
        self.restore_routes(Routes::restore(value)?);
        Ok(())
    }

    pub(super) fn restore_routes(&mut self, routes: Routes) {
        self.routes = routes;
        self.pi = self.routes.active(self.last_seq).then(Retry::default);
    }

    pub(super) fn failover(&mut self, to: &str) {
        let active = self.routes.profiles.contains(to);
        if self
            .routes
            .changes
            .last()
            .is_none_or(|(seq, _)| *seq < self.last_seq)
            && active != self.pi.is_some()
        {
            self.routes.changes.push((self.last_seq, active));
        }
        // Switching between Pi profiles is still the same turn. Keep
        // progress, tool boundaries and unanswered retry markers intact.
        if self.routes.active(self.last_seq) {
            self.pi.get_or_insert_with(Retry::default);
        } else {
            self.pi = None;
        }
    }

    pub(crate) fn profile_revision(&self) -> u64 {
        self.routes.changes.last().map_or(0, |(seq, _)| *seq)
    }

    pub(crate) fn profile_write(&self, session: &str) -> optchat_host::StateWrite {
        let value = if self.routes.initial || !self.routes.profiles.is_empty() {
            Some(serde_json::json!(&self.routes).to_string())
        } else {
            None
        };
        (crate::state::pi_key(session), value)
    }
}
