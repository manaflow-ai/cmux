//! Part of `Hub`; see `hub/mod.rs`. A wake onto a cold, large chat costs little, and many small
//! messages cost one turn.
//!
//! Leo, 2026-11-24, on "each wake re-reads the session's whole context without the cache": "clearly
//! we need to probably compact before recieving messages sometimes. oh yeah, and not just
//! batching, but intervals to assist in batching. well, that's the inbox anyways..."
//!
//! On 2026-11-24 01:50Z about 70 stopped chats were woken every ~11 minutes; of 31 running, 16 were
//! woken by an inbox notice and most of the rest by a background task's end. Every such wake of a
//! chat idle past its prompt cache's lifetime reads its whole context uncached.
//!
//! - **Intervals.** An idle chat whose prompt cache lapsed (`_meta.acpmux.cacheExpiresAt` of its
//!   last `usage_update`, else [`NO_EXPIRY_TTL_MS`] after its last turn ended) opens one batch per
//!   idle stretch: the inbox's notice (`inbox.rs` `inbox_review`) and another agent's message the
//!   queue gathers (`agent_gather.rs`: a background task's end, a lane report, a cross-host
//!   message) wait until the batch's deadline, and go in as one turn (`digest.rs` `take_joined`:
//!   an inbox notice takes the agent messages queued behind it). The window ([`window_ms`]) is
//!   [`MIN_WINDOW_MS`] for a chat just gone cold and grows to [`MAX_WINDOW_MS`] with its context
//!   (full at [`SIZE_FULL_TOKENS`]) or with how long it has been cold (full at [`COLD_FULL_MS`]),
//!   whichever is more. A warm chat keeps the 2 s burst window: its cache makes a wake cheap.
//!   A block, a question and a fire notice still wake at once, and the person's prompt never waits.
//! - **Compact before delivery.** When a batch opens on a Claude Code chat whose context is at
//!   least the compaction line ([`DEFAULT_COMPACT_ABOVE_TOKENS`], above the break-even, unless
//!   `agents.coldWake.compactAboveTokens` or [`ENV_COMPACT_ABOVE`] says otherwise), acpmux first
//!   tries context surgery (`surgery.rs`: old tool output masked in a copy of the transcript, no
//!   model call) when masking alone takes it under that line ([`surgery_suffices`]); the batch then goes in to the resumed copy with no
//!   `/compact`. Otherwise (surgery off, refused or failed) it runs `/compact` at once ([`KIND`]),
//!   so the compaction's time hides in the window, and the batch goes in after it ends, into the
//!   compacted context. The compaction reads the cold context once; the batch's turn and every
//!   turn after it read the summary. Nothing steers into the compaction's turn.
//!
//! Tuning: every knob is a setting and an environment variable of the daemon, the variable winning
//! ([`Knobs`]; the table is in the crate's README, "Tuning compaction").
//!
//! - **Every wake source.** Leo, 2026-11-24: "well im saying maybe for other things possibly...?
//!   idk. / and reading and writing to forums/slack could be there too potentially". Whatever
//!   wakes an idle chat on another's behalf joins the one window: the inbox's notices, and every
//!   prompt that names another agent (`PromptOptions::agent`: a background task's end, a disk
//!   budget notice, a goal's notice, a lane's report, a task's result, a suggested task's result,
//!   a watch's wake, a cross-host message). What stays immediate: a block, a question, a fire
//!   notice, the person's own prompt (a Cloud trigger's too), a chat's first work, a cut turn's
//!   continuation and a goal's continuation (each runs alone, right after its turn, warm).
//!   A time watch's wake (`watch_timers.rs`) is an alarm the chat set for that time, so it keeps
//!   only the burst window ([`due_wake`]): held for a 300 s batch, four alarms due 13:40Z to
//!   15:05Z fired at 17:54:43 when their machine came back and started their turn at 17:59:47.
//! - **Outside producers** (a forum or Slack bridge, a CI notifier run from a timer) join it with
//!   `acpmux send SESSION --gather --from NAME` (or `--notice ... --sender NAME`), which sends
//!   [`GATHER_META`]: a named sender's message that waits for the chat's batch. The daemon
//!   refuses one that could not wait ([`gather_refusal`]): no named sender (the owner's own
//!   terminal send, the person's prompt), a block or a question, a fire notice, or a send that
//!   asks to wake at once (`--interrupt`, `--now`, `--wait`).
//!
//! The detector is `acpmux::hub::cold_wake` in the daemon's log:
//! `cold wake batch opened` (with the window, the context and how long it was cold) and
//! `cold wake compaction`, and the handbook's "a cold wake re-reads the whole context" page.

use super::*;

/// `_meta.acpmux.gather` (`acpmux send --gather`, module docs): an outside producer's message
/// that waits for the chat's batch instead of waking it at once.
pub const GATHER_META: &str = "gather";

/// `_meta.acpmux.watchDueAt` of a time watch's wake (`watch_timers.rs` `fire_timers`), kept in
/// its provenance as [`DUE_AT`]: the time the chat asked to be woken at.
pub(crate) const WATCH_DUE_AT_META: &str = "watchDueAt";

/// The provenance key a time watch's wake carries ([`stamp_due`]).
pub(crate) const DUE_AT: &str = "dueAt";

/// `provenance` with the due time of the time watch whose wake `params` is ([`DUE_AT`]); as it
/// was for every other prompt.
pub(crate) fn stamp_due(provenance: Option<Value>, params: &Value) -> Option<Value> {
    let due = params.pointer("/_meta/acpmux/watchDueAt").and_then(Value::as_u64);
    match (provenance, due) {
        (Some(Value::Object(mut p)), Some(due)) => {
            p.insert(DUE_AT.into(), json!(due));
            Some(Value::Object(p))
        }
        (p, _) => p,
    }
}

/// Whether a prompt is a time watch's wake ([`stamp_due`]): it never waits for a cold batch
/// (module docs), only the burst window every agent message waits.
pub(crate) fn due_wake(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get(DUE_AT)).and_then(Value::as_u64).is_some()
}

/// The explicit batch request kept with the sender's provenance in the inbox journal.
pub(super) fn requested(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get(GATHER_META)) == Some(&Value::Bool(true))
}

/// What a `--gather` send would do that a batch cannot wait for, as the refusal the daemon
/// answers it with; None when it joins the window. `agent` is whether it names another sender
/// (else it is the person's own prompt), `fire` whether it is a fire notice, and `wakes_now`
/// whether it asks to wake at once (`interrupt`, `steerNow`, `wakeOrFail`).
pub(crate) fn gather_refusal(
    agent: bool,
    class: Option<crate::prompt_class::PromptClass>,
    fire: bool,
    wakes_now: bool,
) -> Option<RpcError> {
    use crate::prompt_class::PromptClass;
    let why = if !agent {
        "it names no sender: add --from NAME (or ACPMUX_FROM, or --notice --sender NAME)"
    } else if matches!(class, Some(PromptClass::Block | PromptClass::Question)) {
        "a block or a question wakes the chat at once: send it without --gather"
    } else if fire {
        "a fire notice wakes the chat at once: send it without --gather"
    } else if wakes_now {
        "it asks to wake the chat at once (--interrupt, --now or --wait): drop that or --gather"
    } else {
        return None;
    };
    Some(
        RpcError::invalid_params(format!("send.gather_refused: {why}"))
            .with_data(json!({"reason": "send.gather_refused"})),
    )
}

/// The provenance kind of the compaction a cold batch runs first.
pub(crate) const KIND: &str = "cold_wake_compact";
/// Its prompt id's prefix: the inbox steers nothing into its turn.
pub(crate) const COMPACT_ID_PREFIX: &str = "cold-wake-compact-";
/// The shortest batch window of a cold chat.
pub(crate) const MIN_WINDOW_MS: u64 = 60_000;
/// The longest batch window of a cold chat.
pub(crate) const MAX_WINDOW_MS: u64 = 5 * 60_000;
/// The context at which the window is longest.
pub(crate) const SIZE_FULL_TOKENS: u64 = 200_000;
/// How long cold a chat is when its window is longest.
pub(crate) const COLD_FULL_MS: u64 = 30 * 60_000;
/// The context below which a cold chat opens no batch: re-reading it uncached costs little, so
/// its wakes go in as before (a chat with no usage reported yet included).
pub(crate) const MIN_BATCH_TOKENS: u64 = 20_000;
/// What a cold `/compact` costs on top of the context it reads uncached, in input-equivalent
/// tokens (input 1x, cache read 0.1x, 1 h cache write 2x, output 5x): about 3.3K of summary
/// output at 5x, about 10K of prefix rewrite and about 19.5K of post-compaction rewrite at 2x,
/// fitted to real Claude Code turns at 99K and 218K of context (2026-11-25).
pub(crate) const COLD_COMPACT_OVERHEAD_TOKENS: u64 = 76_000;

/// What a wake of a cold chat with `context` tokens costs when it compacts first: the
/// compaction reads the context uncached, plus [`COLD_COMPACT_OVERHEAD_TOKENS`].
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) const fn cold_compact_cost(context: u64) -> u64 {
    context + COLD_COMPACT_OVERHEAD_TOKENS
}

/// What the same wake costs without compacting: the whole context rewritten into the 1 h cache,
/// at 2x.
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) const fn plain_wake_cost(context: u64) -> u64 {
    2 * context
}

/// The context from which a cold batch compacts first, by default. Break-even model: a cold
/// compaction costs about context + 76K ([`cold_compact_cost`]), a plain wake about 2x the context
/// ([`plain_wake_cost`]), so compacting pays on the wake itself only above about 76K. The first
/// default, 50K, came from three observed batch sizes (75.9K, 85.3K, 89.2K) with no such model:
/// there a cold compaction costs about 126K against a 100K plain wake, about 26K lost per wake.
/// At 100K it saves about 20% (measured 16% at 99K, 29% at 218K). The test
/// `the_default_line_sits_above_the_break_even` keeps the default where compacting pays. `agents.coldWake.compactAboveTokens`
/// (or [`ENV_COMPACT_ABOVE`]) moves it within [`COMPACT_ABOVE_RANGE`] (Leo, 2026-11-25: "if we
/// know for a fact 50k is beter, if people can adjust it, fine. else, fix forward").
pub(crate) const DEFAULT_COMPACT_ABOVE_TOKENS: u64 = 100_000;
/// The range the compaction line is clamped to.
pub(crate) const COMPACT_ABOVE_RANGE: (u64, u64) = (10_000, 500_000);
/// Settings > General > Prompt Cache: batch a cold chat's wakes on an interval (off by default).
pub const SETTING_ENABLED: &str = "agents.coldWake.enabled";
/// And compact a large cold chat before its batch goes in (off by default, like batching; Leo,
/// 2026-11-26: "only do it for our personal fleet situation").
pub const SETTING_COMPACT: &str = "agents.coldWake.compact";
/// The context (tokens) from which a cold batch compacts first ([`DEFAULT_COMPACT_ABOVE_TOKENS`]).
pub const SETTING_COMPACT_ABOVE: &str = "agents.coldWake.compactAboveTokens";
/// `0|1` in the daemon's environment: [`SETTING_ENABLED`], whatever the settings file says.
pub const ENV_ENABLED: &str = "ACPMUX_COLD_WAKE";
/// `0|1`: [`SETTING_COMPACT`], whatever the settings file says.
pub const ENV_COMPACT: &str = "ACPMUX_COLD_WAKE_COMPACT";
/// A token count: [`SETTING_COMPACT_ABOVE`], whatever the settings file says.
pub const ENV_COMPACT_ABOVE: &str = "ACPMUX_COLD_COMPACT_ABOVE_TOKENS";

/// The cold wake's knobs as the daemon reads them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Knobs {
    /// Batch a cold chat's wakes.
    pub enabled: bool,
    /// Compact a large cold chat first (needs `enabled`).
    pub compact: bool,
    /// The context from which it compacts first.
    pub compact_above: u64,
}

/// An on/off environment value: `1|true|on` or `0|false|off`; anything else (or unset) says
/// nothing and the settings file decides.
pub(crate) fn env_flag(value: Option<&str>) -> Option<bool> {
    match value?.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "on" | "yes" => Some(true),
        "0" | "false" | "off" | "no" => Some(false),
        _ => None,
    }
}

/// The knobs as `doc` (the settings file) and `env` (the daemon's environment) have them, the
/// environment winning. A missing key, file or an unreadable file is the default: off (Leo,
/// 2026-11-26: "we ought to not make jcmux/acpmux so opinionated with compacition. only do it for
/// our personal fleet situation"; our fleet turns both on in its own settings), at
/// [`DEFAULT_COMPACT_ABOVE_TOKENS`]; compacting first needs batching on; a line out of
/// [`COMPACT_ABOVE_RANGE`] is clamped to it, and a non-number is the default.
pub(crate) fn settings_with(doc: Option<&Value>, env: impl Fn(&str) -> Option<String>) -> Knobs {
    let get = |key: &str| doc.and_then(|d| crate::user_settings::value(d, key));
    let flag = |key: &str, var: &str| {
        env_flag(env(var).as_deref())
            .or_else(|| get(key).and_then(|v| v.as_bool()))
            .unwrap_or(false)
    };
    let enabled = flag(SETTING_ENABLED, ENV_ENABLED);
    let compact = enabled && flag(SETTING_COMPACT, ENV_COMPACT);
    let from_env = env(ENV_COMPACT_ABOVE).and_then(|v| v.trim().parse::<f64>().ok());
    let line = from_env
        .or_else(|| get(SETTING_COMPACT_ABOVE).and_then(|v| v.as_f64()))
        .filter(|n| n.is_finite())
        .map_or(DEFAULT_COMPACT_ABOVE_TOKENS, |n| {
            n.clamp(COMPACT_ABOVE_RANGE.0 as f64, COMPACT_ABOVE_RANGE.1 as f64) as u64
        });
    Knobs { enabled, compact, compact_above: line }
}

/// The knobs from the settings file alone, the environment unset.
#[cfg(test)]
pub(crate) fn settings(doc: Option<&Value>) -> Knobs {
    settings_with(doc, |_| None)
}

#[cfg(test)]
thread_local! {
    /// The knobs a test thread runs with, whatever the settings file says (batching is off by
    /// default; a `#[tokio::test]` runs on one thread).
    pub(crate) static KNOBS_FOR_TEST: std::cell::Cell<Option<Knobs>> =
        const { std::cell::Cell::new(None) };
}

fn read_settings() -> Knobs {
    #[cfg(test)]
    if let Some(knobs) = KNOBS_FOR_TEST.with(std::cell::Cell::get) {
        return knobs;
    }
    let env = |var: &str| std::env::var(var).ok();
    match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => settings_with(Some(&doc), env),
        _ => settings_with(None, env),
    }
}

/// A chat whose usage names no cache expiry is cold this long after its last turn ended (the
/// prompt cache's default lifetime).
pub(crate) const NO_EXPIRY_TTL_MS: u64 = 5 * 60_000;

/// How long the chat of `meta` has been cold at `now` (unix ms), and its context's tokens; None
/// while its cache is warm, nothing says when it lapses (no turn ended yet), or its context is
/// under [`MIN_BATCH_TOKENS`].
pub(crate) fn coldness(meta: &SessionMeta, now: u64) -> Option<(u64, u64)> {
    let usage = meta.usage.as_ref();
    let expires = cache_expires_at(meta)?;
    let cold = now.checked_sub(expires).filter(|c| *c > 0)?;
    let tokens = usage.and_then(|u| u.get("used")).and_then(Value::as_u64).unwrap_or(0);
    (tokens >= MIN_BATCH_TOKENS).then_some((cold, tokens))
}

/// When the chat's prompt cache lapses: its last `usage_update`'s `cacheExpiresAt`, or
/// [`NO_EXPIRY_TTL_MS`] after its last turn ended, the later of the two; None when neither is
/// known. The inbox's warm hold (`inbox.rs` `WARM_HOLD_MS`) ends by it.
pub(crate) fn cache_expires_at(meta: &SessionMeta) -> Option<u64> {
    let expires = meta
        .usage
        .as_ref()
        .and_then(|u| u.pointer("/_meta/acpmux/cacheExpiresAt"))
        .and_then(Value::as_u64);
    let ended = meta.last_turn.as_ref().and_then(|t| t.get("endedAt")).and_then(Value::as_u64);
    // The later of the two: a turn that ended after the usage that named the expiry (one that
    // reported none) still warmed the cache.
    match (expires, ended.map(|e| e.saturating_add(NO_EXPIRY_TTL_MS))) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (a, b) => a.or(b),
    }
}

/// The batch window of a chat `cold_ms` cold with `tokens` of context (module docs).
pub(crate) fn window_ms(cold_ms: u64, tokens: u64) -> u64 {
    let size = (tokens as f64 / SIZE_FULL_TOKENS as f64).min(1.0);
    let cold = (cold_ms as f64 / COLD_FULL_MS as f64).min(1.0);
    let spread = (MAX_WINDOW_MS - MIN_WINDOW_MS) as f64 * size.max(cold);
    MIN_WINDOW_MS + spread as u64
}

/// Whether a cold batch of a chat with `tokens` of context compacts first, at the compaction line
/// `line` ([`Knobs::compact_above`]).
pub(crate) fn compacts(tokens: u64, line: u64) -> bool {
    tokens >= line
}

/// Whether surgery's dry run (`surgery.rs`, `dryRun: true`) says masking alone takes the chat
/// under `line` ([`Knobs::compact_above`]), the line that sends it to `/compact`: then surgery reaches
/// what the compaction would, with no model call and nothing summarized away. A chat it leaves
/// above the line still needs `/compact`, and surgery on top would only add a harness restart
/// and a second rewritten prefix, so it compacts alone. No estimate (no stored usage) is no.
pub(crate) fn surgery_suffices(dry: &Result<Value, RpcError>, line: u64) -> bool {
    let Ok(dry) = dry else { return false };
    let masked = dry.get("maskedResults").and_then(Value::as_u64).unwrap_or(0);
    let after = dry.get("tokensAfter").and_then(Value::as_u64);
    dry.get("dryRun").and_then(Value::as_bool) == Some(true)
        && masked > 0
        && after.is_some_and(|a| a < line)
}

/// Whether a surgery's answer says it applied: anything else (`applied: false`, an error) keeps
/// the `/compact` a cold batch ran before surgery.
pub(crate) fn surgery_applied(answer: &Result<Value, RpcError>) -> bool {
    answer.as_ref().is_ok_and(|v| v.get("applied").and_then(Value::as_bool) == Some(true))
}

/// Whether a prompt's provenance is a cold batch's compaction.
pub(crate) fn is_own(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str) == Some(KIND)
}

/// Whether a cold batch's compaction (`provenance`) may go ahead of what waits in `session`'s
/// queue: only the batch waits there (another agent's message or the inbox's notice, each of
/// which `goes_in_by_itself`, or what waits aside), never a person's prompt. The batch's own
/// gathered message always waits in the queue (`agent_gather.rs`), so the continuation's "nothing
/// waits" check (`auto_resume.rs` `check_cut`) refused every cold compaction: 15 of 15 on one lane
/// VM over 48 h logged `auto_resume.superseded` and none ran.
pub(crate) fn goes_ahead_of_batch(session: &Session, provenance: Option<&Value>) -> bool {
    is_own(provenance) && session.queue().iter().all(|q| q.aside() || q.goes_in_by_itself())
}

/// Whether the running turn is a cold batch's compaction: nothing steers into it.
pub(crate) fn compaction_runs(session: &Session) -> bool {
    session.turn().is_some_and(|t| t.prompt_id.starts_with(COMPACT_ID_PREFIX))
}

/// A batch's deadline (unix ms), as `Session::cold_batch` holds it.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Batch {
    pub due: u64,
}

impl Session {
    /// Restore under the batch lock on first use, before either scheduling or consuming it.
    /// An urgent first turn after restart must clear the saved deadline even if no inbox
    /// review has hydrated the batch yet. Read current metadata, not an admission snapshot.
    fn restored_cold_batch(&self) -> parking_lot::MutexGuard<'_, Option<Batch>> {
        let mut batch = self.cold_batch.lock().unwrap_or_else(|e| e.into_inner());
        if batch.is_none() {
            *batch = self
                .meta
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .cold_batch_due
                .map(|due| Batch { due });
        }
        batch
    }
}

impl Hub {
    /// The deadline of `session`'s cold batch at `now` (unix ms): the open one, else one opened
    /// now when the chat is cold (and its compaction started, module docs). None while warm.
    /// Never called under the inbox's lock with the batch's lock held after it the other way.
    pub(super) fn cold_batch_due(
        self: &Arc<Self>,
        session: &Arc<Session>,
        meta: &SessionMeta,
        now: u64,
    ) -> Option<u64> {
        let mut batch = session.restored_cold_batch();
        // A batch no turn took for a whole window past its deadline (its messages left) is over.
        if let Some(b) = *batch {
            if b.due.saturating_add(MAX_WINDOW_MS) >= now {
                return Some(b.due);
            }
            *batch = None;
            session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold_batch_due = None;
            // Save the clear even if the newly warm metadata cannot open another batch.
            self.save_meta(session);
        }
        let (cold, tokens) = coldness(meta, now)?;
        // Read once per batch opened, not per message: a cold chat opens one per idle stretch.
        let knobs = read_settings();
        if !knobs.enabled {
            return None;
        }
        let window = window_ms(cold, tokens);
        let due = now.saturating_add(window);
        *batch = Some(Batch { due });
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold_batch_due = Some(due);
        // Persist before spawning compaction: it can finish with usage below the batching
        // threshold, and a restart then has no way to reconstruct this original deadline.
        self.save_meta(session);
        drop(batch);
        tracing::info!(session = %session.id, window_ms = window, tokens, cold_ms = cold, "cold wake batch opened");
        let line = knobs.compact_above;
        if knobs.compact && compacts(tokens, line) {
            let (hub, s) = (self.clone(), session.clone());
            self.scope.spawn_named(
                "cold-wake-compact",
                Box::pin(async move { hub.cold_wake_compact(&s, tokens, line).await }),
            );
        }
        Some(due)
    }

    /// How long another agent's message (`provenance`) about to gather in idle `session` waits
    /// for the chat's cold batch at `now`, before the burst window (`queue.rs`): to the batch's
    /// deadline, opening one when the chat is cold; nothing for a warm chat or a time watch's
    /// wake ([`due_wake`]), which opens none either.
    pub(super) fn cold_batch_wait(
        self: &Arc<Self>,
        session: &Arc<Session>,
        provenance: Option<&Value>,
        now: u64,
    ) -> u64 {
        if due_wake(provenance) {
            return 0;
        }
        self.cold_batch_due(session, &session.meta(), now).map_or(0, |due| due.saturating_sub(now))
    }

    /// A turn started in `session`: its batch went in with it, unless it is the batch's own
    /// compaction, which the batch waits behind.
    pub(super) fn cold_batch_turn_started(&self, session: &Session) {
        let taken = if compaction_runs(session) {
            false
        } else {
            let mut batch = session.restored_cold_batch();
            let taken = batch.take().is_some();
            if taken {
                session.meta.lock().unwrap_or_else(|e| e.into_inner()).cold_batch_due = None;
                // inbox_turn_started runs before writing the prompt to the agent. Keep that
                // ordering durable too: restarting after delivery must not resurrect a batch.
                self.save_meta(session);
            }
            taken
        };
        session.cold_batch_turn.store(taken, Ordering::SeqCst);
    }

    /// `/compact` ahead of a cold batch, if the chat's agent is Claude Code and it may be
    /// compacted now: no turn, nobody typing, no draft, no Web or phone turn last
    /// (`cache_compact.rs`). A message gathering in the queue does not count: it waits for the
    /// batch anyway.
    async fn cold_wake_compact(self: &Arc<Self>, session: &Arc<Session>, tokens: u64, line: u64) {
        if !self.can_compact(session).await {
            return;
        }
        let last = session
            .read_meta(|m| m.last_turn.clone())
            .as_ref()
            .and_then(|t| t.get("turnId").cloned());
        let Some(last) = last.and_then(|t| t.as_str().map(str::to_owned)) else { return };
        if session.turn().is_some() || !self.cold_compact_ready(session) {
            tracing::info!(session = %session.id, tokens, "cold wake compaction skipped: chat busy");
            return;
        }
        let opts = PromptOptions {
            prompt_id: Some(format!("{COMPACT_ID_PREFIX}{}", uuid::Uuid::now_v7())),
            provenance: Some(json!({"kind": KIND})),
            no_queue: true,
            after_turn: Some(last),
            ..PromptOptions::default()
        };
        // Surgery first (`surgery.rs`): it masks old tool output with no model call; `/compact`
        // only when it says no (off, not a stored Claude or Codex conversation, nothing to mask, too
        // little to mask) or fails.
        if self.cold_wake_surgery(session, tokens, line).await {
            self.inbox_review(session);
            return;
        }
        tracing::info!(session = %session.id, tokens, "cold wake compaction");
        let blocks = vec![json!({"type": "text", "text": "/compact"})];
        if let Err(e) = self.prompt_with(session, blocks, "acpmux", false, opts).await {
            tracing::info!(session = %session.id, error = ?e, "cold wake compaction not sent");
        }
        // Its end reviews the inbox (`inbox_turn_ended`); the batch goes in at its deadline.
        self.inbox_review(session);
    }

    /// Context surgery in place of a cold batch's `/compact`: a dry run first, then the real one
    /// when masking alone takes the chat under the compaction line `line`
    /// ([`surgery_suffices`]). True when it applied: the chat resumed on the masked copy and needs no `/compact`. Called
    /// without the turn lock: surgery takes it itself, and refuses a chat mid-turn.
    async fn cold_wake_surgery(
        self: &Arc<Self>,
        session: &Arc<Session>,
        tokens: u64,
        line: u64,
    ) -> bool {
        tracing::debug!(session = %session.id, tokens, "cold wake surgery");
        self.surgery_before_compact(session, line, "cold_wake").await
    }

    /// `cache_compact.rs`'s check but for the queue: no turn holds the lock, no Web or phone turn
    /// was last, nobody is typing and no composer holds unsent text.
    fn cold_compact_ready(&self, session: &Session) -> bool {
        let free = session.turn_lock.try_lock().is_ok();
        let remote = session.floor.last_turn_web.load(Ordering::SeqCst)
            || session.floor.cloud_mobile_turn.load(Ordering::SeqCst);
        let presence = self.presence.snapshot(&session.id);
        let typing = presence.get("participants").and_then(Value::as_array).is_some_and(|people| {
            people.iter().any(|p| p.get("typing").and_then(Value::as_bool) == Some(true))
        });
        let draft = session
            .read_meta(|m| m.composer_draft.as_deref().is_some_and(|d| !d.trim().is_empty()))
            || session.composers.lock().unwrap_or_else(|e| e.into_inner()).any_draft();
        free && !remote && !typing && !draft
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "cold_wake_tests.rs"]
mod tests;
