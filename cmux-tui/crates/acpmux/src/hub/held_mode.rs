//! Part of `Hub`; see `hub/mod.rs`. A chat keeps its permission mode through an agent start that
//! cannot go back to it (cmux#74355).
//!
//! Every start of a chat's agent replays the chat's saved mode (`replay_config`). Before this, an
//! agent that came up without that mode took it from the chat for good: the agent's answer to
//! `session/load` wrote its own start mode over the saved one, the replay was refused and only
//! logged, and the next save kept the agent's mode. An Antigravity chat in Full access whose
//! `agy` answered before its account had loaded (no Auto, so no synthetic `full-access`, and no
//! models) came back in Default on that start and on every one after it, and its picker said
//! Default although nobody had picked it.
//!
//! - A refused replay holds the mode: `SessionMeta::mode_held` keeps it, saved with the chat,
//!   with whether cmux had set it (its `mode_set_by_cmux` mark). The chat's `modes` still say what
//!   the agent runs now, so nothing is approved on a mode the agent does not run.
//! - Every later start replays the held mode instead of the agent's report, and before each
//!   prompt a running agent that now offers it is put in it (`reapply_held_mode`), as a
//!   person's switch is (`set_mode`), with its checks.
//! - Every start holds the chat's mode, with cmux's mark, from the moment it takes the mark
//!   (`fresh_agent`) until its replay gives it back: a start that fails first, or a daemon
//!   restart during it, no longer loses the mark, which let the next start replay the mode as
//!   nobody's and an Antigravity chat's Full access be saved as Auto (cmux#75252).
//! - The hold ends when an agent takes the mode, or when a mode is set on the chat (the person's
//!   pick, a start mode, a policy: `ModeWrite::MarkSetByCmux`), which then wins. A held full-access
//!   mode while `sessions.allowFullAccess` is off is dropped, as a saved one is not replayed.
//!
//! This is the replay's own rule, for every harness: the mode it puts back is one the chat was
//! already in, never a wider one than cmux or the person had set.

use super::*;
use crate::store::HeldMode;

/// The mode a start replays for `saved`: the held mode, else the chat's saved current mode, and
/// whether cmux set it. `last_mark` is the mark the last agent had (`Applied::replay_mark`).
pub(super) fn mode_to_replay(
    saved: &SessionMeta,
    last_mark: Option<&str>,
) -> Option<(String, bool)> {
    // A harness with no declared modes (its mode is only its `mode` option) gets a held mode back
    // with its options, as below; `restore_mode_mark` then gives the mark back from the hold.
    let declared = saved.modes.as_ref().and_then(|m| m.get("currentModeId")).is_some();
    if let Some(held) = saved.mode_held.as_ref().filter(|_| declared) {
        let by_cmux = held.set_by_cmux || last_mark == Some(held.mode.as_str());
        return Some((held.mode.clone(), by_cmux));
    }
    // The declared mode only: a harness whose mode is only its `mode` option gets it back with
    // its options.
    let mode = saved.modes.as_ref()?.get("currentModeId")?.as_str()?.to_owned();
    let by_cmux = last_mark == Some(mode.as_str());
    Some((mode, by_cmux))
}

/// Whether the agent of `meta` offers `mode` now: among its modes, or as the synthetic
/// full-access mode whose stand-in it offers (`start_mode::standin_wire_mode`).
pub(super) fn offers_mode(meta: &SessionMeta, mode: &str) -> bool {
    let family = crate::web_modes::family_of(meta);
    super::start_mode::standin_wire_mode(&family, meta, mode).is_some()
        || super::start_mode::offered_ids(meta).iter().any(|m| m == mode)
}

/// Whether an agent started without the models the chat had: it refused the chat's model, and its
/// answer listed none (no `model` option where the chat had one). An `agy` whose account has not
/// loaded yet answers so, and every prompt then fails "unknown model key ...: model not found",
/// which reads as a model no longer offered although it is (cmux#74355).
pub(super) fn started_without_models(
    saved: &SessionMeta,
    now: &SessionMeta,
    model_refused: bool,
) -> bool {
    let has_model_option = |m: &SessionMeta| {
        m.config_options.as_deref().and_then(Value::as_array).is_some_and(|options| {
            options.iter().any(|o| {
                o.get("id").and_then(Value::as_str) == Some("model")
                    || o.get("category").and_then(Value::as_str) == Some("model")
            })
        })
    };
    model_refused && has_model_option(saved) && !has_model_option(now)
}

/// `data.reason` of a start whose agent came up without its models: retried as a late start is
/// (`start_retry.rs`).
pub(super) const AGENT_UNREADY: &str = "agent_unready";

/// The error of a start whose agent came up without its models.
pub(super) fn agent_unready(harness: &str) -> RpcError {
    RpcError::new(
        -32000,
        format!("{harness} started without its models (its account had not loaded yet)"),
    )
    .with_data(json!({"reason": AGENT_UNREADY, "wait": "agent_start", "retryable": true}))
}

impl Hub {
    /// Puts a just-started agent in `mode`, the chat's mode from before the start; `by_cmux`
    /// gives the mark back with it. A refusal holds the mode for the next start or prompt
    /// (module doc). True when the agent took it.
    pub(super) async fn replay_mode(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        sid: &str,
        mode: &str,
        by_cmux: bool,
    ) -> bool {
        let wire_standin = {
            let meta = session.meta();
            let family = crate::web_modes::family_of(&meta);
            super::start_mode::standin_wire_mode(&family, &meta, mode).map(str::to_owned)
        };
        let _synthetic_guard = (wire_standin.is_some()
            && mode == super::start_mode::SYNTHETIC_FULL_ACCESS_ID)
            .then(|| session.begin_synthetic_full_access());
        let wire = wire_standin.as_deref().unwrap_or(mode);
        match child
            .request(method::SESSION_SET_MODE, json!({"sessionId": sid, "modeId": wire}))
            .await
        {
            Ok(_) => {
                let mut writes = vec![ModeWrite::CurrentMode(json!(mode))];
                if by_cmux {
                    writes.push(ModeWrite::MarkSetByCmux(mode.to_owned()));
                }
                self.write_mode_state(session, writes);
                session.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_held = None;
                true
            }
            Err(e) => {
                tracing::warn!(session = %session.id, "replay mode {mode}: {}; the chat holds it for its next start", e.message);
                session.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_held =
                    Some(HeldMode { mode: mode.to_owned(), set_by_cmux: by_cmux });
                false
            }
        }
    }

    /// Before a prompt: a chat that holds a mode cmux had set, whose running agent offers it now,
    /// is put back in it through `set_mode` (every check a switch passes). A refusal keeps the
    /// hold; a mode it may not have now (full access while the setting is off) is dropped.
    pub(super) async fn reapply_held_mode(self: &Arc<Self>, session: &Arc<Session>) {
        let Some(held) = session.read_meta(|m| m.mode_held.clone()) else { return };
        if super::start_mode::is_full_access(&held.mode) && !self.off_latch().allows_full_access() {
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).mode_held = None;
            self.save_meta(session);
            return;
        }
        if !held.set_by_cmux || !session.read_meta(|m| offers_mode(m, &held.mode)) {
            return;
        }
        if let Err(e) = self.set_mode(session, &held.mode).await {
            tracing::warn!(session = %session.id, "held mode {}: {}", held.mode, e.message);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "held_mode_tests.rs"]
mod tests;
