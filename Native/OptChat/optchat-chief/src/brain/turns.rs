//! The turn loop (section 7): the settle worker, taking the queue into a
//! turn, delivering messages between tool calls (native engine) or
//! stopping the turn for them (acpmux engine), and the turn's end.

use std::sync::Arc;
use std::sync::mpsc::channel;

use optchat_core::Kind;

use super::{
    Brain, Engine, Input, PROGRESS_TICK, Phase, Queued, SETTLE_BOUND, Source, answer_entry,
    reply_key_at,
};
use std::collections::HashSet;
use std::sync::atomic::Ordering;

use crate::acpmux::SessionSpec;
use crate::compactor::is_marker_limit_error;
use crate::prompt::{CacheTtl, input_blocks, input_layout, is_ttl_refused_error};
use crate::state::{Batch, ChildRef, ChildStatus, HostState, Item, PendingTurn};
use crate::turn::{self, Interrupt, TurnOutcome, TurnStart};
use optchat_host::{Appended, NewMessage};

/// The notice for the first stuck view line whose node cannot be built as
/// things stand: a setup error, or a request error the same call repeats on
/// every try (`ErrorClass::permanent`). None when no line is stuck so.
/// A line held by a transient failure that ran out of tries (a session that
/// did not answer under load, a 5xx, an exhausted route) is a quiet wait,
/// logged and retried by the host: no notice. It said "a request error"
/// for such timeouts (https://github.com/manaflow-ai/cmux/issues/36026).
/// `turn_harness` is the harness the Chief's turns run on: a line stuck
/// because that one is not installed is the Set Up card's to show.
pub fn stuck_notice(status: &optchat_host::Status, turn_harness: &str) -> Option<String> {
    stuck_notice_for(status, turn_harness, None)
}

/// [`stuck_notice`], with the compactor's actual harness (`None` for the direct API route):
/// generic sign-in failures only stay quiet when the compactor shares `turn_harness`.
pub fn stuck_notice_for(
    status: &optchat_host::Status,
    turn_harness: &str,
    compactor_harness: Option<&str>,
) -> Option<String> {
    let error = |node: &optchat_core::NodeId| {
        status
            .failures
            .iter()
            .find(|f| f.node == *node)
            .map(|f| f.error.as_str())
    };
    // The turns' own agent missing or signed out is handled by the Set Up / sign-in card, not a memory notice.
    let lasting = |e: &str| {
        !crate::harness_gate::turn_agent_missing(e, turn_harness)
            && !crate::harness_gate::turn_agent_signed_out(e, turn_harness, compactor_harness)
            && (e.starts_with(optchat_host::SETUP_ERROR)
                || optchat_host::error_class(e).is_some_and(|c| c.permanent()))
    };
    let node = status
        .stuck
        .iter()
        .find(|n| error(n).is_some_and(lasting))?;
    let class = match error(node) {
        Some(e) if e.starts_with(optchat_host::SETUP_ERROR) => {
            format!("a {}", optchat_core::cut_at_bytes(e, 240))
        }
        Some(e) => optchat_host::error_class(e).map_or_else(
            || optchat_core::cut_at_bytes(e, 240).to_owned(),
            |c| c.to_string(),
        ),
        None => "no error recorded for it yet".to_owned(),
    };
    Some(format!(
        "The Chief's memory cannot summarize line {} ({class}). Replies go on without that summary; the line stays unsummarized (zoom opens it) until the compactor can build it.",
        node.name()
    ))
}

impl Brain {
    /// Starts a turn worker when idle with something queued.
    pub(super) fn maybe_start_turn(&mut self) {
        // An update asked for a handoff: no new turn starts here; the next
        // host takes the queue.
        if self.handoff_if_idle() {
            return;
        }
        if self.phase != Phase::Idle || !self.queue.iter().any(Queued::wakes) || !self.ready() {
            return;
        }
        // A late refusal belongs ahead of any newer messages. The Codex extension
        // answers separately from the original prompt, including at a turn boundary.
        if !self.steering.is_empty() {
            return;
        }
        // A turn an upstream error cut waits out its backoff first; a new
        // message from a person starts it at once.
        if self
            .resume_at
            .is_some_and(|at| at > std::time::Instant::now())
            && !self
                .queue
                .iter()
                .any(|q| matches!(q.source, Source::Message { .. }))
        {
            return;
        }
        // The turn that starts now takes the cut turn's resume note: its
        // hold (a backoff, or a network cut's wait) is over.
        self.resume_at = None;
        if self.state.stopped_reply.take().is_some() {
            self.save();
        }
        self.phase = Phase::Settling;
        // The bound counts from the first wait for this turn: a wait that
        // starts over (the log changed under it) does not reset it.
        let waiting_since = *self
            .settle_clock
            .get_or_insert_with(std::time::Instant::now);
        self.held_turn_asks.clear();
        self.interrupt = Arc::new(Interrupt::new());
        let trace = self.trace.clone();
        let settle_status = self.settle_status.clone();
        let (chat, agents, tx, log, engine, interrupt, marker_refused) = (
            self.chat.clone(),
            self.agents.clone(),
            self.tx.clone(),
            self.log.clone(),
            self.settings.engine.clone(),
            self.interrupt.clone(),
            self.marker_refused.clone(),
        );
        let (ttl_refused, ttl_stale, session_dir) = (
            self.ttl_refused.clone(),
            self.ttl_stale.clone(),
            self.settings.session_dir.clone(),
        );
        let spawned = std::thread::Builder::new()
            .name("turn".into())
            .spawn(move || {
                // Section 6, as the chief changed it (2026-10-10: a user turn
                // never waits more than SETTLE_BOUND on compaction): the turn waits
                // until every view line is a summary, at most SETTLE_BOUND.
                // Then it starts anyway and reads the lines still building
                // unsummarized (`PLACEHOLDER`, which `zoom` opens); the next
                // turn reads their summaries. A node that cannot be built at
                // all (a setup error, or one that fails every try) is stuck
                // and holds no turn. Every PROGRESS_TICK of waiting,
                // `settle.json` says how far the compactor is (the app's
                // "Organizing Chief history"); a wait shorter than one tick
                // shows nothing.
                let mut deferred = false;
                let settled = loop {
                    let left = SETTLE_BOUND.saturating_sub(waiting_since.elapsed());
                    if chat.settle(None, Some(left.min(PROGRESS_TICK))) {
                        break true;
                    }
                    let status = chat.status();
                    if status.closed || status.fatal.is_some() {
                        break false;
                    }
                    if waiting_since.elapsed() >= SETTLE_BOUND {
                        let failing: Vec<String> = status
                            .failures
                            .iter()
                            .map(|f| format!("{}: {}", f.node.name(), f.error))
                            .collect();
                        log(&format!(
                            "turn starts without {} view line summaries after {}s (still building; failing: {})",
                            status.unbuilt,
                            SETTLE_BOUND.as_secs(),
                            if failing.is_empty() { "none".to_owned() } else { failing.join("; ") }
                        ));
                        deferred = true;
                        break true;
                    }
                    if let Some(settle) = &settle_status {
                        settle.waiting(&status);
                    }
                };
                if let Some(settle) = &settle_status {
                    settle.clear();
                }
                if settled {
                    // Resolve the notice from the current route on the brain
                    // thread. A setting can change while settlement runs.
                    let _ = tx.send(Input::SummaryProgress);
                }
                if !settled {
                    let _ = tx.send(Input::SettleFailed);
                    return;
                }
                let (reply, start) = channel();
                if tx.send(Input::Settled { reply, deferred }).is_err() {
                    return;
                }
                let Ok(Some(start)) = start.recv() else {
                    return;
                };
                let engine = start.engine_override.clone().unwrap_or(engine);
                let outcome = match &engine {
                    Engine::Acpmux => {
                        let progress = |session_id: &str, after: u64| {
                            let _ = tx.send(Input::TurnProgress {
                                key: start.key.clone(),
                                session_id: session_id.to_owned(),
                                after,
                            });
                        };
                        // The reply as it streams, to every client.
                        let draft = |d: crate::draft::Draft| {
                            let _ = tx.send(Input::Draft(Box::new(d)));
                        };
                        // The turn's run record, to the same clients.
                        let run_update = |u: crate::run::RunUpdate| {
                            let _ = tx.send(Input::Run(Box::new(u)));
                        };
                        // How long its session has taken to start, for the app.
                        let starting = |secs: Option<u64>| {
                            if let Some(settle) = &settle_status {
                                settle.starting(secs);
                            }
                        };
                        let outcome =
                            turn::run_with_drafts(&*agents, &chat, &start, &interrupt, &*log, &progress, &trace, &draft, &run_update, &starting);
                        // Claude Code placed all four cache breakpoints
                        // itself: the same turn again without the marker
                        // (the refused request did nothing), and later
                        // turns go without it.
                        let marked = start
                            .blocks
                            .iter()
                            .any(|b| b.get("cache_control").is_some());
                        // The TTL our marks carry in this request.
                        let ours = if start.blocks.iter().any(|b| {
                            b.get("cache_control") == Some(&CacheTtl::OneHour.cache_control())
                        }) {
                            Some(CacheTtl::OneHour)
                        } else {
                            marked.then_some(CacheTtl::FiveMinutes)
                        };
                        let stale = ttl_stale.load(Ordering::SeqCst);
                        let outcome = match (&outcome.error, ours) {
                            // The refusal can be for a later API request.
                            // Changing the key would run the original tools again.
                            _ if outcome.no_replay => outcome,
                            // The API refused our TTL next to Claude Code's.
                            // A pooled session started under the other TTL
                            // (cache.ttl changed since the prewarm): the
                            // same turn once at that TTL. Else the route
                            // takes no 1-hour TTL: the same turn at 5
                            // minutes, and later turns stay at 5 minutes.
                            (Some(e), Some(ttl))
                                if is_ttl_refused_error(e)
                                    && (stale || ttl == CacheTtl::OneHour) =>
                            {
                                let retry = match ttl {
                                    CacheTtl::OneHour => CacheTtl::FiveMinutes,
                                    CacheTtl::FiveMinutes => CacheTtl::OneHour,
                                };
                                if !stale {
                                    ttl_refused.store(true, Ordering::SeqCst);
                                }
                                trace.emit(
                                    "turn.ttl_refused",
                                    serde_json::json!({"turn": start.key, "ttl": retry.as_str()}),
                                );
                                log(&format!(
                                    "turn {}: the API refused the {} cache TTL ({e}); running the turn again at {}{}",
                                    start.key,
                                    ttl.as_str(),
                                    retry.as_str(),
                                    if stale {
                                        " (its session started before cache.ttl changed)"
                                    } else {
                                        ", and later turns go at 5 minutes (set cache.ttl to try 1h again)"
                                    }
                                ));
                                if let Err(e) =
                                    crate::session_dir::set_session_cache(&session_dir, retry, true)
                                {
                                    log(&format!("updating the session's promptCacheTtl: {e}"));
                                }
                                let mut again = start.clone();
                                for block in &mut again.blocks {
                                    if block.get("cache_control").is_some() {
                                        block["cache_control"] = retry.cache_control();
                                    }
                                }
                                again.prompt_id = format!("{}:{}", start.prompt_id, retry.as_str());
                                turn::run_with_drafts(&*agents, &chat, &again, &interrupt, &*log, &progress, &trace, &draft, &run_update, &starting)
                            }
                            (Some(e), _) if marked && is_marker_limit_error(e) => {
                                marker_refused.refused();
                                // The inspector lays this turn out unmarked.
                                trace.emit("turn.unmarked", serde_json::json!({"turn": start.key}));
                                log(&format!(
                                    "turn {}: Claude Code refused the cache_control marker ({e}); running the turn again without it, and the next {} turns go without it",
                                    start.key,
                                    crate::prompt::MARK_RETRY_AFTER
                                ));
                                // Unmarked: Claude Code's own marks again.
                                if let Err(e) = crate::session_dir::set_session_cache(
                                    &session_dir,
                                    ours.unwrap_or(CacheTtl::OneHour),
                                    false,
                                ) {
                                    log(&format!("updating the session's cache settings: {e}"));
                                }
                                let mut again = start.clone();
                                for block in &mut again.blocks {
                                    if let Some(b) = block.as_object_mut() {
                                        b.remove("cache_control");
                                    }
                                }
                                again.prompt_id = format!("{}:unmarked", start.prompt_id);
                                turn::run_with_drafts(&*agents, &chat, &again, &interrupt, &*log, &progress, &trace, &draft, &run_update, &starting)
                            }
                            _ => outcome,
                        };
                        crate::turn::run_after_capacity_waits(outcome, &start, &interrupt, &*log, &trace, |again| {
                            turn::run_with_drafts(&*agents, &chat, again, &interrupt, &*log, &progress, &trace, &draft, &run_update, &starting)
                        })
                    }
                    Engine::Native(native) => {
                        if let Some(old) = start.retire.as_ref() {
                            old.finish(&*agents);
                        }
                        let mailbox = || {
                            let (reply, texts) = channel();
                            let asked = tx.send(Input::Boundary {
                                key: start.key.clone(),
                                reply,
                            });
                            if asked.is_err() {
                                return Vec::new();
                            }
                            texts.recv().unwrap_or_default()
                        };
                        native.run_gated(
                            &chat,
                            &start,
                            &*log,
                            &mailbox,
                            &|| interrupt.is_set(),
                            &|| interrupt.gated(),
                        )
                    }
                };
                let _ = tx.send(Input::TurnEnded {
                    key: start.key,
                    outcome: Box::new(outcome),
                });
            });
        if let Err(e) = spawned {
            (self.log)(&format!("starting a turn failed: {e}"));
            self.phase = Phase::Idle;
        }
    }

    /// The worker settled the view. Between its check and now the brain may
    /// have lost acpmux (the turn would fail at once and consume the queue)
    /// or appended to the log (an orphan's fold), which can leave a view line
    /// unsummarized again; then the queue stays and the wait starts over.
    /// A user turn never waits more than SETTLE_BOUND (1 s) on
    /// compaction (README, Deviations from the spec, Section 6).
    /// `deferred`: the worker waited SETTLE_BOUND and starts the turn with
    /// lines still building (they read as the placeholder).
    pub(super) fn settled(&mut self, deferred: bool) -> Option<TurnStart> {
        if !self.ready() {
            // The next `Up` starts the turn, with a new bound: the wait for
            // acpmux was not a wait on compaction.
            self.phase = Phase::Idle;
            self.settle_clock = None;
            return None;
        }
        // The same check as settle's: an imported line still being built
        // (or a stuck one) does not hold the turn.
        if !deferred && !self.chat.turn_ready() {
            self.phase = Phase::Idle;
            self.maybe_start_turn();
            return None;
        }
        let start = self.take_turn();
        if start.is_none() && self.phase == Phase::Settling {
            self.phase = Phase::Idle;
        }
        start
    }

    /// Section 7 after `settle`: take the queued items of the head item's
    /// conversation (G9: the others wait their turn), render the view BEFORE
    /// logging them, then log each as `user`.
    fn take_turn(&mut self) -> Option<TurnStart> {
        self.hand_off_busy_kept();
        // The conversation of the first item that wakes (a quiet report waits).
        let head = self.queue.iter().find(|q| q.wakes());
        let side = head.or(self.queue.front())?.conversation.clone();
        // An agent cannot share a replacement prompt with the owner.
        // A harness without ask support (Pi) would reject both before
        // seeing the correction. Never promote the report or drop its
        // floor. A logged input stays with the turn that consumed it.
        let owner = self
            .queue
            .iter()
            .any(|q| q.conversation == side && q.is_owner_message());
        let (items, rest): (Vec<Queued>, Vec<Queued>) = self
            .queue
            .drain(..)
            .partition(|q| q.conversation == side && !(owner && q.is_report() && !q.logged));
        self.queue.extend(rest);
        self.turn_from_automation = items.iter().any(super::automations::is_automation_note);
        let conversation = side.clone().or_else(|| self.state.conversation.clone());
        // A saved result for a different conversation can run before
        // the replacement turn. Leave its outstanding relay IDs intact.
        let carried = self.state.carried_in(conversation.as_deref());
        self.agent_fyi_only =
            carried.is_empty() && !items.is_empty() && items.iter().all(Queued::agent_fyi);
        self.scheduled_only =
            self.turn_from_automation && items.iter().all(|item| item.source == Source::Scheduled);
        // The messages, their bookkeeping (floors, children) and the pending
        // turn commit together: a crash leaves all of it or none of it, so a
        // restart never logs a message twice and never loses one.
        let first_id = self.chat.status().messages;
        let session = format!("{}-{first_id}", self.settings.turn_prefix);
        let carried_floor =
            !carried.is_empty()
                && (self.state.carried_needs_approval(&carried)
                    || self.state.awaiting.iter().any(|a| {
                        carried.contains(&a.id) && a.retry_requires_approval.unwrap_or(true)
                    }));
        let mut opening: Vec<Item> = items.iter().map(item).collect();
        if let Some(first) = opening.first_mut() {
            first.requires_approval |= carried_floor;
            // A cut cannot later classify unrelated carried work as a receipt.
            first.agent_fyi &= carried.is_empty();
        }
        // The engine of this turn, read now (engine.rs): a change applies
        // from this turn on and is logged as a note after its messages.
        let engine = self.turn_engine_choice(&items);
        let family = self.family_of(&engine.harness);
        // The cached layout on a Claude harness whose acpmux takes a preset
        // system prompt; else the view and the messages as blocks.
        let engine_override = self.gateway.as_ref().and_then(|gateway| {
            gateway.refresh();
            matches!(
                gateway.route(),
                crate::gateway::GatewayRoute::DirectAnthropic
            )
            .then(|| self.fallback_engine.clone())
            .flatten()
        });
        self.turn_gateway_fallback = engine_override.is_some();
        let (cached, plain_preset) = if engine_override.is_some() {
            (None, None)
        } else {
            self.harness_presets(&engine.harness, family)
        };
        let marker = self.marker_refused.take();
        let ttl = self.turn_cache_ttl();
        // Our marks (spec 5a.2): the `<chat>` header, the frozen view's end and
        // the delta's end (the request's end before the per-turn tail). A marked
        // turn runs Claude Code without its own marks (the API takes 4), so each
        // tool step's tail after our input goes uncached. Claude Code
        // reads the setting at process start, so a turn cannot switch after
        // its first step; tool-heavy work belongs in subagents, which keep
        // Claude Code's marks (decision 2026-10-08).
        // A kept session (Settings::keep_turn_session) runs on Claude Code's
        // own marks: ours would pile up in its history past the API's four.
        let keep = self.settings.keep_turn_session && cached.is_some();
        let mark = cached
            .as_ref()
            .filter(|_| marker && !keep)
            .map(|_| ttl)
            // A session the pool started for an unmarked turn runs Claude
            // Code with its own marks: ours on top would make 5.
            .filter(|_| self.prewarm_ours != Some(false));
        // A different harness can pick up this correction. A stopped
        // answer says nothing about which actions have already run.
        let handoff = (!carried.is_empty()).then(|| {
            format!(
                "The previous answer was interrupted. {}",
                super::recover::CONTINUE
            )
        });
        let mut answers = carried;
        add_answers(&mut answers, self.answers_of(&items));
        // With mixed receipts, an older refused steer can run after a
        // newer one was read. Keep the reply anchored to the newest input
        // and tell the harness the order without replaying the accepted one.
        let delayed = self.order_delayed_answers(side.as_deref(), &items, &mut answers);
        // A new turn: what it saw and posted starts empty (landed_told.rs),
        // before its items are logged.
        self.turn_landed.clear();
        self.turn_posts.clear();
        self.landed_refused = false;
        // The person wrote: the loop guard's hold ends, and what it kept
        // from being told goes in this turn (budget_hold.rs).
        // append_with drives the compactor synchronously. Reserve the
        // interactive budget before even the opening batch is logged.
        self.chat.set_turn_active(true);
        let held_news = self.end_budget_hold(side.as_deref(), &items);
        let Some(done) = self.log_items(&items, move |next, done| {
            next.consume_carried(&answers);
            let first = done.ids.first().copied().unwrap_or(first_id);
            let stamp = done.stamps.first().map(String::as_str).unwrap_or("");
            next.turn = Some(PendingTurn {
                key: reply_key_at(first, stamp),
                conversation,
                session,
                first_id: Some(first_id),
                items: opening,
                answers,
                ..PendingTurn::default()
            });
        }) else {
            self.chat.set_turn_active(false);
            return None;
        };
        let first = done.ids.first().copied().unwrap_or(first_id);
        let key = self
            .state
            .turn
            .as_ref()
            .map(|t| t.key.clone())
            .unwrap_or_default();
        optchat_host::fault("brain:after-turn-log");
        let posted: Vec<String> = items
            .iter()
            .filter_map(|q| match &q.source {
                Source::Message { id, .. } => self.posted.remove(id),
                _ => None,
            })
            .collect();
        // Only messages still queued keep their stamp (a retracted one never
        // reaches a turn).
        let queued: HashSet<&str> = self
            .queue
            .iter()
            .filter_map(|q| match &q.source {
                Source::Message { id, .. } => Some(id.as_str()),
                _ => None,
            })
            .collect();
        self.posted.retain(|id, _| queued.contains(id.as_str()));
        self.first_words = FirstWords::start(
            &key,
            posted.iter().map(String::as_str),
            std::time::Instant::now(),
            chrono::Utc::now(),
        );
        self.set_cursor(self.state.logged_seq);
        if side.is_none() {
            self.set_typing(true);
        }
        self.phase = Phase::Running;
        self.review_turn_asks(&key, false);
        self.reconnected_during_turn = false;
        self.stop_wanted = false;
        self.length_refused = false;
        self.length_refused_send = None;
        self.turn_spawned.clear();
        self.turn_said = false;
        self.tool_stopped = false;
        self.denial_stopped = None;
        // A user message or a report replaces the `until: event` wakes.
        self.drop_event_wakes(
            items
                .iter()
                .any(|i| matches!(i.source, Source::Message { .. } | Source::Spawn(_))),
        );
        let items_sources: Vec<&'static str> =
            items.iter().map(|i| source_name(&i.source)).collect();
        let home = self
            .settings
            .home_view
            .as_ref()
            .and_then(crate::home_view::HomeView::read);
        // The Chief never asks (Lawrence, 2026-10-20). The owner's turns, from
        // this Mac, a paired device or Home, run with the configured policy;
        // a turn that carries another person's text runs with policy `ask`
        // and every local effect it asks for is refused at once
        // (`turn_permission`), with no question to anyone.
        self.turn_ask = carried_floor || items.iter().any(Queued::requires_approval);
        self.last_turn_ask = self.turn_ask;
        // A turn only wake notes started is a wake run (memory.rs): its
        // outcome and cost are recorded, and a cost limit applies.
        let budget = self.begin_wake_run(&items, &key, family == crate::acpmux::Family::Codex);
        self.turn_relay = if self.turn_ask && !carried_floor {
            super::steer::trusted_relays(&items)
        } else {
            None
        };
        if let Some(from) = &self.turn_relay {
            (self.log)(&format!(
                "turn {key}: a trusted agent's message ({from}): it may tell and spawn this Chief's subagents"
            ));
        }
        // Who this turn speaks for (rights_gate.rs): the hook and the audit.
        self.begin_turn_people(&items, &key, carried_floor);
        self.turn_denied.clear();
        self.counted_denials.clear();
        self.repeat_denials = 0;
        self.interrupt.set_gate(self.turn_ask);
        // The Chief's permission mode for an owner turn (cmux#37392). A
        // Claude turn in Manual (Claude Code's `default`) asks before each
        // change, and under approve-all acpmux would answer every ask with
        // allow: it runs under `ask`, so each ask comes to `turn_permission`
        // and is refused (nobody answers a turn session's request).
        let permission_mode =
            (!self.turn_ask).then(|| self.chief_permission_mode(&self.next_engine().2).0);
        let manual = permission_mode == Some("default") && family == crate::acpmux::Family::Claude;
        let policy = if self.turn_ask || manual {
            crate::approval::ASK.to_owned()
        } else {
            self.settings.policy.clone()
        };
        let images: Vec<super::images::TurnImage> = items
            .iter()
            .flat_map(|i| i.images.iter().cloned())
            .collect();
        let image_blocks: Vec<serde_json::Value> = images
            .iter()
            .filter_map(super::images::TurnImage::block)
            .collect();
        self.describe_images(&images);
        // A resume note carries the cut messages' full text (never logged
        // again): it goes in the per-turn tail; every new message is in the
        // delta as it was logged (spec 5a.3).
        let resumes: Vec<String> = items
            .iter()
            .filter_map(|i| match &i.source {
                Source::Resume { cut, .. } => Some(super::recover::resume_prompt(cut)),
                _ => None,
            })
            .collect();
        // The turn's first new entry: an item a failed steer logged already
        // is new too, so it stays in the delta, never in a new view (5a.3).
        let main = self.state.conversation.clone().unwrap_or_default();
        let first_new = items
            .iter()
            .filter(|q| q.logged)
            .filter_map(|q| match q.source {
                Source::Message { seq, .. } => self.chat.logged_id(&format!(
                    "{}#{seq}",
                    q.conversation.as_deref().unwrap_or(&main)
                )),
                _ => None,
            })
            .fold(first_id, u64::min);
        let texts: Vec<String> = items.into_iter().map(|i| i.text).collect();
        // Per-turn state goes after the delta, never in the system prompt and
        // never before a cache mark: the subagents at work now (the reference
        // client's line). Never logged.
        let at_work = self.at_work_line();
        let open_items = self.open_items_block();
        // The person's clock (weekday, time, zone): day words and sleep
        // seconds count from it. After the delta, so it never breaks a cache
        // mark.
        let now = Some(crate::prompt::now_line_here());
        // The memory files' index and standing rules (memory_files.rs): read
        // every turn, so a file saved in the last turn holds in this one.
        // In another person's turn, only the open loops.
        let (memory, memory_seen) = self.turn_memory_block();
        // The Cloud computer the owner attached (engine.json `computer`, read
        // now like the turn's engine): one line, never in the cached prompt.
        let computer = self
            .settings
            .engine_file
            .as_deref()
            .map(crate::engine::load)
            .as_ref()
            .and_then(crate::engine::computer_line);
        // What to check at this turn's start and end (chief_kernel::TURN_CHECKS)
        // and the user's turn-start digest (`chief.turnStart`, turn_start.rs,
        // bounded at 8 s): last, after the delta, so the cached prefix is unchanged
        // and the checks are the newest words the turn reads.
        let checks = Some(format!(
            "<turn-checks>\n{}\n</turn-checks>",
            chief_kernel::TURN_CHECKS.trim()
        ));
        let turn_start = crate::turn_start::block();
        // The person's Home workspace as it is now: after the view, never logged.
        let tail: Vec<String> = now
            .iter()
            .chain(memory.iter())
            .chain(at_work.iter())
            .chain(open_items.iter())
            .chain(held_news.iter())
            .chain(computer.iter())
            .chain(home.iter())
            .chain(resumes.iter())
            .chain(handoff.iter())
            .chain(delayed.iter())
            .chain(turn_start.iter())
            .chain(checks.iter())
            .cloned()
            .collect();
        // Spec 5a: the frozen view and the delta after it (this turn's new
        // messages last), or a new view: optchat-core `turn_input` decides;
        // the host only keeps the record. The engine note goes after, so the
        // input ends with the turn's own messages (the next turn's delta
        // takes the note with this turn's work, in one block).
        let frozen = self
            .state
            .frozen
            .as_ref()
            .and_then(crate::state::FrozenRecord::frozen);
        let (input, delta_end) = self.chat.turn_input(frozen.as_ref(), first_new);
        self.state.frozen = Some(crate::state::FrozenRecord::of(&input.frozen));
        self.save();
        self.note_engine(&engine);
        let view = optchat_host::RenderedView {
            marks: optchat_core::cache_marks(&input.view),
            parts: input.frozen.parts.clone(),
            text: input.view.clone(),
        };
        let view = &view;
        // The previous request's end (the last cut before this one), when
        // this turn kept the frozen view: it gets a mark (see input_layout).
        let prev_end = (!input.rerendered)
            .then(|| {
                input
                    .frozen
                    .cuts
                    .iter()
                    .rev()
                    .find(|c| **c < delta_end)
                    .copied()
            })
            .flatten()
            .and_then(|end| crate::prompt::block_ending_at(&input.delta, end));
        let cached = cached.as_deref();
        let (blocks, system_prompt, preset) = match cached {
            Some(preset) => {
                // Claude Code's own marks take the same TTL: the API refuses
                // a 1h mark after a 5m one. A session the pool started
                // before a cache.ttl change still has the old one.
                self.ttl_stale
                    .store(self.prewarm_ttl.is_some_and(|p| p != ttl), Ordering::SeqCst);
                if let Err(e) = crate::session_dir::set_session_cache(
                    &self.settings.session_dir,
                    ttl,
                    mark.is_some(),
                ) {
                    (self.log)(&format!("updating the session's promptCacheTtl: {e}"));
                }
                let layout = input_layout(
                    &self.settings.system_text,
                    &view.text,
                    &input.delta,
                    prev_end,
                    &image_blocks,
                    &tail.join("\n\n"),
                    mark,
                );
                (layout.blocks, Some(layout.system), Some(preset.to_owned()))
            }
            None => (
                input_blocks(&view.text, &input.delta, &image_blocks, &tail.join("\n\n")),
                None,
                plain_preset,
            ),
        };
        // The kept session, when this turn has the same session shape and
        // keeps the frozen view's prefix: only what it has not read goes to it. The
        // policy is part of the shape: an approve-all session never serves a
        // turn another person started. An `ask` one serves only `ask` turns:
        // one that carries another person's text, or a Manual owner turn,
        // which sets `default` on it again before its prompt (turn.rs).
        let view_identity = view_identity(&input.frozen);
        let kept = self.kept.take();
        let view_prefix = kept.as_ref().map_or(view_identity.as_slice(), |k| {
            common_view_prefix(&k.view_identity, &view_identity)
        });
        let signature = |view_prefix: &[ViewPart]| {
            let base = keep_sig(
                &engine,
                &preset,
                system_prompt.as_deref(),
                view_prefix,
                ttl,
                &policy,
            );
            preview_signature(base, &input.frozen.previews, &input.view)
        };
        let sig = keep.then(|| signature(view_prefix));
        self.state.kept_turn = None;
        let stale = self
            .state
            .kept_session
            .take()
            // A state file written before the atomic reader handoff can
            // name this session twice. Never retire a live follower.
            .filter(|s| !self.state.moved_reports.contains_key(s))
            .filter(|s| kept.as_ref().is_none_or(|k| &k.kept.session != s));
        let reuse = match (&kept, sig) {
            (Some(k), Some(sig))
                if k.sig == sig
                    && first_new >= k.seen_end
                    && k.tokens < KEEP_MAX_TOKENS
                    && self
                        .state
                        .turn
                        .as_ref()
                        .is_some_and(|t| k.conversation == t.conversation) =>
            {
                crate::prompt::delta_from(&input.delta, k.seen_end).and_then(|text| {
                    // A new frozen view can absorb an unseen delivery. The
                    // kept session receives only the delta, never that view.
                    let text = if k.seen_end < input.frozen.front {
                        let prefix =
                            format!("{main}#delivered:{}", crate::pacing::BACKGROUND_REPLY);
                        let mut lines = self
                            .chat
                            .keyed_delta(k.seen_end..input.frozen.front, &prefix)
                            .ok()?;
                        lines.push_str(&text);
                        lines
                    } else {
                        text
                    };
                    let mut blocks = vec![serde_json::json!({"type": "text", "text": text})];
                    blocks.extend(image_blocks.iter().cloned());
                    // The kept session read this memory block last turn:
                    // only a changed block goes again.
                    let tail = tail
                        .iter()
                        .filter(|t| !(memory_seen && Some(*t) == memory.as_ref()))
                        .cloned()
                        .collect::<Vec<_>>()
                        .join("\n\n");
                    if !tail.is_empty() {
                        blocks.push(serde_json::json!({"type": "text", "text": tail}));
                    }
                    Some(turn::Reuse::new(
                        k.kept.clone(),
                        blocks,
                        k.conversation.clone(),
                        self.tx.clone(),
                    ))
                })
            }
            _ => None,
        };
        // The turn thread can log a completed bracket before its report
        // reaches our outbox. Keep the last durable cursor until the first
        // progress receipt, which follows BetweenPrompts on the same sender.
        if reuse.is_some()
            && let Some(k) = &kept
        {
            self.state.kept_session = Some(k.kept.session.clone());
            self.state.kept_turn = Some(k.to_state());
            self.state.pending_reuse.insert(
                k.kept.session.clone(),
                (format!("optchat:{first}"), k.kept.after),
            );
            self.save();
        }
        let retire = match (&kept, &reuse) {
            (Some(k), None) => {
                // A shell started by the model can outlive its prompt
                // without a background_turn until it finishes. Register
                // the reader before the old session can be released.
                let session = k.kept.session.clone();
                let after = k.kept.after;
                let mut reports = super::MovedReports::retiring(k);
                reports.wait_for_prompt = true;
                self.state.moved_reports.insert(session.clone(), reports);
                self.save();
                self.check_moved(&session, after);
                Some(turn::Retiring::new(session, Some(self.tx.clone())))
            }
            _ => stale.map(|session| turn::Retiring::new(session, None)),
        };
        // Compare with the old prefix above, but persist a matching
        // signature and identity for the next comparison. After growth a
        // shorter signature would retire this session one turn too early.
        let next_sig = sig.map(|old| {
            if view_prefix.len() == view_identity.len() {
                old
            } else {
                signature(&view_identity)
            }
        });
        self.keep_pending = next_sig.map(|sig| super::KeepPending {
            key: key.clone(),
            sig,
            view_identity,
            first_unseen: None,
        });
        let image_count = image_blocks.len();
        if self.settings.turn_preset.is_some() && family == crate::acpmux::Family::Claude {
            // The system prompt carries the instructions in the cached
            // layout; the old layout reads them from CLAUDE.md.
            let text = system_prompt
                .is_none()
                .then_some(self.settings.system_text.as_str());
            if let Err(e) = crate::session_dir::set_claude_md(&self.settings.session_dir, text) {
                (self.log)(&format!("updating the session directory's CLAUDE.md: {e}"));
            }
        }
        // How the prompt was laid out, so the inspector can lay it out again
        // from the trace (inspect.rs): the cached layout and its marker, or
        // the view's pieces then the messages.
        let mut layout = if system_prompt.is_some() {
            serde_json::json!({
                "kind": "cached",
                "marker": mark.is_some(),
                "ttl": ttl.as_str(),
            })
        } else {
            serde_json::json!({"kind": "blocks"})
        };
        // The delta by its log range and cuts: the inspector renders it again.
        layout["delta"] = serde_json::json!({
            "front": input.frozen.front,
            "new_from": first_new,
            "end": delta_end,
            "unbuilt": input.frozen.unbuilt.iter().map(|p| p.name()).collect::<Vec<_>>(),
            "previews": input.frozen.previews.iter().map(|p| p.name()).collect::<Vec<_>>(),
            // The cuts this delta was built with (this request's own end is past it).
            "cuts": input.frozen.cuts.iter().filter(|c| **c < delta_end).collect::<Vec<_>>(),
            // The forced block starts this delta was built with.
            "starts": input.frozen.starts.iter().filter(|s| **s <= first_new).collect::<Vec<_>>(),
            "bytes": input.delta.iter().map(String::len).sum::<usize>(),
            "rendered": input.rerendered,
            "prev_end_block": prev_end,
        });
        if !resumes.is_empty() {
            layout["resumes"] = serde_json::json!(resumes);
        }
        layout["images"] = serde_json::json!(image_count);
        if let Some(line) = &now {
            layout["now"] = serde_json::json!(line);
        }
        if let Some(block) = &memory {
            layout["memory_block"] = serde_json::json!(block);
        }
        if let Some(line) = &at_work {
            layout["at_work"] = serde_json::json!(line);
        }
        if let Some(line) = &computer {
            layout["computer"] = serde_json::json!(line);
        }
        if let Some(block) = &home {
            layout["home_workspace"] = serde_json::json!(block);
        }
        // The rest of the tail, in the order it was sent (open items and held
        // news after the subagents-at-work line, the turn-start digest and
        // the turn checks last), so the inspector sends the same bytes again.
        if let Some(block) = &open_items {
            layout["open_items"] = serde_json::json!(block);
        }
        if let Some(block) = &held_news {
            layout["held_news"] = serde_json::json!(block);
        }
        if let Some(block) = &turn_start {
            layout["turn_start"] = serde_json::json!(block);
        }
        if let Some(block) = &checks {
            layout["turn_checks"] = serde_json::json!(block);
        }
        if keep {
            layout["kept"] = serde_json::json!({
                "reuse": reuse.as_ref().map(|r| r.kept.session.clone()),
                "retire": retire.as_ref().map(|old| &old.session),
                "from": kept.as_ref().map(|k| k.seen_end),
            });
        }
        // A kept session that read this memory block last turn did not get it
        // again: the inspector leaves it out of this turn's input.
        if reuse.is_some() && memory_seen && memory.is_some() {
            layout["memory_block_sent"] = serde_json::json!(false);
        }
        if let Some(route) = &self.turn_route {
            self.trace.emit(
                "turn.route",
                serde_json::json!({
                    "turn": key, "tier": route.tier, "model": route.model,
                    "effort": route.effort, "reasons": route.reasons,
                    "family": self.route_family(),
                }),
            );
        }
        self.trace_start(
            &key,
            first,
            view,
            &input.delta,
            &texts,
            &done.ids,
            &items_sources,
            system_prompt.as_deref(),
            layout,
        );
        Some(TurnStart {
            prompt_id: format!("optchat:{first}"),
            session: SessionSpec {
                name: format!("{}-{first}", self.settings.turn_prefix),
                cwd: self.settings.session_dir.clone(),
                harness: engine.harness.clone(),
                policy,
                model: engine.model.clone(),
                effort: engine.effort.clone(),
                preset,
                // The Chief's own name: `MUX_CHIEF_TITLE`, which the app
                // gives each Chief's brain (a rename restarts it).
                tags: {
                    let mut tags = crate::acpmux::turn_tags(
                        &self.settings.chief_id,
                        &self.settings.parent,
                        &self.settings.membership.participant,
                        crate::cli::env("MUX_CHIEF_TITLE").as_deref(),
                    );
                    // The turn is deleted after it: acpmux stamps it, and resolves its name, as
                    // this Chief's stable session (acpmux reply_to.rs).
                    if let Some(title) = &self.settings.chief_inbox {
                        tags.insert(
                            crate::acpmux::REPLY_TO_TAG.to_owned(),
                            super::chief_inbox::name(&self.settings.membership.participant, title),
                        );
                    }
                    tags
                },
                // Only the Chief's own turn gets the seal its `chiefs`
                // tool needs (chief_profile.rs TURN_KEY_ENV).
                env: [(
                    crate::chief_profile::TURN_KEY_ENV.to_owned(),
                    crate::chief_profile::process_turn_seal().to_owned(),
                )]
                .into(),
                fast: self.turn_fast(&engine, family),
                peer: None,
                stop_condition: None,
            },
            blocks,
            system_prompt,
            key,
            limit: self.settings.turn_limit,
            idle_limit: self.settings.turn_idle_limit,
            budget,
            reuse,
            keep,
            retire,
            permission_mode: permission_mode.map(str::to_owned),
            gateway: self.gateway.clone(),
            engine_override,
        })
    }

    /// Logs `items` as `user` entries and, in the same transaction, the
    /// state their bookkeeping leaves (each child's report marked, the read
    /// cursor past every handled message, then `update`). On a failed write
    /// nothing is posted for them and the host stops (the conversation's
    /// cursor stays before them).
    pub(super) fn log_items(
        &mut self,
        items: &[Queued],
        update: impl FnOnce(&mut HostState, &Appended),
    ) -> Option<Appended> {
        // Items logged already (a failed steer on a harness that answers at
        // the turn's end) are not logged again.
        let delivered = items;
        let fresh: Vec<Queued> = items.iter().filter(|q| !q.logged).cloned().collect();
        let items = &fresh[..];
        let main = self.state.conversation.clone().unwrap_or_default();
        let entries: Vec<NewMessage<'_>> = items
            .iter()
            .map(|q| NewMessage {
                key: match q.source {
                    Source::Message { seq, .. } => Some(format!(
                        "{}#{seq}",
                        q.conversation.as_deref().unwrap_or(&main)
                    )),
                    _ => None,
                },
                ..NewMessage::new(Kind::User, &q.text)
            })
            .collect();
        // Take each line's route before marking any result read. A
        // newer assignment in the same batch can reuse the child ID.
        let routes = items
            .iter()
            .map(|item| {
                if !matches!(item.source, Source::Spawn(_)) {
                    return None;
                }
                let conversation = item.conversation.as_ref().unwrap_or(&main).clone();
                let message = self.answers_of(std::slice::from_ref(item)).pop();
                let root = message.as_deref().map(|id| {
                    if conversation == main {
                        self.state.root_of(id)
                    } else {
                        self.state
                            .side_root(&conversation, id)
                            .unwrap_or(id)
                            .to_owned()
                    }
                });
                Some(crate::state::ReportRoute {
                    conversation,
                    message,
                    root,
                })
            })
            .collect::<Vec<_>>();
        let mut next = self.state.clone();
        // Each conversation's floor: every handled seq is logged or needed no
        // log, except what is still queued (other conversations' items wait).
        let handled = self.floor_of(None, self.handled);
        let side_floors: std::collections::BTreeMap<String, u64> = items
            .iter()
            .filter_map(|q| q.conversation.clone())
            .map(|c| {
                let handled = self.side_handled.get(&c).copied().unwrap_or(0);
                let floor = self.floor_of(Some(&c), handled);
                (c, floor)
            })
            .collect();
        let file = &self.file;
        let mut writes = Vec::new();
        let result = self.chat.append_with(&entries, |done| {
            for (&line, route) in done.ids.iter().zip(&routes) {
                if let Some(route) = route {
                    next.report_routes.insert(line, route.clone());
                }
            }
            for item in items {
                if let Source::Child { session_id, floor } = &item.source
                    && let Some(record) = next.children.get_mut(session_id)
                {
                    record.status = ChildStatus::Reported;
                    record.floor = *floor;
                }
                if let Source::Spawn(r) = &item.source {
                    next.spawn_logged(r);
                }
                if let Source::Resume { .. } = &item.source {
                    next.resumes.retain(|r| r.conversation != item.conversation);
                }
                if let Source::Message { seq, id, .. } = &item.source {
                    if let Some(c) = &item.conversation {
                        let saved = next.side.entry(c.clone()).or_default();
                        saved.handled(side_floors[c], id);
                        if *seq > saved.seq {
                            saved.logged_ahead.insert(*seq, id.clone());
                        }
                    } else if *seq > handled {
                        next.logged_ahead.insert(*seq, id.clone());
                    }
                }
            }
            for (c, floor) in &side_floors {
                next.side.entry(c.clone()).or_default().handled(*floor, "");
            }
            next.set_logged_seq(handled);
            update(&mut next, done);
            next.prune_report_routes();
            // Register only accepted input, in the transaction that records
            // its turn. An uncertain steer logs the text without delivery.
            for q in delivered {
                if let Source::Message {
                    report: true, id, ..
                } = &q.source
                    && let Some(turn) = next.turn.as_ref()
                    && turn.answers.contains(id)
                    && let Some(chat) = &turn.conversation
                {
                    next.relay_waiters.insert(id.clone(), chat.clone());
                }
            }
            writes = file.writes(&next);
            writes.clone()
        });
        match result {
            Ok(done) => {
                self.state = next;
                self.file.committed(&writes);
                for item in items {
                    if let Source::Spawn(r) = &item.source {
                        self.trace_report_logged(r, &item.text);
                        if !r.quiet {
                            self.saw_report(r, &item.text);
                        }
                    }
                }
                Some(done)
            }
            Err(e) => {
                (self.log)(&format!("logging a message failed: {e}"));
                self.fatal = Some(format!("the memory stopped writing: {e}"));
                self.phase = Phase::Idle;
                self.chat.set_turn_active(false);
                None
            }
        }
    }

    /// A native turn is between tool calls: eligible inputs are logged as
    /// `user` and delivered (section 7: "Messages the user types mid-run are
    /// delivered at the agent's next tool boundary and logged as `user`").
    pub(super) fn boundary(&mut self, key: &str) -> Vec<serde_json::Value> {
        let current = self.state.turn.as_ref().is_some_and(|t| t.key == key);
        if self.phase != Phase::Running || !current {
            return Vec::new();
        }
        // Like a live steer, a boundary respects conversation order and
        // leaves reports requiring approval for a separate restricted turn.
        // Messages never set the interrupt now; only chief.stop does, and a
        // boundary must not clear it.
        if !self.owner_stopped && !self.tool_stopped && self.denial_stopped.is_none() {
            self.interrupt.clear();
        }
        let items = self.take_live_inputs(self.turn_side().as_deref(), None);
        if items.is_empty() || !self.log_delivered(&items) {
            return Vec::new();
        }
        let images: Vec<super::images::TurnImage> = items
            .iter()
            .flat_map(|i| i.images.iter().cloned())
            .collect();
        let mut blocks: Vec<serde_json::Value> = images
            .iter()
            .filter_map(super::images::TurnImage::block)
            .collect();
        let texts: Vec<String> = items.into_iter().map(|i| i.text).collect();
        blocks.push(serde_json::json!({"type": "text", "text": texts.join("\n\n")}));
        blocks
    }

    /// Logs messages delivered into the running turn as `user`, in its
    /// batches, past the read cursor, with their images described like a
    /// turn's own. False: the write failed (the host stops).
    pub(super) fn log_delivered(&mut self, items: &[Queued]) -> bool {
        if !self.record_turn_input(items) {
            return false;
        }
        let images: Vec<super::images::TurnImage> = items
            .iter()
            .flat_map(|i| i.images.iter().cloned())
            .collect();
        self.describe_images(&images);
        true
    }

    /// Stop preserves these inputs for Continue without starting image work.
    pub(super) fn record_turn_input(&mut self, items: &[Queued]) -> bool {
        self.taint_approval(items);
        self.agent_fyi_only &= items.iter().all(Queued::agent_fyi);
        self.scheduled_only &= items.iter().all(|item| item.source == Source::Scheduled);
        if items.iter().any(super::automations::is_automation_note) {
            self.turn_from_automation = true;
        }
        let at = self.chat.status().messages;
        let batch: Vec<Item> = items.iter().map(item).collect();
        let answers = self.answers_of(items);
        let logged = self.log_items(items, move |next, _| {
            if let Some(turn) = next.turn.as_mut() {
                add_answers(&mut turn.answers, answers);
                turn.mid.push(Batch {
                    at,
                    items: batch,
                    done: true,
                });
            }
        });
        if logged.is_none() {
            return false;
        }
        self.set_cursor(self.state.logged_seq);
        true
    }

    /// A human message arrived during a turn. acpmux: it is steered in at
    /// once; a steer refused or unread past the deadline stops the turn
    /// (`steer.rs`, user 2026-10-21). Native: the engine delivers it after
    /// the next tool results.
    pub(super) fn interrupt_for_newer(&mut self) {
        if self.phase != Phase::Running {
            return;
        }
        if self.uses_acpmux_turn() {
            self.try_steer();
        }
    }

    /// An acpmux turn's session id and fold position, saved so a host that
    /// stops mid-turn folds the rest at the next start.
    pub(super) fn progress(&mut self, key: &str, session_id: String, after: u64) {
        let Some(turn) = self.state.turn.as_mut().filter(|t| t.key == key) else {
            return;
        };
        // The initial reused receipt saves the session for crash recovery.
        // It cannot authorize foreground tools or steering. Only the
        // matching journal start issues the second progress receipt.
        let pending = self.state.kept_session.as_ref() == Some(&session_id);
        let first = turn.session_id.as_ref() != Some(&session_id);
        let admitted = if first { !pending } else { pending };
        if admitted {
            self.state.pending_reuse.remove(&session_id);
            self.state.kept_session = None;
            self.state.kept_turn = None;
        }
        if first || admitted || turn.after != after {
            turn.session_id = Some(session_id);
            turn.after = after;
            self.save();
        }
        // Messages that came before the turn's session existed go in now.
        if admitted && self.phase == Phase::Running && self.uses_acpmux_turn() {
            self.try_steer();
        }
    }

    /// The trace's `turn.start`: what the turn reads, the view's size and
    /// the hash of each cached piece, how much of the previous turn's view
    /// is unchanged, and how long the settle wait took.
    #[allow(clippy::too_many_arguments)]
    fn trace_start(
        &mut self,
        key: &str,
        first: u64,
        rendered: &optchat_host::RenderedView,
        delta: &[String],
        texts: &[String],
        ids: &[u64],
        sources: &[&'static str],
        system: Option<&str>,
        layout: serde_json::Value,
    ) {
        let view = rendered.text.as_str();
        self.turn_clock = Some(std::time::Instant::now());
        // A spawn in this turn gives its subagents this view and the delta
        // after it (the turn's new messages included): its lines are
        // one-message view lines already (`id+1|...`).
        let mut turn_view = view.strip_suffix("</chat>").unwrap_or(view).to_owned();
        for line in delta
            .iter()
            .flat_map(|b| b.lines())
            .filter(|l| !l.is_empty())
        {
            turn_view.push_str(line);
            turn_view.push('\n');
        }
        turn_view.push_str("</chat>");
        self.turn_view = Some(turn_view);
        let settle_ms = self
            .settle_clock
            .take()
            .map(|t| t.elapsed().as_millis() as u64);
        if !self.trace.is_on() {
            return;
        }
        let unchanged = self
            .prev_view
            .as_deref()
            .map(|prev| (crate::trace::common_prefix(prev, view), prev.len()));
        let system_text = system.unwrap_or(&self.settings.system_text);
        self.trace.emit(
            "turn.start",
            serde_json::json!({
                "turn": key,
                "first": first,
                "engine": match self.settings.engine { Engine::Acpmux => "acpmux", Engine::Native(_) => "native" },
                "harness": match self.settings.engine { Engine::Native(_) => "native", Engine::Acpmux => self.turn_engine.as_ref().map_or(self.settings.harness.as_str(), |e| e.harness.as_str()) },
                "message_keys": self.state.turn.as_ref().map(|p| p.items.iter().filter_map(|i| i.id.clone()).collect::<Vec<_>>()),
                "model": self.turn_engine.as_ref().and_then(|e| e.model.clone()),
                "effort": self.turn_engine.as_ref().and_then(|e| e.effort.clone()),
                "tier": self.turn_route.as_ref().map(|r| r.tier),
                "route": self.turn_route.as_ref().map(|r| r.reasons.join(",")),
                "settle_ms": settle_ms,
                "messages": texts.iter().map(|t| self.trace.text(t)).collect::<Vec<_>>(),
                // The log ids of the messages (the prompt's last block).
                "message_ids": ids,
                "sources": sources,
                "layout": layout,
                "view": {
                    "bytes": view.len(),
                    "lines": view.lines().count(),
                    "hash": crate::trace::hash(view),
                    "pieces": crate::trace::pieces(view),
                    // The tree node of each line, oldest first (`id+n`): with
                    // the stored node texts they render this view again.
                    "parts": rendered.parts.iter().map(|p| p.name()).collect::<Vec<_>>(),
                    "unchanged_prefix_bytes": unchanged.map(|u| u.0),
                    "prev_bytes": unchanged.map(|u| u.1),
                },
                "system": {"bytes": system_text.len(), "hash": crate::trace::hash(system_text), "with_view_head": system.is_some()},
            }),
        );
        self.prev_view = Some(view.to_owned());
    }

    /// The cache TTL of this turn on the Claude Code path:
    /// `OPTCHAT_CACHE_TTL`, else the Chief's `cache.ttl`, else 1 hour; 5
    /// minutes once a route refused 1 hour.
    pub(super) fn turn_cache_ttl(&self) -> CacheTtl {
        let ttl = if self.ttl_refused.load(Ordering::SeqCst) {
            CacheTtl::FiveMinutes
        } else {
            self.settings
                .cache_ttl
                .or(self.chief.cache_ttl)
                .unwrap_or(CacheTtl::OneHour)
        };
        // The compactor's nodes follow it.
        self.settings.shared_ttl.set(ttl);
        ttl
    }

    /// This turn's engine: engine.json over the defaults. A harness acpmux
    /// does not know keeps the default harness, and says so.
    /// Whether this turn runs at the fast tier: `speed` fast on a harness
    /// that has it; on another one the turn runs at the default speed and
    /// the log says why.
    fn turn_fast(&self, engine: &crate::engine::TurnEngine, family: crate::acpmux::Family) -> bool {
        let Some(speed) = engine.speed.as_deref() else {
            return false;
        };
        match crate::engine::check_speed(speed, family) {
            Ok(()) => crate::engine::is_fast(Some(speed)),
            Err(reason) => {
                (self.log)(&format!("{reason}; this turn runs at the default speed"));
                false
            }
        }
    }

    fn route_family(&self) -> Option<crate::turn_route::Family> {
        use crate::turn_route::Family;
        if matches!(self.settings.engine, super::Engine::Native(_)) {
            return Some(Family::Native);
        }
        match self.family_of(&self.turn_engine.as_ref()?.harness) {
            crate::acpmux::Family::Claude => Some(Family::Claude),
            crate::acpmux::Family::Codex => Some(Family::Codex),
            crate::acpmux::Family::Other => None,
        }
    }

    fn route_turn(&mut self, items: &[Queued], engine: &mut crate::engine::TurnEngine, on: bool) {
        self.turn_route = None;
        if !on {
            return;
        }
        let Some(family) = self.route_family() else {
            return;
        };
        let table = match crate::turn_route::table() {
            Ok(table) => table,
            Err(error) => {
                (self.log)(&format!("turn routing disabled: {error}"));
                return;
            }
        };
        let signals = crate::turn_route::TurnSignals {
            human_text: items
                .iter()
                .flat_map(|q| match &q.source {
                    Source::Message { .. } => vec![q.text.as_str()],
                    Source::Resume { cut, .. } => cut.iter().map(String::as_str).collect(),
                    _ => Vec::new(),
                })
                .collect(),
        };
        let (tier, reasons) = crate::turn_route::classify(&signals);
        let mut route = crate::turn_route::pick(tier, family, table);
        route.reasons = reasons;
        engine.model = Some(route.model.clone());
        engine.effort = Some(route.effort.clone());
        self.turn_engine = Some(engine.clone());
        self.turn_route = Some(route);
    }

    fn turn_engine_choice(&mut self, items: &[Queued]) -> crate::engine::TurnEngine {
        let (mut engine, unknown, choice) = self.next_engine();
        if let Some(named) = unknown {
            (self.log)(&format!(
                "engine.json names harness {named}, which acpmux does not have; this turn runs on {}",
                engine.harness
            ));
            // A brain the person picked that is not installed: say so in the chat too.
            if let Some(reason) = self
                .settings
                .brains
                .refusal(&named, std::time::Instant::now())
            {
                self.brain_fell_back(&named, &reason);
            }
        }
        // An open-source brain that cannot run a turn now (not installed, or it failed one in
        // the last RETRY_AFTER): another harness answers, and the person sees one note.
        if let Some((from, reason)) = self.brain_stand_in(&mut engine) {
            self.brain_fell_back(&from, &reason);
        } else if self.settings.brains.get(&engine.harness).is_some() {
            // A brain runs the model its home names (the gateway's) unless engine.json names one:
            // the host's default model and effort are the default harness's (a Claude model).
            engine.model = choice.model.clone();
            engine.effort = choice.effort.clone();
        }
        self.turn_spawn_engine = Some(engine.clone());
        // Native turns historically ignore engine.json's model/effort. Keep
        // their configured defaults unless the opt-in router makes a pick;
        // receipts must name the same model the API actually receives.
        if let super::Engine::Native(native) = &self.settings.engine {
            let (model, effort) = native.defaults();
            engine.model = Some(model.to_owned());
            engine.effort = effort.map(str::to_owned);
        }
        self.turn_engine = Some(engine.clone());
        self.route_turn(
            items,
            &mut engine,
            choice.turn_routing.as_deref() == Some("auto"),
        );
        engine
    }

    /// The engine a spawn's subagents take: the running (or last) turn's configured engine,
    /// with its family when that is not the default harness's.
    pub(super) fn spawn_engine(&self) -> Option<crate::subagents::SpawnEngine> {
        let engine = self.turn_spawn_engine.as_ref()?;
        // A turn on an open-source brain spawns its subagents on the default subagent harness:
        // a brain has no subagent preset of its own.
        if self.settings.brains.get(&engine.harness).is_some() {
            return None;
        }
        let family = self.family_of(&engine.harness);
        Some(crate::subagents::SpawnEngine {
            harness: engine.harness.clone(),
            model: engine.model.clone(),
            effort: engine.effort.clone(),
            other_family: (family != self.family_of(&self.settings.harness)).then_some(family),
        })
    }

    /// A harness's family (the default harness is Claude in a brain made
    /// without acpmux's metadata when it has a turn preset).
    pub(super) fn family_of(&self, harness: &str) -> crate::acpmux::Family {
        match self.settings.families.get(harness) {
            Some(f) => *f,
            None if self.settings.families.is_empty() && self.settings.turn_preset.is_some() => {
                if harness == self.settings.harness {
                    crate::acpmux::Family::Claude
                } else {
                    crate::acpmux::Family::from_name(harness.split('-').next().unwrap_or(harness))
                }
            }
            None => crate::acpmux::Family::Other,
        }
    }

    /// Logs an engine change as a note (after the turn's messages, so the
    /// pending turn's positions stay right) and into the trace.
    fn note_engine(&mut self, engine: &crate::engine::TurnEngine) {
        let now = engine.describe();
        let before = self.state.engine.clone();
        if before.as_deref() == Some(now.as_str()) {
            return;
        }
        if let Some(before) = &before {
            let text = format!("engine changed to {now} (was {before})");
            if let Err(e) = self.chat.append(Kind::Note, &text) {
                (self.log)(&format!("logging the engine change failed: {e}"));
            }
            (self.log)(&text);
        }
        self.trace.emit(
            "engine",
            serde_json::json!({"harness": engine.harness, "model": engine.model, "effort": engine.effort, "was": before}),
        );
        self.state.engine = Some(now);
        self.save();
    }

    /// The trace's `turn.end`.
    fn trace_end(&mut self, key: &str, outcome: &TurnOutcome, superseded: bool) {
        let ms = self
            .turn_clock
            .take()
            .map(|t| t.elapsed().as_millis() as u64);
        // The turn's cost against its people (rights_gate.rs), trace or not.
        self.end_turn_spend(outcome.stats.cost);
        if !self.trace.is_on() {
            return;
        }
        let s = &outcome.stats;
        let first_words = self.first_words.ms(key);
        // Who ended a cancelled turn: the Chief itself (`stop`, `sleep`, after
        // it replied by send), the owner, or neither (a lost session).
        let by_chief = self.tool_stopped || self.denial_stopped.is_some();
        // An accepted tool stop owns the outcome even if the harness's
        // normal completion wins the race with the cancellation request.
        let status = if superseded {
            "superseded"
        } else if outcome.refused && outcome.reply.is_none() {
            "refused"
        } else if by_chief {
            "stopped"
        } else if outcome.cancelled && self.owner_stopped {
            "owner_stopped"
        } else if outcome.cancelled {
            "cancelled"
        } else if outcome.error.is_some() {
            "error"
        } else {
            "ok"
        };
        self.trace.emit(
            "turn.end",
            serde_json::json!({
                "turn": key,
                "ms": ms,
                "status": status,
                "harness": self.turn_engine.as_ref().map(|e| e.harness.clone()),
                "model": self.turn_engine.as_ref().and_then(|e| e.model.clone()),
                // What actually answered (the harness's own report): the
                // Chief card and the phone show this, never the guess above.
                "served_model": s.served_model,
                "effort": self.turn_engine.as_ref().and_then(|e| e.effort.clone()),
                "tier": self.turn_route.as_ref().map(|r| r.tier),
                "route": self.turn_route.as_ref().map(|r| r.reasons.join(",")),
                // A turn the Chief or the owner stopped ended as asked: no error.
                "error": outcome
                    .error
                    .as_deref()
                    .filter(|_| !matches!(status, "stopped" | "owner_stopped"))
                    .map(|e| self.trace.text(e)),
                "reply": outcome.reply.as_deref().map(|r| self.trace.text(r)),
                "first_usage": s.first.as_ref().map(crate::trace::usage),
                "usage": s.totals.as_ref().map(|(u, _)| crate::trace::usage(u)),
                "usage_scope": s.totals.as_ref().map(|(_, scope)| *scope),
                "cost_usd": s.cost,
                "requests": s.requests,
                "tools": s.tools,
                "tool_errors": s.tool_errors,
                // Time to first token (parity item 10): the session's start,
                // then the first request's first token.
                "start_ms": s.start_ms,
                "ttft_ms": s.ttft_ms,
                // The model route's share of ttft_ms: the first request's
                // time to its message_start.
                "headers_ms": s.headers_ms,
                // What the person waits for: their message posted (and the
                // turn's start) to the first reply draft on screen.
                "first_draft_ms": first_words.first_draft,
                "posted_to_start_ms": first_words.posted_to_start,
                "posted_to_first_draft_ms": first_words.posted_to_first_draft,
                // What answered (harness_gate): the engine panel reads these.
                "harness_profile": outcome.harness.as_ref().map(|h| h.profile.as_str()),
                "harness_kind": outcome.harness.as_ref().map(|h| h.kind.as_str()),
                "harness_argv0": outcome.harness.as_ref().map(|h| h.argv0.as_str()),
                "harness_refused": outcome.refused,
            }),
        );
    }

    /// The engine a turn (or the prewarm of the next one) takes when `engine` names an
    /// open-source brain that cannot run now: the stand-in harness (never a brain) with its own
    /// model and effort. Answers the brain and why, or None when `engine` stays.
    pub(super) fn brain_stand_in(
        &mut self,
        engine: &mut crate::engine::TurnEngine,
    ) -> Option<(String, String)> {
        let reason = self
            .settings
            .brains
            .refusal(&engine.harness, std::time::Instant::now())?;
        let to = self.brain_fallback_harness();
        let from = std::mem::replace(&mut engine.harness, to);
        if engine.harness == self.settings.harness {
            engine.model = self.settings.model.clone();
            engine.effort = self.settings.effort.clone();
        } else {
            engine.model = None;
            engine.effort = crate::effort::turn_effort(None, self.family_of(&engine.harness));
        }
        Some((from, reason))
    }

    /// The harness that answers for a brain that cannot (brain_home::BrainTurns::fallback_harness).
    fn brain_fallback_harness(&self) -> String {
        self.settings
            .brains
            .fallback_harness(&self.settings.harness, &self.settings.families)
    }

    /// A turn on brain harness `from` runs on another harness: one note per brain while the host
    /// runs (a new note once the brain ran a turn again), and the fallback in
    /// `brains/state.json` (`chief brains`).
    fn brain_fell_back(&mut self, from: &str, reason: &str) {
        let Some(brain) = self.settings.brains.get(from).map(|b| b.brain) else {
            return;
        };
        let to = self.brain_fallback_harness();
        (self.log)(&format!(
            "turn on brain {from} falls back to {to}: {reason}"
        ));
        if let Some(root) = &self.settings.brains.root {
            crate::brain_home::record_fallback(root, brain.family, &to, reason, super::now_ms());
        }
        let epoch = self.settings.brains.ran_ok(from);
        self.notice(
            format!("brain-fallback:{from}:{epoch}"),
            crate::brain_home::fallback_note(brain, &to, reason),
        );
    }

    /// Whether `outcome`, a turn on an open-source brain, failed with nothing to show for a
    /// reason of the brain's own: the brain is marked failed (brain_home::RETRY_AFTER), so the
    /// turn runs again on the stand-in harness. Not for a stop, a superseded or stale turn, an
    /// orphan, or a lost link or network (those are cut and run again on the brain).
    fn brain_turn_failed(&mut self, key: &str, outcome: &TurnOutcome, cut: Option<Cut>) -> bool {
        let Some(harness) = self.turn_engine.as_ref().map(|e| e.harness.clone()) else {
            return false;
        };
        if self.settings.brains.get(&harness).is_none() {
            return false;
        }
        if outcome.reply.is_some() && outcome.error.is_none() {
            self.settings.brains.mark_ran(&harness);
        }
        if outcome.cancelled
            || outcome.no_replay
            || outcome.error.as_deref() == Some(crate::acpmux::UNCONFIRMED)
            || outcome.reply.is_some()
            || outcome.orphan.is_some()
            || matches!(cut, Some(Cut::Link | Cut::Network))
            || !self.may_cut(key)
        {
            return false;
        }
        let Some(error) = outcome.error.as_deref() else {
            return false;
        };
        let reason = crate::turn::error_head(error).to_owned();
        self.settings
            .brains
            .fail(&harness, &reason, std::time::Instant::now());
        true
    }

    /// A turn whose harness reported tokens but no dollars is priced from the shared table
    /// (turn_price.rs): its engine's model, else a brain's home model.
    fn price_unpriced(&self, outcome: &mut TurnOutcome) {
        if outcome.stats.cost.is_some() {
            return;
        }
        let Some((usage, _)) = outcome.stats.totals.as_ref() else {
            return;
        };
        let engine = self.turn_engine.as_ref();
        let model = engine.and_then(|e| e.model.clone()).or_else(|| {
            engine
                .filter(|e| self.settings.brains.get(&e.harness).is_some())
                .and_then(|_| self.settings.brains.model.clone())
        });
        outcome.stats.cost = model.and_then(|m| crate::turn_price::price(&m, usage));
    }

    /// The host exits with its daemon. If the handoff expires before the
    /// prompt waiter can report back, close the action in the durable reply
    /// ledger now. A pending turn would be resubmitted on the next Home open.
    pub(super) fn daemon_ended(&mut self) {
        self.agents_up = false;
        if self.phase == Phase::Running
            && matches!(self.settings.engine, Engine::Acpmux)
            && let Some(turn) = &self.state.turn
            && let Some(session) = self
                .interrupt
                .recorded_session()
                .or_else(|| turn.session_id.clone())
        {
            let key = turn.key.clone();
            // A profile retry can use another session. Its cursor
            // belongs only to that session, never to the earlier one.
            let after = if turn.session_id.as_ref() == Some(&session) {
                turn.after
            } else {
                0
            };
            // The waiter may never send its outcome. Close the prompt
            // ledger but preserve its receipt for the replacement host.
            let orphan = turn::Orphan {
                after: after.max(crate::state::folded(&self.chat, &session)),
                session,
                owner_stopped: turn.owner_stopped
                    || self.owner_stopped
                    || self.interrupt.ends_session(),
            };
            self.turn_ended(
                &key,
                TurnOutcome {
                    orphan: Some(orphan),
                    no_replay: true,
                    error: Some(crate::acpmux::UNCONFIRMED.into()),
                    ..TurnOutcome::default()
                },
            );
        }
        self.fatal = Some("the acpmux daemon ended (sessions were ended); the host stops".into());
    }

    pub(super) fn turn_ended(&mut self, key: &str, mut outcome: TurnOutcome) {
        self.price_unpriced(&mut outcome);
        let claude_turn = self
            .turn_engine
            .as_ref()
            .is_some_and(|engine| self.family_of(&engine.harness) == crate::acpmux::Family::Claude);
        if claude_turn
            && !self.turn_gateway_fallback
            && outcome
                .error
                .as_deref()
                .is_some_and(crate::gateway::is_refusal)
            && let Some(gateway) = &self.gateway
        {
            let _ = gateway.record_refusal(key, outcome.error.as_deref().unwrap_or_default());
        }
        if let Some(gateway) = &self.gateway
            && let Some(text) = gateway.take_notice()
        {
            self.notice("gateway-wide".into(), text);
        }
        // A failed turn on an open-source brain is cut and runs again on the default harness
        // (turn_engine_choice), so the person's message still gets its answer.
        // A lost acpmux link is no fault of the brain: that cut runs again on the brain.
        let cut = self.is_cut(key, &outcome);
        let brain_failed = self.brain_turn_failed(key, &outcome, cut);
        let cut = cut.or_else(|| brain_failed.then_some(Cut::Upstream));
        if let Some(cut) = cut {
            self.cut_ran |= !outcome.unstarted;
            self.turn_cut(key, outcome, cut);
            return;
        }
        self.cuts = 0;
        // A send the length gate refused and the turn never sent again
        // (it stopped, or a new message cut it short) posts now, as is.
        self.post_refused_send();
        // A wake run its cost limit stopped ends like a Chief stop: nothing
        // more posts, no failure (memory.rs `end_wake_run` notes it).
        if outcome.budget_stopped.is_some() {
            self.tool_stopped = true;
            outcome.error = None;
        }
        // The Chief ended its own turn (`stop`, `sleep`, `nothing`, `ask`):
        // the cancel that ended it was its own, so it is no failure. Without
        // this a wake run that ended with `sleep` was recorded as failed,
        // "the turn stopped early (cancelled)" (2026-12-02, turn 57418).
        // A turn stopped for asking again for what it was denied ends the
        // same way (it says so in its own line).
        let by_chief = self.tool_stopped || self.denial_stopped.is_some();
        if by_chief && crate::fold::is_cancelled(outcome.error.as_deref()) {
            outcome.error = None;
        }
        let ran_before = std::mem::take(&mut self.cut_ran);
        if ran_before {
            outcome.unstarted = false;
        }
        self.steer_due.take_if(|(_, turn)| turn == key);
        let outcome_done = outcome.done_draft.take();
        if outcome.orphan.is_none() {
            if let Some(session) = self.state.turn.as_ref().and_then(|t| t.session_id.as_ref()) {
                self.state.pending_reuse.remove(session);
            }
        }
        self.keep_turn_session(key, &mut outcome);
        if outcome.orphan.is_none()
            && let Some(session) = self.state.turn.as_ref().and_then(|t| t.session_id.as_ref())
        {
            self.state.earlier_work.remove(session);
        }
        if self.state.turn.as_ref().is_some_and(|t| t.key == key) {
            self.turn_view = None;
        }
        let conversation = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .and_then(|t| t.conversation.clone());
        let done_conversation = conversation.clone();
        // A turn stopped for a newer message posts nothing: the next turn,
        // which starts now with that message, answers both.
        // A tool can finish before cancellation reaches it. Keep the
        // answer obligations on the replacement even in that ordering.
        // A separate harness failure still needs to be visible.
        let replaced = matches!(outcome.error.as_deref(), None | Some(turn::CONNECTION_LOST))
            && self
                .queue
                .iter()
                .any(|item| item.conversation == self.turn_side() && item.is_owner_message());
        let superseded = self.stop_wanted
            && !self.owner_stopped
            && (outcome.cancelled
                || replaced
                || (self.wake_run.is_some() && outcome.error.is_none()));
        self.trace_end(key, &outcome, superseded);
        // A failure names the harness that ran the turn, and the one it
        // stood in for when acpmux moved the session onto a fallback.
        let failed = match outcome.harness.as_deref() {
            Some(h) if h.requested != h.profile => {
                format!(
                    "turn failed on {} (fallback for {})",
                    h.profile, h.requested
                )
            }
            Some(h) => format!("turn failed on {}", h.profile),
            None => "turn failed".to_owned(),
        };
        // A turn that failed after it said something posts both: its last
        // words alone (often "Let me check.") would read as the answer.
        let owner_stopped = std::mem::take(&mut self.owner_stopped);
        // The Chief ended the turn itself (`stop`, `sleep`): everything it
        // meant to say went by send, reply or react, so its last text is not
        // posted and the cancel is no failure; unlike an owner stop, the
        // turn still closes its messages.
        // A turn stopped for asking again for what it was denied ends like
        // a Chief stop, but says so in one line.
        let denial_stopped = self.denial_stopped.take();
        let tool_stopped = std::mem::take(&mut self.tool_stopped) || denial_stopped.is_some();
        // A turn the owner stopped posts nothing, even one that ended
        // normally before it saw the interrupt (the stop was accepted).
        let quiet = superseded || owner_stopped;
        let completed_normally = outcome.error.is_none() && !outcome.cancelled;
        let final_posted = !quiet
            && !tool_stopped
            && outcome
                .reply
                .as_deref()
                .is_some_and(|r| !r.trim().is_empty() && r.trim() != "NO_REPLY");
        self.end_wake_run(&outcome, final_posted);
        // A turn whose start stalled before its prompt reached a harness
        // (`unstarted_stall`), past its cuts: its error is the harness
        // start's, for host.log and the trace, never a reply. Its messages
        // stay open in the reply ledger, which runs a retry turn and, if none
        // answers, says so in plain words.
        let stalled = unstarted_stall(&outcome);
        // The ledger holds only a person message of the Chief conversation
        // (`reply_ledger.rs`): a turn whose messages it all holds, with at
        // least one it saw (a cut turn's resume answers its cut messages
        // through the ledger), stays quiet and the retry turn answers. Any
        // other stalled turn (a group member's message, a subagent's report,
        // a turn with nothing waiting) says in plain words that it could not
        // start, and writes no failure note, so the next turn still sees what
        // this one did not answer.
        let awaited = |id: &String| self.state.awaiting.iter().any(|a| &a.id == id);
        let held = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .is_some_and(|t| t.answers.iter().all(awaited))
            && !self.unanswered_in_turn().is_empty();
        let unstarted = stalled && held;
        // A cut try of this turn reached a harness and its resume's start
        // hung (`turn::is_hung_start`, never cut): it may have done work, so
        // it is no unstarted rerun, but the person hears plain words, never
        // the start's diagnostics, and no failure note closes its messages.
        let hung_after_run = ran_before
            && outcome.reply.is_none()
            && outcome
                .error
                .as_deref()
                .is_some_and(crate::turn::is_hung_start);
        if stalled
            && !quiet
            && let Some(error) = &outcome.error
        {
            (self.log)(&format!(
                "turn {key} did not start ({failed}: {error}); {}",
                if held {
                    "its messages wait for a retry turn"
                } else {
                    "it says so in plain words; the next turn takes up its items"
                }
            ));
        }
        // A failed turn also leaves a note in the memory log, after the
        // messages it did not answer: without it the next turn's delta shows
        // them as still open, and a later "hi" got the answer to a message
        // that failed ten days before (2026-10-18). The note tells the next
        // turn to answer only what comes after it. None for a session that
        // lives on as an orphan (its answer is folded in later) or while a
        // message a failed steer logged already waits in the queue (it is
        // before the note but still open).
        let steered_waits = self.queue.iter().any(|q| q.logged);
        let failure_note = match &outcome.error {
            Some(error)
                if !(quiet
                    || stalled
                    || hung_after_run
                    || tool_stopped
                    || outcome.orphan.is_some()
                    || steered_waits) =>
            {
                Some(failure_note(error))
            }
            _ => None,
        };
        if owner_stopped {
            (self.log)(&format!("turn {key} stopped by the owner: nothing posted"));
        }
        if tool_stopped {
            (self.log)(&format!(
                "turn {key} ended by the Chief's stop: nothing more posted"
            ));
        }
        // A refused turn names the person's last message it answers and how many refused in a row.
        let refused_post = outcome.refused
            && outcome.error.as_deref() != Some(crate::acpmux::UNCONFIRMED)
            && !(quiet || tool_stopped || unstarted);
        self.refused_in_row = if refused_post {
            self.refused_in_row.saturating_add(1)
        } else {
            0
        };
        let asked = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key && refused_post)
            .and_then(|t| {
                t.answers
                    .iter()
                    .rev()
                    .find_map(|id| self.state.awaiting.iter().find(|a| &a.id == id))
            })
            .map(|a| a.preview.clone());
        let retain_result =
            outcome.no_replay && !superseded && !owner_stopped && self.turn_side().is_none();
        let terminal_notice = outcome
            .error
            .as_deref()
            .filter(|_| retain_result)
            // The connection warning is safe to repeat. Keep the
            // actual reply with it when the first post was refused.
            .filter(|error| *error != crate::acpmux::UNCONFIRMED)
            .map(crate::turn::recovery_notice);
        let notice = self.setup_notice(
            key,
            &outcome,
            quiet || tool_stopped || ran_before || stalled,
        );
        let fyi_received = self.agent_fyi_only && notice.as_deref() == Some("");
        let setup_final = notice.is_some() && !self.scheduled_only && self.turn_side().is_none();
        // A setup diagnostic does not answer a person's unrelated message.
        let scheduled_notice = notice.is_some() && self.scheduled_only;
        let text = if let Some(notice) = notice {
            notice
        } else if ((stalled && !held) || hung_after_run) && !(quiet || tool_stopped) {
            UNSTARTED_TEXT.to_owned()
        } else {
            ended_turn_text(
                outcome.reply,
                outcome.error,
                quiet || tool_stopped || unstarted,
                refused_post.then_some((asked.as_deref(), self.refused_in_row)),
                &failed,
            )
        };
        // NO_REPLY posts nothing: a Chief that reads every message stays
        // quiet with it (membership), and any Chief ends with it when a
        // reaction or its `reply` calls said it all (brain/replies.rs).
        let said_no_reply = crate::membership::is_no_reply(&text);
        let text = if said_no_reply {
            // Never for a person's message of the Chief conversation: it
            // stays in the reply ledger, and a retry turn answers it
            // (reply_ledger.rs, user 2026-10-21).
            let main = conversation.is_some() && conversation == self.state.conversation;
            let person = main
                && self.state.turn.as_ref().is_some_and(|t| {
                    t.key == key
                        && t.answers
                            .iter()
                            .any(|id| self.state.awaiting.iter().any(|a| &a.id == id))
                });
            if person {
                (self.log)(&format!(
                    "turn {key} answered {} with a person's message in the batch: refused; a retry turn answers it",
                    crate::membership::NO_REPLY
                ));
            } else {
                (self.log)(&format!(
                    "turn {key} answered {}: nothing posted",
                    crate::membership::NO_REPLY
                ));
            }
            String::new()
        } else {
            text
        };
        let text = match &denial_stopped {
            Some((what, why)) if !quiet => {
                (self.log)(&format!("turn {key} stopped: it asked again for {what}"));
                format!("I stopped: I kept trying to {what}, and {}.", why.reason())
            }
            _ => text,
        };
        self.check_spawn_words(key, !text.is_empty(), quiet || stalled || owner_stopped);
        if !fyi_received
            && let Some(note) = &failure_note
            && let Err(e) = self.chat.append(Kind::Note, note)
        {
            (self.log)(&format!("logging turn {key}'s failure failed: {e}"));
        }
        if superseded {
            (self.log)(&format!("turn {key} stopped for a newer message"));
        }
        // An unverified final harness cannot supply an answer later
        // through the orphan's receipt either. Still retire the session.
        if let Some(orphan) = outcome.orphan.as_ref()
            && !outcome.refused
            && !orphan.owner_stopped
            && !owner_stopped
            && let Some(turn) = &self.state.turn
            && turn.conversation == self.state.conversation
        {
            self.state.orphan_replies.insert(
                orphan.session.clone(),
                crate::state::AdoptedReply {
                    tool_reply: turn.tool_reply.clone(),
                    final_posted: false,
                    warning_only: text == crate::acpmux::UNCONFIRMED,
                    turn_key: turn.key.clone(),
                    sent_progress: turn.sent_progress.clone(),
                    answers: turn.answers.clone(),
                    requires_approval: self.turn_ask,
                },
            );
        }
        self.turn_ask = false;
        self.turn_denied.clear();
        self.counted_denials.clear();
        self.repeat_denials = 0;
        self.interrupt.set_gate(false);
        let needs_adoption = outcome.orphan.is_some() && self.agents_up;
        if let Some(mut orphan) = outcome.orphan {
            orphan.owner_stopped |= owner_stopped;
            if let Some(conversation) = self
                .state
                .turn
                .as_ref()
                .and_then(|t| t.conversation.clone())
            {
                self.state
                    .orphan_conversations
                    .insert(orphan.session.clone(), conversation);
            }
            self.state.orphans.push(orphan);
        }
        // E22: what this reply answers, and which of those messages still
        // have subagents at work (more replies to them follow).
        let mut answers = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .map(|t| t.answers.clone())
            .unwrap_or_default();
        // A saved child report can reach Home before a side chat resumes.
        // Only the originating chat may answer or release its relay.
        answers.retain(|id| {
            self.state
                .relay_waiters
                .get(id)
                .is_none_or(|chat| Some(chat) == conversation.as_ref())
        });
        // A turn that never started carries its messages to the turn that
        // answers them, as a superseded one does.
        if superseded || unstarted {
            if !answers.is_empty() && self.last_turn_ask {
                for a in &mut self.state.awaiting {
                    if answers.contains(&a.id) {
                        a.retry_requires_approval = Some(true);
                    }
                }
            }
            if let Some(chat) = &conversation {
                for id in &answers {
                    self.state
                        .carry_conversations
                        .insert(id.clone(), chat.clone());
                }
            }
            self.state.carry(&answers, self.last_turn_ask);
        } else if !answers.is_empty() {
            self.state.last_answers = answers.clone();
            self.state.last_run = conversation
                .clone()
                .map(|conversation| (conversation, key.to_owned()));
        }
        let pending: Vec<String> = answers
            .iter()
            .filter(|id| self.state.spawns.values().any(|s| s.working_for(id)))
            .cloned()
            .collect();
        // Work announced as pending that this turn closes: a silent turn
        // still answers with a done marker, unless the owner stopped it.
        // Receipt-only sends wait for a durable completion too. Close an
        // intentional silence with the same invisible marker as a finished
        // child, scoped to these ids so a queued question stays independent.
        let receipt = self.agent_fyi_only && (fyi_received || said_no_reply) && !answers.is_empty();
        // An ACP relay waits for its exact message ID, even for NO_REPLY.
        // Complete only the IDs that the invisible marker can acknowledge.
        // An owner message in the same batch still needs its own reply.
        let mut completed = Vec::new();
        if !quiet && (!unstarted || (receipt && !stalled)) && text.is_empty() {
            completed.extend(
                answers
                    .iter()
                    .filter(|id| {
                        receipt
                            || self.state.relay_waiters.contains_key(id.as_str())
                            || self.state.open_answers.contains(id)
                    })
                    .cloned(),
            );
        }
        let closes = (receipt && !quiet && !stalled)
            || completed
                .iter()
                .any(|id| !pending.contains(id) || !self.state.open_answers.contains(id));
        if !superseded && !unstarted {
            self.state
                .relay_waiters
                .retain(|id, _| !answers.contains(id) || pending.contains(id));
        }
        // An owner-stopped turn posts no done marker, so the work it would
        // close stays open for a later turn to close; so does a turn that
        // never started.
        if !(quiet || stalled) {
            self.state
                .open_answers
                .retain(|id| !answers.contains(id) || pending.contains(id));
            if conversation.is_some() && (!text.is_empty() || closes) {
                let announced = pending
                    .iter()
                    .filter(|id| !text.is_empty() || completed.contains(id));
                add_answers(&mut self.state.open_answers, announced.cloned().collect());
            }
        }
        let session = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .map(|t| t.session.clone())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("chief-done-{:016x}", super::replies::fnv(key.as_bytes())));
        // In a group conversation the reply goes into the thread of the last
        // message it answers (membership::thread_target); a superseded turn's
        // messages keep theirs for the turn that answers them.
        let thread = if superseded || unstarted {
            None
        } else {
            // In the Chief conversation too: the thread of the user message
            // it answers, by `replies.thread` (brain/replies.rs).
            conversation
                .as_deref()
                .and_then(|c| self.reply_thread(c, &answers))
        };
        // The owner stopped the turn: its messages need no reply (the person
        // asked for the silence; reply_ledger.rs).
        let not_needed = if owner_stopped {
            answers.clone()
        } else {
            Vec::new()
        };
        match conversation {
            Some(conversation) if !text.is_empty() => {
                // Every mention of a subagent is its link (Lawrence 2026-10-10).
                let text = self.link_subagents(&text);
                let ordinary =
                    !quiet && !stalled && !setup_final && !scheduled_notice && completed_normally;
                if ordinary && self.repeats_tool_reply(key, &conversation, &text, &answers) {
                    // The text is already visible. The tool post did not
                    // necessarily name answers or their pending children.
                    let entry = done_entry(conversation, key, answers, pending, session);
                    self.state.outbox.push(entry);
                } else {
                    if retain_result || setup_final {
                        self.retain_notice(
                            &answers,
                            terminal_notice.as_deref().unwrap_or(&text),
                            key,
                        );
                    }
                    let scheduled_key = scheduled_notice
                        .then(|| format!("{}{key}", crate::pacing::SCHEDULED_NOTICE));
                    let mut entry = answer_entry(
                        conversation,
                        scheduled_key.as_deref().unwrap_or(key),
                        &text,
                        answers,
                        pending,
                    );
                    in_thread(&mut entry, thread);
                    self.record_final_post(&mut entry, ordinary.then_some(session));
                    let entry = self.reply_with_previews(entry);
                    self.state.outbox.push(entry);
                }
            }
            Some(conversation) if closes => {
                (self.log)(&format!(
                    "turn {key} said nothing; it closes its messages with a done marker"
                ));
                let pending = pending
                    .into_iter()
                    .filter(|id| completed.contains(id))
                    .collect();
                let entry = done_entry(conversation, key, completed, pending, session);
                self.state.outbox.push(entry);
            }
            Some(_) => {}
            None => (self.log)(&format!(
                "turn {key} ended with no conversation to answer in"
            )),
        }
        // The session's fold position goes with the pending turn, unless the
        // session lives on as an orphan whose fold continues from it.
        let session = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .and_then(|t| t.session_id.clone());
        let orphaned = |s: &String| self.state.orphans.iter().any(|o| &o.session == s);
        let extra = match session {
            Some(s) if !orphaned(&s) && self.state.moved_reports.contains_key(&s) => {
                crate::state::hand_off_fold(&s)
            }
            Some(s) if !orphaned(&s) => crate::state::forget_fold(&s).into(),
            _ => Vec::new(),
        };
        let main = self.turn_side().is_none();
        // Any other end leaves what no post answered to a retry check.
        let awaiting = &self.state.awaiting;
        if owner_stopped && let Some(stopped) = self.state.stopped_reply.as_mut() {
            // A tool's already-submitted post may have landed while the
            // cancellation was in flight. Continue reopens only obligations
            // this Stop actually closes.
            stopped.messages.retain(|a| {
                not_needed.contains(&a.id) && awaiting.iter().any(|waiting| waiting.id == a.id)
            });
        }
        self.reply_not_needed(&not_needed);
        self.state.turn = None;
        self.orphan_profile_revisions
            .retain(|id, _| self.state.orphans.iter().any(|o| &o.session == id));
        self.turn_asks.retain(|(session, _), _| {
            self.state.moved_reports.contains_key(session)
                || self.state.orphans.iter().any(|o| o.session == *session)
                || self
                    .kept
                    .as_ref()
                    .is_some_and(|k| k.kept.session == *session)
        });
        self.stop_wanted = false;
        self.save_with(extra);
        // Even a clean last page can race a whole Claude report. The
        // foreground may have consumed its only wake after that read.
        if let Some(session) = self.kept.as_ref().map(|k| k.kept.session.clone()) {
            self.read_background(&session);
        }
        if needs_adoption {
            self.adopt_orphans(false);
        }
        self.flush_outbox();
        self.schedule_reply_checks(if said_no_reply {
            super::reply_ledger::WHY_NO_REPLY
        } else if unstarted {
            super::reply_ledger::WHY_UNSTARTED
        } else {
            super::reply_ledger::WHY_SILENT
        });
        self.schedule_outcome_checks();
        // After the reply: a client drops the draft as the message lands.
        if let (Some(done), Some(conversation)) = (outcome_done, &done_conversation) {
            self.publish_draft(conversation, &done);
        }
        if main {
            self.set_typing(false);
        }
        self.phase = Phase::Idle;
        self.chat.set_turn_active(false);
        if let Some(hook) = &self.after_turn {
            hook(key);
        }
        self.maybe_start_turn();
        self.prewarm_next_turn();
    }
}

/// Turns that may be cut in a row before the next one fails: an update
/// relaunch cuts one, a gateway redeploy (40 s to 2 min, a181 2026-10-19)
/// a few; a link or upstream that stays down must not loop.
pub(super) const MAX_CUTS: u32 = 3;

/// The waits before a turn cut by an upstream error runs again: about
/// 3 min in all, longer than a gateway redeploy.
pub(super) const UPSTREAM_RESUME_BACKOFF: [std::time::Duration; 3] = [
    std::time::Duration::from_secs(15),
    std::time::Duration::from_secs(45),
    std::time::Duration::from_secs(120),
];

/// Why a turn was cut rather than failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Cut {
    /// Its acpmux link went away: lost while it ran, or still gone at its
    /// `session/new` after the tries (`turn::new_session_with_retry`). It
    /// runs again once acpmux is back.
    Link,
    /// The model's endpoint answered a passing error (the sr2 gateway's
    /// 502 or a refused connection while it redeploys). It runs again after
    /// an `UPSTREAM_RESUME_BACKOFF` wait. Also any other error a retry may
    /// clear (`auto_resume::classify_error`: 429, 500, overloaded).
    Upstream,
    /// The request did not reach the model (DNS, a dropped connection, the
    /// Mac offline). It runs again once the model endpoint answers
    /// (`auto_resume::wait_online`), and no sooner than an upstream wait.
    Network,
}

/// Errors from the model's endpoint that a later try can cure.
const UPSTREAM_TRANSIENT: [&str; 8] = [
    "API Error: 502",
    "API Error: 503",
    "API Error: 504",
    "API Error: 529",
    "upstream request failed",
    "Connection refused",
    "ECONNREFUSED",
    "ECONNRESET",
];

/// What a turn that could not start says when the reply ledger does not hold
/// its messages: never the start's diagnostics.
const UNSTARTED_TEXT: &str = "I could not start an agent just now; the machine may be busy. I will pick this up with the next message.";

/// A turn whose prompt never reached a harness because its start stalled, broke
/// off or hung (acpmux ended a harness that did no work): rerun, and past its
/// cuts never posted (its message waits in the reply ledger). A usage limit is
/// not cured by a retry and stays a failure.
fn unstarted_stall(outcome: &TurnOutcome) -> bool {
    let Some(error) = outcome.error.as_deref().map(crate::turn::error_head) else {
        return false;
    };
    outcome.unstarted
        && !outcome.refused
        && outcome.reply.is_none()
        && (crate::turn::is_start_stall(error) || crate::turn::is_hung_start(error))
        && !matches!(
            crate::auto_resume::classify_error(error),
            crate::auto_resume::StopKind::UsageLimit(_)
        )
}

/// Whether, and why, a failed turn was cut.
pub(super) fn cut_kind(outcome: &TurnOutcome) -> Option<Cut> {
    // Its words, not the numbers of the process detail after them (a pid of
    // 15023 or "ran 502 s" is no HTTP status).
    let error = crate::turn::error_head(outcome.error.as_deref()?);
    if outcome.no_replay {
        return None;
    }
    if outcome.orphan.is_some() {
        return (error == crate::turn::CONNECTION_LOST).then_some(Cut::Link);
    }
    if outcome.refused || outcome.cancelled || error == crate::acpmux::UNCONFIRMED {
        return None;
    }
    // Its prompt never reached a harness (`TurnOutcome::unstarted`) and its
    // start stalled or broke off (`turn::is_start_stall`): nothing ran, so it
    // runs again after an upstream wait. Leo, 2026-11-04: "(turn failed on
    // claude-sr2: session/new: agent_start did not finish within 90s; ...)"
    // posted as the Chief's reply three times, because only Chief's own "no
    // answer within" wording was matched here. A start refused for a reason
    // (a setup error) still fails at once and shows.
    // A hung start (`turn::is_hung_start`) is no cut: its harness took minutes
    // to be called hung, so only the reply ledger's few tries run it again.
    if unstarted_stall(outcome) {
        return (!crate::turn::is_hung_start(error)).then_some(Cut::Upstream);
    }
    if outcome.reply.is_none()
        && [
            "acpmux is not connected",
            "connection closed",
            "acpmux is shutting down",
        ]
        .iter()
        .any(|t| error.contains(t))
    {
        return Some(Cut::Link);
    }
    // acpmux gave the turn's `session/new` no answer at all within
    // `acpmux::SESSION_NEW_DEADLINE` (a harness start that hung, as on
    // claude-sr2-pipe 2026-11-03): nothing ran, so the turn runs again after
    // an upstream wait instead of posting a dead turn.
    if outcome.reply.is_none()
        && error.starts_with("session/new: ")
        && error.contains("no answer within")
    {
        return Some(Cut::Upstream);
    }
    if UPSTREAM_TRANSIENT.iter().any(|t| error.contains(t)) {
        return Some(Cut::Upstream);
    }
    // The same classes a subagent's run auto-resumes on (issue 25577); a
    // usage limit is not cured by a retry and stays the turn's failure.
    match crate::auto_resume::classify_error(error) {
        crate::auto_resume::StopKind::Transient(_) => Some(Cut::Upstream),
        crate::auto_resume::StopKind::Network(_) => Some(Cut::Network),
        _ => None,
    }
}

impl Brain {
    /// Why turn `key` was cut and runs again instead of failing (`cut_kind`):
    /// never one the owner or a newer message stopped, at most `MAX_CUTS` in
    /// a row.
    fn is_cut(&self, key: &str, outcome: &TurnOutcome) -> Option<Cut> {
        // A wake run its cost limit stopped is never run again.
        if outcome.budget_stopped.is_some() || !self.may_cut(key) {
            return None;
        }
        cut_kind(outcome)
    }

    /// Whether turn `key` may be cut and run again: no stop asked for it, cuts left.
    fn may_cut(&self, key: &str) -> bool {
        !(self.stop_wanted
            || self.owner_stopped
            || self.tool_stopped
            || self.denial_stopped.is_some()
            || self.cuts >= MAX_CUTS
            || self.state.turn.as_ref().is_none_or(|t| t.key != key))
    }

    /// Sets the waits before a turn an upstream error cut runs again (tests
    /// shorten them).
    pub fn set_upstream_resume_backoff(&mut self, waits: Vec<std::time::Duration>) {
        self.upstream_backoff = waits;
    }

    /// How often a network cut checks the model endpoint (tests shorten it).
    pub fn set_network_poll(&mut self, poll: std::time::Duration) {
        self.network_poll = poll;
    }

    /// The model endpoint answers again after the network cut whose hold
    /// is `hold` (or the wait for it ended, `!online`): the cut turn runs at
    /// `not_before` at the earliest. A turn that started meanwhile (a
    /// person's message) took the resume already and a newer cut has its own
    /// hold, so a stale answer is ignored.
    pub(super) fn network_back(
        &mut self,
        hold: std::time::Instant,
        not_before: std::time::Instant,
        online: bool,
    ) {
        if self.resume_at != Some(hold) || self.phase != Phase::Idle {
            return;
        }
        if online {
            (self.log)("the model endpoint answers again; the cut turn runs again");
        } else {
            (self.log)(&format!(
                "the model endpoint did not answer for {} min; the cut turn runs again anyway",
                crate::auto_resume::NETWORK_WAIT_MAX.as_secs() / 60
            ));
        }
        self.resume_at = Some(not_before.max(std::time::Instant::now()));
        self.on_resume_timer();
    }

    /// The upstream resume wait is over: the cut turn may start.
    pub(super) fn on_resume_timer(&mut self) {
        if self
            .resume_at
            .is_some_and(|at| at <= std::time::Instant::now())
        {
            self.resume_at = None;
            self.maybe_start_turn();
        }
    }

    fn turn_cut(&mut self, key: &str, outcome: TurnOutcome, cut: Cut) {
        self.cuts += 1;
        // A cut wake run goes on in its resume turn (memory.rs).
        self.cut_wake_run = self.wake_run.take();
        let error = outcome.error.clone().unwrap_or_default();
        let wait = self
            .upstream_backoff
            .get(self.cuts as usize - 1)
            .or(self.upstream_backoff.last())
            .copied()
            .unwrap_or_default();
        let when = match cut {
            Cut::Link => "once acpmux is back".to_owned(),
            Cut::Upstream => {
                self.resume_at = Some(std::time::Instant::now() + wait);
                format!("in {} s", wait.as_secs())
            }
            Cut::Network => {
                // Held until the probe answers; the timer only bounds the
                // hold, so a probe thread that never answers cannot keep the
                // task from running again.
                let now = std::time::Instant::now();
                let hold = now + crate::auto_resume::NETWORK_WAIT_MAX + wait;
                self.resume_at = Some(hold);
                let (tx, reach, poll) = (self.tx.clone(), self.reach.clone(), self.network_poll);
                let probe = std::thread::Builder::new()
                    .name("chief-network-wait".into())
                    .spawn(move || {
                        let online = crate::auto_resume::wait_online(
                            &*reach,
                            poll,
                            crate::auto_resume::NETWORK_WAIT_MAX,
                            std::thread::sleep,
                        );
                        let _ = tx.send(super::Input::NetworkBack {
                            hold,
                            not_before: now + wait,
                            online,
                        });
                    });
                match probe {
                    Ok(_) => format!(
                        "once the model endpoint answers (at least {} s)",
                        wait.as_secs()
                    ),
                    // No thread to wait on: an upstream backoff instead.
                    Err(e) => {
                        self.resume_at = Some(now + wait);
                        format!("in {} s (no endpoint probe: {e})", wait.as_secs())
                    }
                }
            }
        };
        (self.log)(&format!(
            "turn {key} was cut ({error}); it runs again on the resume note {when} ({} of {MAX_CUTS})",
            self.cuts
        ));
        let (cut_id, cut_name) = match self.state.turn.as_ref() {
            Some(t) => (t.session_id.clone(), Some(t.session.clone())),
            None => (None, None),
        };
        self.trace_end(key, &outcome, false);
        self.turn_view = None;
        let main = self.turn_side().is_none();
        let had: Vec<Option<String>> = self
            .state
            .resumes
            .iter()
            .map(|r| r.conversation.clone())
            .collect();
        // recover() closes the pending turn as a host restart does; only a
        // session still running (the lost turn's) becomes an orphan here.
        let orphans = self.state.orphans.clone();
        let _ = super::recover::recover(&self.chat, &mut self.state, true);
        self.state.orphans = orphans;
        let mut extra = Vec::new();
        match outcome.orphan {
            Some(lost) => {
                match self
                    .state
                    .orphans
                    .iter_mut()
                    .find(|o| o.session == lost.session)
                {
                    Some(o) => o.after = o.after.max(lost.after),
                    None => self.state.orphans.push(lost),
                }
            }
            None => {
                // No session runs on: a half-started one is ended at the
                // next connect, and the turn's fold position goes.
                self.stale_sessions.extend(cut_name);
                if let Some(id) = cut_id {
                    self.state.orphan_conversations.remove(&id);
                    self.state.orphan_replies.remove(&id);
                    extra.extend(crate::state::forget_fold(&id));
                }
            }
        }
        if cut == Cut::Link && !self.reconnected_during_turn {
            // Lost can come before Down. A replacement link that already
            // sent Up while the worker finished must stay usable.
            self.agents_up = false;
        }
        // The resume runs before any newer message, as after a restart.
        let fresh: Vec<crate::state::Resume> = self
            .state
            .resumes
            .iter()
            .filter(|r| !had.contains(&r.conversation))
            .cloned()
            .collect();
        for resume in fresh.into_iter().rev() {
            self.queue.push_front(Queued {
                arrival: 0,
                text: super::recover::RESUMED.to_owned(),
                source: Source::Resume {
                    remote: resume.remote,
                    requires_approval: resume.requires_approval,
                    agent_fyi: resume.agent_fyi,
                    cut: resume.messages,
                    answers: resume.answers,
                },
                images: Vec::new(),
                conversation: resume.conversation,
                logged: false,
            });
        }
        self.turn_ask = false;
        self.turn_denied.clear();
        self.counted_denials.clear();
        self.repeat_denials = 0;
        self.denial_stopped = None;
        self.interrupt.set_gate(false);
        self.stop_wanted = false;
        self.save_with(extra);
        if cut == Cut::Link && self.agents_up {
            self.adopt_orphans(false);
        }
        self.schedule_reply_checks(&format!(
            "the turn was cut ({})",
            optchat_core::cut_at_bytes(&error, 120)
        ));
        if main {
            self.set_typing(false);
        }
        self.phase = Phase::Idle;
        self.chat.set_turn_active(false);
        if let Some(hook) = &self.after_turn {
            hook(key);
        }
        self.maybe_start_turn();
    }
}

/// The memory note a failed turn leaves after the messages it did not answer.
pub fn failure_note(error: &str) -> String {
    let error: String = error
        .lines()
        .next()
        .unwrap_or("")
        .chars()
        .take(200)
        .collect();
    format!(
        "the turn failed ({error}); the user saw the failure, and the requests before this note did not finish and are closed: answer only messages after this note, and take up an older request only if the user asks again"
    )
}

/// Puts a reply into the thread `(root, parent)`, when it has one.
fn in_thread(entry: &mut crate::state::OutboxEntry, thread: Option<(String, String)>) {
    if let (
        Some((root, parent)),
        cmux_conversation::Op::MessageSend {
            thread_root,
            reply_to,
            ..
        },
    ) = (thread, &mut entry.op)
    {
        *thread_root = Some(root);
        *reply_to = Some(cmux_conversation::PartRef {
            message_id: parent,
            part_index: 0,
        });
    }
}

/// A queued item's source in the trace.
fn source_name(source: &Source) -> &'static str {
    match source {
        Source::Message { report: true, .. } => "relay",
        Source::Message { .. } => "human",
        Source::Child { .. } => "child",
        Source::Spawn(_) => "subagents",
        Source::Scheduled | Source::Note | Source::ReplyCheck { .. } => "note",
        Source::Peer { .. } => "peer_chief",
        Source::OwnerAction { .. } => "owner_action",
        Source::Resume { .. } => "resume",
    }
}

/// The turn's images go just before its last block (the new messages, which
/// name them), so the view blocks and their cache marker stay as they were.
/// A queued item's source as the pending turn saves it.
pub(super) fn item(queued: &Queued) -> Item {
    let images = queued.images.iter().map(|i| i.source.clone()).collect();
    match &queued.source {
        Source::Message {
            seq,
            id,
            remote,
            requires_approval,
            report,
            ..
        } => Item {
            report: *report,
            seq: Some(*seq),
            agent_fyi: queued.agent_fyi(),
            images,
            conversation: queued.conversation.clone(),
            id: queued.conversation.as_ref().map(|_| id.clone()),
            remote: remote.is_some(),
            requires_approval: *requires_approval,
            ..Item::default()
        },
        Source::Resume {
            remote,
            requires_approval,
            cut,
            ..
        } => Item {
            conversation: queued.conversation.clone(),
            remote: *remote,
            requires_approval: *requires_approval,
            resume: true,
            agent_fyi: queued.agent_fyi(),
            cut: cut.clone(),
            ..Item::default()
        },
        Source::Child { session_id, floor } => Item {
            child: Some(ChildRef {
                session_id: session_id.clone(),
                floor: *floor,
            }),
            images,
            ..Item::default()
        },
        Source::Spawn(r) => Item {
            spawn: Some(r.clone()),
            requires_approval: r.requires_approval,
            images,
            ..Item::default()
        },
        Source::OwnerAction { requires_approval } => Item {
            images,
            requires_approval: *requires_approval,
            resume: true,
            cut: vec![queued.text.clone()],
            ..Item::default()
        },
        Source::ReplyCheck {
            requires_approval, ..
        } => Item {
            images,
            note: true,
            requires_approval: *requires_approval,
            ..Item::default()
        },
        Source::Scheduled | Source::Note => Item {
            images,
            note: true,
            ..Item::default()
        },
        // A cut peer turn resumes under the floor (no person to name: the
        // rights hook then grants nothing).
        Source::Peer { .. } => Item {
            images,
            note: true,
            requires_approval: true,
            ..Item::default()
        },
    }
}

/// Adds `more` to `answers`, each id once, in order.
pub(super) fn add_answers(answers: &mut Vec<String>, more: Vec<String>) {
    for id in more {
        if !answers.contains(&id) {
            answers.push(id);
        }
    }
}

impl Brain {
    fn order_delayed_answers(
        &self,
        side: Option<&str>,
        items: &[Queued],
        answers: &mut [String],
    ) -> Option<String> {
        let ahead = match side {
            Some(c) => &self.state.side.get(c)?.logged_ahead,
            None => &self.state.logged_ahead,
        };
        if ahead.is_empty() {
            return None;
        }
        let mut positions = std::collections::BTreeMap::new();
        for (seq, id) in ahead {
            if answers.contains(id) {
                positions.insert(id.clone(), *seq);
            }
        }
        let last = *positions.values().max()?;
        let mut earlier = false;
        for item in items {
            if let Source::Message { id, seq, .. } = &item.source {
                positions.insert(id.clone(), *seq);
                earlier |= *seq < last;
            }
        }
        if !earlier {
            return None;
        }
        answers.sort_by_key(|id| positions.get(id).copied().unwrap_or_default());
        Some("An earlier correction was delayed. A later correction already reached the previous turn. Keep the later correction where they conflict and do not repeat actions already taken.".into())
    }

    /// E22: the message ids that `items` answer: a human message's own id,
    /// and for a subagent's report the messages of the turn that spawned it.
    pub(super) fn answers_of(&self, items: &[Queued]) -> Vec<String> {
        let mut answers = Vec::new();
        for queued in items {
            match &queued.source {
                Source::ReplyCheck { answers: prior, .. }
                | Source::Resume { answers: prior, .. } => add_answers(&mut answers, prior.clone()),
                Source::Message { id, .. } if !id.is_empty() => {
                    add_answers(&mut answers, vec![id.clone()]);
                }
                Source::Spawn(r) => {
                    if let Some(record) = self.state.spawns.get(&r.spawn) {
                        // A subagent told during a later turn answers that
                        // turn's messages; the others, the spawn's.
                        let mut spawn_wide = r.subs.is_empty();
                        for (sub, receipt) in &r.subs {
                            match record.subs.iter().find(|s| &s.id == sub) {
                                Some(s) if !r.quiet && s.previous_results.contains_key(receipt) => {
                                    add_answers(
                                        &mut answers,
                                        s.previous_results[receipt].answers.clone(),
                                    )
                                }
                                Some(s)
                                    if !record.assigned(s)
                                        || s.report_floor() != *receipt
                                        || s.stopped != r.quiet => {}
                                Some(s) if !s.answers.is_empty() => {
                                    add_answers(&mut answers, s.answers.clone())
                                }
                                _ => spawn_wide = true,
                            }
                        }
                        if spawn_wide {
                            add_answers(&mut answers, record.answers.clone());
                        }
                    }
                }
                _ => {}
            }
        }
        answers
    }
}

/// Home and bridges stay quiet after the owner stops a turn or a newer
/// message supersedes it. The next turn answers both messages.
fn ended_turn_text(
    reply: Option<String>,
    error: Option<String>,
    quiet: bool,
    refused: Option<(Option<&str>, u32)>,
    failed: &str,
) -> String {
    match (reply, error, refused) {
        _ if quiet => String::new(),
        (reply, Some(error), None) if crate::fold::is_cancelled(Some(&error)) => {
            // Keep the exact harness error in the trace. An unexpected
            // cancellation may follow tool effects, so resuming is explicit.
            let note =
                "I was interrupted before I finished. Send “continue” to pick up where I left off.";
            match reply
                .filter(|text| !text.trim().is_empty() && !crate::membership::is_no_reply(text))
            {
                Some(partial) => format!("{partial}\n\n{note}"),
                None => note.to_owned(),
            }
        }
        (None, Some(error), Some((asked, in_row))) => {
            crate::harness_gate::refused_reply(&error, asked, in_row)
        }
        (reply, Some(error), _) if error.starts_with(crate::acpmux::UNCONFIRMED) => {
            match reply
                .filter(|text| !text.trim().is_empty() && !crate::membership::is_no_reply(text))
            {
                Some(text) => format!("{text}\n\n{error}"),
                None => error,
            }
        }
        (Some(reply), Some(error), _) => format!("{reply}\n\n({failed}: {error})"),
        (Some(reply), None, _) => reply,
        (None, Some(error), None) => format!("({failed}: {error})"),
        (None, None, _) => String::new(),
    }
}

#[cfg(test)]
#[path = "cut_kind_tests.rs"]
mod cut_kind_tests;

#[cfg(test)]
mod ended_turn_text_tests {
    use super::ended_turn_text;

    #[test]
    fn owner_stopped_turn_posts_nothing() {
        for reply in [None, Some("Let me check.".to_owned())] {
            let text = ended_turn_text(reply, Some("cancelled".into()), true, None, "turn failed");
            assert_eq!(text, "");
            assert!(!text.contains("turn stopped"));
        }
    }

    #[test]
    fn unexpected_cancellation_preserves_partial_output_and_respects_stop() {
        let error = crate::fold::stop_error("cancelled");
        for reply in [
            None,
            Some("Checked two files.".into()),
            Some("NO_REPLY".into()),
        ] {
            let text = ended_turn_text(
                reply.clone(),
                error.clone(),
                false,
                None,
                "turn failed on codex-acp",
            );
            assert!(text.contains("interrupted") && text.contains("continue"));
            assert_eq!(
                text.contains("Checked two files."),
                reply.as_deref() == Some("Checked two files.")
            );
            assert!(!text.contains("NO_REPLY") && !text.contains("codex-acp"));
            assert!(ended_turn_text(reply, error.clone(), true, None, "turn failed").is_empty());
        }
    }

    #[test]
    fn failures_and_replies_still_post() {
        assert_eq!(
            ended_turn_text(Some("hi".into()), None, false, None, "turn failed"),
            "hi"
        );
        assert_eq!(
            ended_turn_text(None, Some("boom".into()), false, None, "turn failed"),
            "(turn failed: boom)"
        );
        assert_eq!(
            ended_turn_text(
                Some("a".into()),
                Some("boom".into()),
                false,
                None,
                "turn failed"
            ),
            "a\n\n(turn failed: boom)"
        );
        assert_eq!(
            ended_turn_text(
                None,
                Some("refused: Chief couldn't start this reply. Send again.".into()),
                false,
                Some((Some("hello?"), 2)),
                "x"
            ),
            "Still can't answer “hello?” (2 in a row). Send again."
        );
    }
}

/// The clock of a turn's first visible words (Leo, 2026-11-03: "why is chief
/// so slow :(" at "Thinking · 13s"): from the turn's start, and from when the
/// earliest message it answers was posted, to its first reply draft. The
/// trace's `turn.end` carries them so a nightly is checked against the
/// target without a screen recording.
#[derive(Clone, Debug, Default)]
pub(super) struct FirstWords {
    turn: String,
    /// The earliest posted message's `created_at` (the conversation owner's
    /// clock, the same machine for a local Chief).
    posted: Option<chrono::DateTime<chrono::Utc>>,
    started: Option<(std::time::Instant, chrono::DateTime<chrono::Utc>)>,
    first_draft: Option<(std::time::Instant, chrono::DateTime<chrono::Utc>)>,
}

/// `FirstWords`' numbers for `turn.end`, in ms (None: not seen).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct FirstWordsMs {
    /// The turn's start to its first reply draft.
    pub first_draft: Option<u64>,
    /// The message posted to the turn's start (the host's queue, catch-up
    /// after a restart, the settle wait).
    pub posted_to_start: Option<u64>,
    /// The message posted to the first reply draft: what the person waits.
    pub posted_to_first_draft: Option<u64>,
}

impl FirstWords {
    /// The clock of `turn`, started now, for messages posted at `posted`
    /// (RFC 3339; unreadable ones are skipped).
    pub fn start<'a>(
        turn: &str,
        posted: impl IntoIterator<Item = &'a str>,
        now: std::time::Instant,
        wall: chrono::DateTime<chrono::Utc>,
    ) -> FirstWords {
        let posted = posted
            .into_iter()
            .filter_map(|p| chrono::DateTime::parse_from_rfc3339(p).ok())
            .map(|p| p.with_timezone(&chrono::Utc))
            .min();
        FirstWords {
            turn: turn.to_owned(),
            posted,
            started: Some((now, wall)),
            first_draft: None,
        }
    }

    /// A draft of `turn` went out: the first one with text stops the clock.
    pub fn draft(
        &mut self,
        turn: &str,
        has_text: bool,
        now: std::time::Instant,
        wall: chrono::DateTime<chrono::Utc>,
    ) {
        if has_text && turn == self.turn && self.started.is_some() && self.first_draft.is_none() {
            self.first_draft = Some((now, wall));
        }
    }

    /// The numbers of `turn` (all None for another turn's clock).
    pub fn ms(&self, turn: &str) -> FirstWordsMs {
        if turn != self.turn {
            return FirstWordsMs::default();
        }
        let ms = |d: chrono::TimeDelta| u64::try_from(d.num_milliseconds()).ok();
        FirstWordsMs {
            first_draft: self
                .started
                .zip(self.first_draft)
                .map(|((s, _), (d, _))| d.saturating_duration_since(s).as_millis() as u64),
            posted_to_start: self
                .posted
                .zip(self.started)
                .and_then(|(p, (_, w))| ms(w - p)),
            posted_to_first_draft: self
                .posted
                .zip(self.first_draft)
                .and_then(|(p, (_, w))| ms(w - p)),
        }
    }
}

#[cfg(test)]
mod first_words_tests {
    use super::{FirstWords, FirstWordsMs};
    use std::time::{Duration, Instant};

    fn at(s: &str) -> chrono::DateTime<chrono::Utc> {
        chrono::DateTime::parse_from_rfc3339(s)
            .unwrap()
            .with_timezone(&chrono::Utc)
    }

    #[test]
    fn posted_to_first_draft_counts_from_the_earliest_message() {
        let t0 = Instant::now();
        let mut fw = FirstWords::start(
            "k",
            [
                "2026-11-03T09:00:01.500Z",
                "2026-11-03T09:00:00.000Z",
                "bad",
            ],
            t0,
            at("2026-11-03T09:00:02.000Z"),
        );
        // A draft with no text, or another turn's, does not stop the clock.
        fw.draft(
            "k",
            false,
            t0 + Duration::from_millis(100),
            at("2026-11-03T09:00:02.100Z"),
        );
        fw.draft(
            "other",
            true,
            t0 + Duration::from_millis(200),
            at("2026-11-03T09:00:02.200Z"),
        );
        fw.draft(
            "k",
            true,
            t0 + Duration::from_millis(3000),
            at("2026-11-03T09:00:05.000Z"),
        );
        fw.draft(
            "k",
            true,
            t0 + Duration::from_millis(4000),
            at("2026-11-03T09:00:06.000Z"),
        );
        assert_eq!(
            fw.ms("k"),
            FirstWordsMs {
                first_draft: Some(3000),
                posted_to_start: Some(2000),
                posted_to_first_draft: Some(5000),
            }
        );
        assert_eq!(fw.ms("other"), FirstWordsMs::default());
    }

    #[test]
    fn a_turn_with_no_posted_message_or_no_draft_has_only_what_it_saw() {
        let t0 = Instant::now();
        let fw = FirstWords::start("k", [], t0, at("2026-11-03T09:00:02.000Z"));
        assert_eq!(fw.ms("k"), FirstWordsMs::default());
        // A message stamped after the start (another clock) gives no number.
        let mut fw = FirstWords::start(
            "k",
            ["2026-11-03T09:00:03.000Z"],
            t0,
            at("2026-11-03T09:00:02.000Z"),
        );
        fw.draft(
            "k",
            true,
            t0 + Duration::from_millis(500),
            at("2026-11-03T09:00:02.500Z"),
        );
        assert_eq!(
            fw.ms("k"),
            FirstWordsMs {
                first_draft: Some(500),
                posted_to_start: None,
                posted_to_first_draft: None,
            }
        );
    }
}

/// A kept turn session (`Settings::keep_turn_session`) and what the next turn
/// needs to prompt it again.
#[derive(Clone, Debug)]
pub(super) struct KeptTurn {
    pub(super) report_route: crate::state::ReportRecipient,
    pub kept: turn::Kept,
    pub(super) asks_after: Option<u64>,
    pub(super) stopped: std::collections::BTreeSet<u64>,
    /// A missed wake at the end of a report may be its last. Retry only
    /// while this exact session is kept; reconnect also reads it afresh.
    pub(super) retry_read: Option<(std::time::Instant, u32)>,
    /// The session's shape (`keep_sig`): a turn of another shape starts fresh.
    pub sig: u64,
    /// The stable identity of the frozen view's parts at the end of the turn.
    /// A later view may append parts without changing this prefix.
    pub view_identity: Vec<(optchat_core::NodeId, bool)>,
    /// The log length when the kept turn ended: the session has read
    /// everything before it.
    pub seen_end: u64,
    /// The kept turn's first request's prompt tokens (its context size).
    pub tokens: u64,
    /// The conversation the kept turn answered (where a background reply
    /// of its session goes, `background.rs`).
    pub conversation: Option<String>,
}

impl KeptTurn {
    /// The kept turn as [`crate::state::HostState::kept_turn`] stores it.
    pub(super) fn to_state(&self) -> crate::state::KeptTurnState {
        crate::state::KeptTurnState {
            report_route: self.report_route.clone(),
            session: self.kept.session.clone(),
            after: self.kept.after,
            asks_after: self.asks_after,
            stopped: self.stopped.clone(),
            context: self.kept.context,
            cost_total: self.kept.cost_total,
            sig: self.sig,
            view_identity: self
                .view_identity
                .iter()
                .map(|(n, b)| (n.l, n.i, *b))
                .collect(),
            seen_end: self.seen_end,
            tokens: self.tokens,
            conversation: self.conversation.clone(),
        }
    }

    /// Recover the report cursor even mid-turn. The host sends a mid-turn
    /// session to the follower instead of prompting that session again.
    pub(super) fn restore(state: &crate::state::HostState) -> Option<KeptTurn> {
        let saved = state.kept_turn.as_ref()?;
        if state.kept_session.as_deref() != Some(saved.session.as_str()) {
            return None;
        }
        Some(KeptTurn {
            report_route: saved.report_route.clone(),
            asks_after: saved.asks_after,
            stopped: saved.stopped.clone(),
            retry_read: None,
            kept: turn::Kept {
                session: saved.session.clone(),
                after: saved.after,
                context: saved.context,
                cost_total: saved.cost_total,
            },
            sig: saved.sig,
            view_identity: saved
                .view_identity
                .iter()
                .map(|(l, i, b)| (optchat_core::NodeId::new(*l, *i), *b))
                .collect(),
            seen_end: saved.seen_end,
            tokens: saved.tokens,
            conversation: saved.conversation.clone(),
        })
    }
}

/// A kept session's context past this many tokens is not prompted again:
/// a fresh session reads the view, which compaction keeps small. 160k since
/// 2026-11-19: a live Chief's fresh first request is already 80-107k (the
/// system prompt and the view), so at 120k a kept session served one turn at
/// most and the next wrote the whole input to the cache again; its reads stay
/// at a tenth of the input price.
const KEEP_MAX_TOKENS: u64 = 160_000;

// A turn session must not compact below the size it is kept at
// (`session_dir::TURN_COMPACT_WINDOW`, 200k).
const _: () = assert!(KEEP_MAX_TOKENS < 200_000);

/// A first request this large that read and wrote no cache ran with Claude
/// Code's caching off (a pooled process started for our marks): not kept.
const UNCACHED_LIMIT: u64 = 10_000;

type ViewPart = (optchat_core::NodeId, bool);

/// The stable identity of a frozen view. Node ids do not change when a view is
/// rebuilt, while the unbuilt bit distinguishes a placeholder from its built
/// content.
fn view_identity(frozen: &optchat_core::Frozen) -> Vec<ViewPart> {
    frozen
        .parts
        .iter()
        .map(|part| (*part, frozen.unbuilt.contains(part)))
        .collect()
}

fn common_view_prefix<'a>(previous: &[ViewPart], current: &'a [ViewPart]) -> &'a [ViewPart] {
    let len = previous
        .iter()
        .zip(current)
        .take_while(|(a, b)| a == b)
        .count();
    &current[..len]
}

// A preview uses editable log text, unlike a built node. Invalidate a
// kept session on an Inspector edit or a placeholder-to-preview upgrade.
// Normal built-only views retain the existing prefix reuse behavior.
fn preview_signature(base: u64, previews: &[optchat_core::NodeId], view: &str) -> u64 {
    use std::hash::{Hash, Hasher};
    if previews.is_empty() {
        return base;
    }
    let mut h = std::collections::hash_map::DefaultHasher::new();
    (base, previews, view).hash(&mut h);
    h.finish()
}

#[cfg(test)]
mod keep_sig_tests {
    use super::{common_view_prefix, keep_sig};
    use crate::engine::TurnEngine;
    use crate::prompt::CacheTtl;
    use optchat_core::NodeId;

    #[test]
    fn preview_upgrade_or_edit_retires_the_kept_session() {
        let id = NodeId::new(0, 31);
        let sig = |ids: &[NodeId], view| super::preview_signature(47, ids, view);
        assert_eq!(sig(&[], "summary"), 47);
        let first = sig(&[id], "correction");
        assert_ne!(first, 47);
        assert_ne!(first, sig(&[id], "updated"));
        assert_eq!(first, sig(&[id], "correction"));
    }

    fn part(n: u64) -> (NodeId, bool) {
        (NodeId::new(1, n), false)
    }

    #[test]
    fn a_rebuilt_view_keeps_the_previous_prefix_when_only_the_tail_changes() {
        let previous = vec![part(1), part(2)];
        let current = vec![part(1), part(2), part(3)];
        assert_eq!(common_view_prefix(&previous, &current), previous);
    }

    #[test]
    fn a_changed_view_prefix_is_shorter_and_cannot_keep_the_session_shape() {
        let previous = vec![part(1), part(2)];
        let current = vec![part(1), part(9), part(3)];
        assert_eq!(common_view_prefix(&previous, &current), vec![part(1)]);
    }

    #[test]
    fn a_changed_view_prefix_changes_the_keep_signature() {
        let engine = TurnEngine {
            harness: "claude-sr".into(),
            model: Some("model".into()),
            effort: Some("medium".into()),
            speed: None,
        };
        let preset = Some("preset".into());
        let previous = vec![part(1), part(2)];
        let appended = vec![part(1), part(2), part(3)];
        let changed = vec![part(1), part(9), part(3)];
        let same = |view: &[super::ViewPart]| {
            keep_sig(
                &engine,
                &preset,
                Some("system"),
                view,
                CacheTtl::OneHour,
                "approve-all",
            )
        };
        assert_eq!(
            same(&previous),
            same(common_view_prefix(&previous, &appended))
        );
        assert_ne!(
            same(&previous),
            same(common_view_prefix(&previous, &changed))
        );
    }

    #[test]
    fn a_part_rebuilt_unbuilt_by_compaction_shortens_the_prefix() {
        // Compaction rewrites a part's content; its unbuilt bit flips, so the
        // identity no longer matches the kept view and the prefix stops there.
        let previous = vec![part(1), part(2), part(3)];
        let compacted = vec![part(1), (NodeId::new(1, 2), true), part(3)];
        assert_eq!(common_view_prefix(&previous, &compacted), vec![part(1)]);
    }

    #[test]
    fn a_changed_system_prompt_or_preset_retires_the_kept_session() {
        let engine = TurnEngine {
            harness: "claude-sr".into(),
            model: Some("model".into()),
            effort: Some("medium".into()),
            speed: None,
        };
        let view = vec![part(1), part(2)];
        let base = keep_sig(
            &engine,
            &Some("preset".into()),
            Some("system"),
            &view,
            CacheTtl::OneHour,
            "approve-all",
        );
        let other_system = keep_sig(
            &engine,
            &Some("preset".into()),
            Some("system changed"),
            &view,
            CacheTtl::OneHour,
            "approve-all",
        );
        let other_preset = keep_sig(
            &engine,
            &Some("other-preset".into()),
            Some("system"),
            &view,
            CacheTtl::OneHour,
            "approve-all",
        );
        assert_ne!(base, other_system, "a system prompt change must retire");
        assert_ne!(base, other_preset, "a preset change must retire");
    }
}

/// The shape of a turn session: a kept one serves only a turn of the same
/// harness, model, effort, preset, system prompt, view prefix and TTL.
fn keep_sig(
    engine: &crate::engine::TurnEngine,
    preset: &Option<String>,
    system: Option<&str>,
    view_prefix: &[ViewPart],
    ttl: CacheTtl,
    policy: &str,
) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    (
        &engine.harness,
        &engine.model,
        &engine.effort,
        preset,
        system,
        view_prefix,
        ttl.as_str(),
        policy,
    )
        .hash(&mut h);
    h.finish()
}

impl Brain {
    /// Records the session a turn kept for the next turn, or ends it when
    /// it should not serve one (its first request ran uncached, or its
    /// context is too large).
    fn keep_turn_session(&mut self, key: &str, outcome: &mut TurnOutcome) {
        let pending = self.keep_pending.take().filter(|p| p.key == key);
        let Some(kept) = outcome.kept.take() else {
            return;
        };
        let first = outcome.stats.first.unwrap_or_default();
        // The session's size at the turn's end (its last request), which the
        // next turn's first request starts from; else its first request.
        let tokens = kept
            .context
            .unwrap_or(first.input + first.cache_read + first.cache_write);
        // A cancelled turn with a message written to its harness and not read
        // (a steer the cancel left in Claude Code's queue, which acpmux takes
        // back only for another agent's message): the harness may still act
        // on it, and the next turn sends it again. Not kept.
        // Also a turn that ended by itself while a withdraw was asked: the
        // steer may still be read in a turn the session carries on.
        let steer_left = self.steer_left.as_deref() == Some(key)
            || (outcome.cancelled && self.steering.iter().any(|st| st.key == key));
        if steer_left {
            (self.log)(&format!(
                "turn {key}: a message it was sent is still unread in its session; not kept"
            ));
        }
        let uncached =
            first.cache_read == 0 && first.cache_write == 0 && first.input > UNCACHED_LIMIT;
        let conversation = self
            .state
            .turn
            .as_ref()
            .filter(|t| t.key == key)
            .and_then(|t| t.conversation.clone());
        let report_route = crate::state::ReportRecipient {
            answers: self
                .state
                .turn
                .as_ref()
                .filter(|t| t.key == key)
                .map(|t| t.answers.clone())
                .unwrap_or_default(),
            posted: None,
        };
        // The turn moved its running work to the background (`steer.rs`):
        // ending the session would kill that work and its promised report.
        // The runner read the move's answer before it finished; the brain's
        // own note of it (`SteerBackgrounded`) may come after this.
        let moved = self.moved.as_deref() == Some(key) || self.interrupt.moved_work();
        let can_keep = pending.is_some() && !uncached && !steer_left && tokens < KEEP_MAX_TOKENS;
        if uncached {
            (self.log)(&format!(
                "turn {key}: its session ran without prompt caching; not kept"
            ));
        }
        // A background bracket may start just after the runner's last
        // page. Even an oversized session gets one catch-up read and
        // an atomic close-if-idle, never an unconditional shutdown.
        if moved || outcome.drain_only || !can_keep {
            let reports = self
                .state
                .moved_reports
                .entry(kept.session.clone())
                .or_insert_with(|| super::MovedReports::new(kept.after, conversation));
            reports.report_route = report_route;
            if let Some(saved) = self.state.earlier_work.remove(&kept.session) {
                reports.earlier = Some(saved);
            }
            reports.drain_idle |= !moved && (outcome.ordinary_report || !outcome.drain_only);
            if let Some(cursor) = outcome.follow_after {
                reports.asks_after = Some(reports.asks_after.map_or(cursor, |was| was.min(cursor)));
            }
            // Foreground receipt recovery must commit before the
            // follower can close this session.
            if outcome.orphan.is_none() {
                self.check_moved(&kept.session, kept.after);
            }
            return;
        }
        if let Some(pending) = pending {
            self.state.kept_session = Some(kept.session.clone());
            let turn = KeptTurn {
                report_route,
                asks_after: outcome.follow_after,
                stopped: Default::default(),
                retry_read: None,
                kept,
                sig: pending.sig,
                view_identity: pending.view_identity,
                seen_end: pending
                    .first_unseen
                    .unwrap_or_else(|| self.chat.status().messages),
                tokens,
                conversation,
            };
            // On disk too, so the host that follows an update's handoff prompts it
            // again. Sessions with moved work have their own cursor.
            self.state.kept_turn = Some(turn.to_state());
            self.kept = Some(turn);
        }
    }
}

pub(super) fn done_entry(
    conversation: String,
    key: &str,
    answers: Vec<String>,
    pending: Vec<String>,
    session: String,
) -> crate::state::OutboxEntry {
    // The marker stays out of the thread of the message it
    // closes: the daemon counts every message of a thread as a
    // reply, so a threaded marker gave the person's message a
    // reply that opens to nothing, and Home quoted that message
    // above it (cmux#23810). Its `answers` close the work alone.
    let mut entry = answer_entry(conversation, key, "", answers, pending);
    if let cmux_conversation::Op::MessageSend { parts, .. } = &mut entry.op {
        *parts = vec![cmux_conversation::Part::Work {
            session,
            host: None,
            status: cmux_conversation::WorkStatus::Done,
            preview: None,
        }];
    }
    entry
}
