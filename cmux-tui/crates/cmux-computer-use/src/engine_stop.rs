//! The person's Stop on the engine's side ([`crate::stop`]): one session's, and what a call that
//! runs at a stop answers.

use std::time::Duration;

use serde_json::{Value, json};

use super::{CallContext, Engine, ToolOutput, safe_label, set_key, tools};
use crate::cursor::{CursorEvent, CursorSink};
use crate::desktop::Desktop;
use crate::stop;

impl Engine {
    /// The desktop, for an event of this call: nothing goes out once the
    /// person stopped it, also between its permission check and here.
    pub(super) fn hands(&self) -> Result<&dyn Desktop, ToolOutput> {
        stop::checkpoint(false).map_err(|e| ToolOutput::desktop(&e))?;
        Ok(self.desktop.as_ref())
    }

    /// A pause of this call: the person's Stop ends it, and the call.
    pub(super) fn pause(&self, time: Duration) -> Result<(), ToolOutput> {
        (self.sleep)(time);
        stop::checkpoint(false).map_err(|e| ToolOutput::desktop(&e))
    }

    /// The person stopped this session ([`Self::stop_session`]): the agent
    /// cursor goes red with "Stopped" (then hides on its own) and the cursor
    /// glides nowhere.
    pub fn stop_session(&self, session: &str, label: &str) -> bool {
        let added = self.stops.stop(session);
        if added {
            self.cursor.show(CursorEvent::Refused {
                session: session.to_string(),
                label: safe_label(label),
                at: None,
                reason: stop::STOPPED_CAPTION.to_string(),
                ends: true,
            });
        }
        added
    }

    /// Undoes [`Self::stop_session`]: the session's next call runs.
    pub fn resume_session(&self, session: &str) -> bool {
        self.stops.resume(session)
    }

    pub fn is_stopped(&self, session: &str) -> bool {
        self.stops.is_stopped(session)
    }

    /// The stopped sessions, sorted.
    pub fn stopped_sessions(&self) -> Vec<String> {
        self.stops.list()
    }

    /// A stopped session's call: refused before it does anything (no
    /// retry record, so a resumed agent's retry runs).
    pub(super) fn refuse_stopped(
        &self,
        ctx: &CallContext,
        tool: &tools::Tool,
        name: &str,
    ) -> ToolOutput {
        let out = stop::stopped();
        if tool.acts() {
            self.cursor.show(CursorEvent::Refused {
                session: ctx.session.clone(),
                label: ctx.label.clone(),
                at: None,
                reason: stop::STOPPED_CAPTION.to_string(),
                ends: true,
            });
        }
        self.write_audit(ctx, name, None, &out);
        out
    }

    /// A call the person stopped while it ran ends with the stopped error,
    /// saying whether it acted before its checkpoint. One that ended because
    /// Computer Use was taken from every agent keeps no window either.
    pub(super) fn end_if_stopped(&self, ctx: &CallContext, out: ToolOutput) -> ToolOutput {
        let Some(end) = stop::ended() else { return out };
        if end == stop::End::Revoked {
            self.leases.release_session(&ctx.session);
        }
        if out.code.as_deref() == Some(stop::STOPPED_CODE) {
            return out;
        }
        // A batch's step that was cut off says itself whether it acted.
        let step_acted = out.body.pointer("/stopped_at/acted_before_stop") == Some(&json!(true));
        let acted = !out.is_error && (step_acted || out.body.get("completed") != Some(&json!(0)));
        let mut stopped = end.during_call(acted);
        // A batch says how far it got, and the focus guard's report (a focus it
        // put back) stays with the call.
        for key in ["completed", "of", "stopped_at", "results", "focus"] {
            if let Some(value) = out.body.get(key) {
                set_key(&mut stopped.body, key, value.clone());
            }
        }
        stopped
    }
}

/// Which step stopped a batch, and why.
pub(super) fn stop_entry(index: usize, name: &Value, out: &ToolOutput) -> Value {
    let mut entry = json!({
        "step": index,
        "action": name,
        "code": out.code,
        "reason": out.body.get("error").or_else(|| out.body.get("message")).cloned(),
    });
    // A step the person stopped halfway: the batch's answer needs to know.
    if let Some(acted) = out.body.get("acted_before_stop") {
        set_key(&mut entry, "acted_before_stop", acted.clone());
    }
    entry
}
