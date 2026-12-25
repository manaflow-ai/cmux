//! The window lease an acting call claims before it acts ([`crate::leases`]).
//!
//! An acting call on a window another agent session drives is refused before
//! it does anything (it would click and type into that agent's page); the
//! new-window chord is let through. With `wait_ms` it waits for the window
//! instead, woken when the holder's lease ends, so a second agent never polls.
//!
//! A window the call claimed afresh is released again when the policy refuses
//! the call before it acts (not approved, a denied app, look only), so a
//! refused agent never keeps another agent out of a window it never used.
//!
//! Every lease ends when the person takes Computer Use from all agents
//! ([`Engine::revoke_sessions`]).

use std::time::{Duration, Instant};

use serde_json::Value;

use super::{CallContext, Engine, ToolOutput, lock, refusal_caption};
use crate::leases::{self, Claim};
use crate::tools::Tool;

impl Engine {
    /// Claims the window of an acting call. `Err` is the refusal when another
    /// session holds it; `Ok(Some(id))` names a window this call claimed afresh.
    pub(super) fn claim_window(
        &self,
        ctx: &CallContext,
        name: &str,
        tool: &Tool,
        args: &Value,
    ) -> Result<Option<String>, ToolOutput> {
        let Some(window_id) = args.get("window_id").and_then(Value::as_str) else {
            return Ok(None);
        };
        if !tool.acts() || leases::opens_new_window(name, args) {
            return Ok(None);
        }
        let had = self.leases.of_session(&ctx.session).iter().any(|w| w == window_id);
        let wait = args.get("wait_ms").and_then(Value::as_u64).unwrap_or(0);
        let (claim, waited) = if wait == 0 {
            let now = Instant::now();
            (self.leases.claim_at(window_id, &ctx.session, &ctx.label, now), Duration::ZERO)
        } else {
            self.leases.claim_waiting(
                window_id,
                &ctx.session,
                &ctx.label,
                Duration::from_millis(wait),
                || crate::stop::ended().is_some(),
            )
        };
        if let Claim::Held { label, idle } = claim {
            let out = leases::refused(window_id, &label, idle, waited);
            self.write_audit(ctx, name, None, &out);
            self.log_action(ctx, name, window_id, &out);
            return Err(out);
        }
        Ok((!had).then(|| window_id.to_string()))
    }

    /// Releases the window this call claimed afresh when the policy refused
    /// it (`passed` is whether the call passed the policy for an app).
    pub(super) fn release_refused_claim(
        &self,
        fresh: Option<&str>,
        session: &str,
        out: &ToolOutput,
        passed: bool,
    ) {
        if let Some(window_id) = fresh
            && !passed
            && out.code.as_deref().and_then(refusal_caption).is_some()
        {
            self.leases.release(window_id, session);
        }
    }

    /// Every session's grants are revoked (Computer Use turned off, or the
    /// person's Revoke). Discard the cached observations and geometry as
    /// well as the cursors, so the next authorized look is fresh.
    ///
    /// The windows the agents held are free too: none of them works on, and a
    /// lease left behind kept every other agent out for [`leases::IDLE`].
    pub fn revoke_sessions(&self) {
        crate::stop::zoe_sink("REVOKE");
        // First the calls that run: none sends another event into a window that is free again.
        self.stops.revoke_all();
        self.sessions.revoke_all(None);
        // Again for a call that began in between and was let through on a grant that is gone now.
        self.stops.revoke_all();
        self.cursor.end_where(|_| true);
        lock(&self.seen).clear();
        lock(&self.last_display).clear();
        lock(&self.agent_front).clear();
        self.forget_all_session_seen();
        self.leases.release_all();
    }
}
