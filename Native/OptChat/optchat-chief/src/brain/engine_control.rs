//! chief.engine.get / chief.engine.set / chief.stop in the brain: the one
//! op behind the CLI's `chief-control` and the Home Chief Settings panel of
//! a Chief on a paired server (2026-10-08: the panel wrote the laptop's
//! engine.json while the server's brain ran claude-sr). The brain owns its
//! engine.json: a set is checked here (a harness acpmux does not have, an
//! effort no harness takes) and refused with a typed error, never saved
//! for a silent fallback at the next turn.
//!
//! Answer: `{"engine": {harness, model, effort, compactor_harness,
//! compactor_model, permission_mode, permission_mode_source, ...}, "choice": <engine.json>, "last_turn": <turn.end>|null,
//! "recent": [<turn.end>...], "offered": {"models": [{id, name, family?,
//! efforts?, fast?, aliases?, ...}...], "efforts": [...], "speeds": [...],
//! "harnesses": [{id, displayName, family, chiefFamily, kind, capabilities,
//! unavailable, unavailableReason?, ...}...], "skills": [{name, description,
//! source}...]}}` (harness_offer.rs; `skills` is what `/` lists in a Chief
//! composer, slash_skills.rs, so a phone or a Mac whose Chief host runs
//! elsewhere lists the same skills), or `{"error": {"code", "message"}}`.

use serde_json::{Value, json};

use super::{Brain, EngineRequest, Phase, ReactionFields};
use crate::engine::EngineChoice;

/// The efforts acpmux maps onto a harness (`default` clears the field).
pub const EFFORTS: &[&str] = &["minimal", "low", "medium", "high", "xhigh", "max"];

/// How many recent turn ends an answer carries.
const RECENT: usize = 5;

fn error(code: &str, message: impl Into<String>) -> Value {
    json!({"error": {"code": code, "message": message.into()}})
}

/// `default` (or empty) clears a field; an absent one stays.
fn apply(field: &mut Option<String>, value: Option<String>) {
    if let Some(value) = value {
        let value = value.trim();
        *field = (!value.is_empty() && value != "default").then(|| value.to_owned());
    }
}

/// The reaction-wake fields of a set over `choice`; Err: the refusal.
fn apply_reactions(choice: &mut EngineChoice, fields: ReactionFields) -> Result<(), Value> {
    apply(&mut choice.classifier_harness, fields.classifier_harness);
    apply(&mut choice.classifier_model, fields.classifier_model);
    if let Some(prompt) = fields.classifier_prompt {
        // A prompt keeps its own spacing; only `default` or empty clears it.
        choice.classifier_prompt =
            (!prompt.trim().is_empty() && prompt.trim() != "default").then_some(prompt);
    }
    if let Some(on) = fields.reactions_can_wake {
        choice.reactions_can_wake = match on.trim() {
            "" | "default" => None,
            "true" | "on" => Some(true),
            "false" | "off" => Some(false),
            other => {
                return Err(error(
                    "invalid_value",
                    format!("reactions_can_wake is true, false or default, not {other:?}"),
                ));
            }
        };
    }
    Ok(())
}

impl Brain {
    pub(super) fn engine_control(&mut self, request: EngineRequest) -> Value {
        let Some(file) = self.settings.engine_file.clone() else {
            return error(
                "engine_unavailable",
                "this Chief host has no engine.json (its engine is fixed at start)",
            );
        };
        let mut choice = crate::engine::load(&file);
        let prepared = self.compactor_options.as_deref().unwrap_or_default();
        let direct = crate::compactor::configured_models(
            &*self.agents,
            &crate::compactor::compactor_work(&self.file.mux_home()),
            prepared,
        );
        // Every engine the picker can switch the next turn to (harness_offer.rs).
        let harnesses = self
            .agents
            .harness_catalog()
            .map(|answer| {
                super::harness_offer::offered_harnesses(&answer, &self.settings.families, |h| {
                    self.family_of(h)
                })
            })
            .unwrap_or_else(|e| {
                (self.log)(&format!("engine answer: acpmux harnesses: {e}"));
                Vec::new()
            });
        let mut probe = Vec::new();
        if let EngineRequest::Set {
            harness,
            model,
            effort,
            speed,
            compactor_speed,
            compactor_harness,
            compactor_model,
            turn_routing,
            reactions,
        } = request
        {
            if let Some(value) = turn_routing {
                match crate::engine::parse_turn_routing(&value) {
                    Ok(value) => choice.turn_routing = value,
                    Err(reason) => return error("invalid_value", reason),
                }
            }
            if let Some(value) = reactions.computer.clone() {
                match crate::engine::parse_computer(&value) {
                    Ok(value) => choice.computer = value,
                    Err(reason) => return error("invalid_value", reason),
                }
            }
            if let Some(value) = reactions.permission_mode.clone() {
                match crate::engine::parse_mode_flag(&value) {
                    Ok(value) => choice.permission_mode = value,
                    Err(reason) => return error("invalid_value", reason),
                }
            }
            // A speed the target harness has (the turns' after this set;
            // the compactor's when acpmux says its family).
            let s = &self.settings;
            // A value this set names (`default` clears instead).
            let set = |value: &Option<String>| {
                value
                    .as_deref()
                    .map(str::trim)
                    .filter(|h| !h.is_empty() && *h != "default")
                    .map(str::to_owned)
            };
            let turn_harness = set(&harness)
                .or_else(|| choice.harness.clone())
                .unwrap_or_else(|| s.harness.clone());
            // The compactor's family after this set: the set harness's, else
            // the turns' (compaction follows the turns' harness,
            // compactor_follow.rs).
            let compactor_family = match &compactor_harness {
                Some(_) => set(&compactor_harness),
                None => choice.compactor_harness.clone(),
            }
            .map_or_else(|| self.family_of(&turn_harness), |h| self.family_of(&h));
            for (value, family) in [
                (&speed, self.family_of(&turn_harness)),
                (&compactor_speed, compactor_family),
            ] {
                if let Some(v) = value.as_deref()
                    && let Err(reason) = crate::engine::check_speed(v, family)
                {
                    return error("invalid_speed", reason);
                }
            }
            for h in [
                set(&harness),
                set(&compactor_harness),
                set(&reactions.classifier_harness),
            ]
            .into_iter()
            .flatten()
            {
                if !self.settings.families.is_empty() && !self.settings.families.contains_key(&h) {
                    let known: Vec<&str> =
                        self.settings.families.keys().map(String::as_str).collect();
                    return error(
                        "unknown_harness",
                        format!(
                            "acpmux on this host has no harness {h} (it has {})",
                            known.join(", ")
                        ),
                    );
                }
            }
            if let Some(e) = effort.as_deref().map(str::trim)
                && !e.is_empty()
                && e != "default"
                && !EFFORTS.contains(&e)
            {
                return error(
                    "invalid_effort",
                    format!("effort {e} is not one of default, {}", EFFORTS.join(", ")),
                );
            }
            // acpmux probed only the harnesses the Chief used at its start
            // (ACPMUX_PROBE_HARNESSES): a new turn harness is probed now.
            probe.extend(set(&harness));
            let summary = set(&compactor_harness);
            let editing_summary = compactor_harness.is_some() || compactor_model.is_some();
            apply(&mut choice.harness, harness);
            apply(&mut choice.model, model);
            apply(&mut choice.effort, effort);
            apply(&mut choice.speed, speed);
            apply(&mut choice.compactor_speed, compactor_speed);
            apply(&mut choice.compactor_harness, compactor_harness);
            apply(&mut choice.compactor_model, compactor_model);
            // A stale menu or an old client must not persist a route that
            // cannot be used. Unrelated edits and clearing it still work.
            if editing_summary
                && let Some(model) = choice
                    .compactor_model
                    .as_deref()
                    .and_then(|m| m.strip_prefix("direct:"))
                && !choice
                    .compactor_harness
                    .as_ref()
                    .and_then(|h| direct.get(h))
                    .is_some_and(|rows| rows.iter().any(|(id, ..)| *id == model))
            {
                return error(
                    "unavailable_compactor",
                    "This summary model is unavailable on the Chief host. Choose a listed model or reset to default.",
                );
            }
            if editing_summary
                && let Some(selected) = &choice.compactor_harness
                && !choice
                    .compactor_model
                    .as_deref()
                    .is_some_and(|m| m.starts_with("direct:"))
            {
                let row = harnesses
                    .iter()
                    .find(|h| h["id"].as_str() == Some(selected.as_str()));
                if row.is_some_and(|h| h["summaryApiOnly"] == true) {
                    return error(
                        "unavailable_compactor",
                        "Pi cannot run a tool-free agent session. Choose an available API summary model or another harness in Memory summaries.",
                    );
                }
                // A custom Pi adapter can support agent summaries. A stale
                // picker cannot establish that capability during an outage.
                if selected == "pi" && !row.is_some_and(|h| h["unavailable"] == false) {
                    return error(
                        "unavailable_compactor",
                        "Chief cannot verify the Pi adapter. Refresh Memory summaries or choose another harness.",
                    );
                }
            }
            if let Err(e) = apply_reactions(&mut choice, *reactions) {
                return e;
            }
            let previous = self.summary_route.as_ref().map(|pick| pick());
            if let Err(e) = crate::engine::save(&file, &choice) {
                return error("write_failed", format!("{}: {e}", file.display()));
            }
            if previous != self.summary_route.as_ref().map(|pick| pick()) {
                self.chat.compactor_changed();
            }
            (self.log)(&format!(
                "engine set: {}",
                serde_json::to_string(&choice).unwrap_or_default()
            ));
            // A newly chosen local summary harness may have no cached
            // list yet. Never start a coding agent for a direct API pick.
            if let Some(h) = summary
                && choice.compactor_model.is_none()
                && prepared.contains(&h)
                && !h.contains('/')
                && !probe.contains(&h)
            {
                probe.push(h);
            }
        }
        self.engine_answer(&choice, &probe, &direct, harnesses)
    }

    fn engine_answer(
        &self,
        choice: &EngineChoice,
        probe: &[String],
        direct: &crate::compactor::DirectModels,
        harnesses: Vec<Value>,
    ) -> Value {
        // The reaction classifier this Chief runs now (its engine.json over
        // the user's cmux.json, reaction_wake.rs).
        let reactions = self.reaction_config_for(choice);
        let permission = self.chief_permission_mode(choice);
        let s = &self.settings;
        let engine = self.resolve_engine(choice);
        let ends: Vec<Value> = s
            .trace_dir
            .as_deref()
            .and_then(|dir| crate::report::read(dir, 0).ok())
            .unwrap_or_default()
            .into_iter()
            .filter(|e| e["ev"] == "turn.end")
            .collect();
        let recent: Vec<Value> = ends.iter().rev().take(RECENT).map(turn_summary).collect();
        // The picker's lists: acpmux's models for the turn harness (none
        // when it does not answer; the panel then keeps the current one).
        let catalog = self
            .agents
            .model_catalog(&engine.harness, probe)
            .unwrap_or_else(|e| {
                (self.log)(&format!("engine answer: acpmux models: {e}"));
                Default::default()
            });
        let mut models = catalog.offered(&engine.harness);
        with_default_row(&mut models, || catalog.default_model(&engine.harness));
        // What the turns on this engine actually run: the model that answered the newest turn
        // asked for this same harness and model (Claude Code's own default for the account can be
        // Sonnet while acpmux's catalog guesses Opus). A pick since then names no served model
        // until a turn runs on it.
        let family = self.family_of(&engine.harness);
        let codex_default = family == crate::acpmux::Family::Codex && engine.model.is_none();
        let profile = s.codex_default_model.as_ref().filter(|_| codex_default);
        // Each host installs a fresh private profile. A previous host's
        // receipt or one before a model-less answer cannot name its default.
        // Keep the full turn history in the recent list above.
        let receipts = if codex_default {
            ends.iter()
                .rev()
                .find(|end| {
                    end["ts"].as_u64().is_some_and(|ts| ts >= self.born_ms)
                        && end["harness"].as_str() == Some(&engine.harness)
                        && end["model"].as_str().is_none()
                })
                .map(std::slice::from_ref)
                .unwrap_or_default()
        } else {
            ends.as_slice()
        };
        let served_model =
            served_model(receipts, &engine.harness, engine.model.as_deref(), &models);
        let effective = served_model.as_ref().or(engine.model.as_ref()).or(profile);
        if choice.model.is_none()
            && let Some(model) = effective
        {
            follow_served_default(&mut models, model);
        }
        if catalog.allows_profile_models(&engine.harness) {
            include_profile_models(&mut models, &engine.harness, &harnesses, || {
                crate::compactor::opencode_turn_models(&*self.agents, &s.session_dir)
            });
        }
        // The speeds the turns' harness runs (Fast only on codex), as a set checks.
        let speeds: Vec<&str> = crate::engine::SPEEDS
            .iter()
            .copied()
            .filter(|speed| crate::engine::check_speed(speed, family).is_ok())
            .collect();
        // The summary picker follows its own selection. Expand just one
        // harness's models: individual catalogs can contain hundreds.
        let summary = choice
            .compactor_harness
            .as_deref()
            .unwrap_or(&engine.harness);
        let compactors = super::harness_offer::offered_compactors(
            &harnesses,
            self.compactor_options.as_deref().unwrap_or_default(),
            direct,
            summary,
            catalog.models(summary),
            catalog.bundled_only(summary),
        );
        let can_reset = self.compactor_options.is_some()
            && (choice.compactor_harness.is_some() || choice.compactor_model.is_some());
        // What `/` lists in a Chief composer (slash_skills.rs): a phone or a
        // Mac whose Chief host runs elsewhere cannot read these folders.
        let skills = offered_skills(&crate::slash_skills::catalog(
            &self.file.mux_home(),
            &crate::compactor::user_claude_home(),
        ));
        json!({
            "engine": {
                "harness": engine.harness,
                // What the turns run: the model that answered the last turn on this engine,
                // else the one asked for (none: the harness's default, the `default` row's).
                "model": effective,
                "served_model": served_model,
                // The phone's flag: `model` is what the default runs (no model chosen).
                "model_is_default": choice.model.is_none() && effective.is_some(),
                "effort": engine.effort,
                "auxiliary_harness": self.auxiliary_harness.as_ref().map(|route| route()).or_else(|| self.compactor_harness()),
                "compactor_harness": choice.compactor_harness,
                "compactor_model": choice.compactor_model,
                "speed": engine.speed.as_deref().unwrap_or("default"),
                "compactor_speed": choice.compactor_speed.as_deref().unwrap_or("default"),
                "classifier_harness": reactions.harness,
                "classifier_model": reactions.model,
                "classifier_prompt": if reactions.prompt == crate::brain::reaction_wake::DEFAULT_PROMPT {
                    ""
                } else {
                    reactions.prompt.as_str()
                },
                "reactions_can_wake": reactions.can_wake,
                "turn_routing": choice.turn_routing.as_deref().unwrap_or("off"),
                // What the next Claude turn runs in, and what chose it (cmux#37392).
                "permission_mode": permission.0,
                "permission_mode_source": permission.1,
            },
            "choice": choice,
            "last_turn": recent.first().cloned().unwrap_or(Value::Null),
            "recent": recent,
            "offered": {"models": models, "efforts": EFFORTS, "speeds": speeds, "harnesses": harnesses, "compactors": compactors, "canResetCompactor": can_reset, "skills": skills},
            // The open-source brains (brain_home.rs): `{family: {state, reason?, harness?,
            // base_url?, fallback?}}`, so a picker shows which one runs and why one does not.
            "brains": self.settings.brains.root.as_deref().map(crate::brain_home::load_states).unwrap_or_default(),
        })
    }

    /// chief.stop: a running turn stops as for a newer message, and its end
    /// posts nothing: the owner already knows they stopped it.
    /// Subagents at work go on: only their own stop (chief.stop {name}) or a
    /// control cancel stops one (2026-10-20: a Home stop while the Chief
    /// worked stopped every subagent).
    pub(super) fn owner_stop(&mut self) -> Value {
        self.stop_with_reply(None)
    }

    pub(super) fn stop_with_reply(
        &mut self,
        reply: Option<std::sync::mpsc::Sender<Value>>,
    ) -> Value {
        let mut target = None;
        let result = self.record_stop(&mut target);
        // The owner waits for the durable decision. Journal reads and
        // conditional closes can take longer than the client deadline.
        if let Some(reply) = reply {
            let _ = reply.send(result.clone());
        }
        if let Some(session) = target
            && self.agents_up
        {
            self.adopt_after_stop(&session);
            self.maybe_start_turn();
        }
        result
    }

    fn record_stop(&mut self, selected: &mut Option<String>) -> Value {
        let turn = self.phase == Phase::Running;
        // A new turn or owner message clears Continue. Until then a
        // second click belongs to the same Stop, even if the session
        // closed between clicks and only older cleanup remains.
        if !turn && self.state.stopped_reply.is_some() && !self.state.orphans.is_empty() {
            return json!({"stopped":true});
        }
        // During an outage the foreground worker may already have
        // exited while the daemon has yet to report its status. Only
        // the interrupted main reply is a Stop target, never a child
        // or an older session left behind for cleanup.
        // A daemon timeout can leave an older cleanup record as
        // adopted_turn. The most recent main reply still owns Stop.
        let target = {
            self.state
                .orphans
                .iter()
                .rev()
                .find_map(|o| {
                    // The first summary can be stale while the journal is
                    // still pending. Only a retired receipt is cleanup-only.
                    if self.idle_misses.get(&o.session).is_some_and(|n| *n >= 2) {
                        return None;
                    }
                    let here = self
                        .state
                        .orphan_conversations
                        .get(&o.session)
                        .is_none_or(|id| Some(id) == self.state.conversation.as_ref());
                    (here
                        && (o.owner_stopped || self.state.orphan_replies.contains_key(&o.session)))
                    .then_some(&o.session)
                })
                .or(self.adopted_turn.as_ref())
        };
        if !turn
            && let Some(session) = target.cloned()
            && let Some(orphan) = self.state.orphans.iter_mut().find(|o| o.session == session)
        {
            // Stop still belongs to this command while a replacement
            // host waits for it. Persist before attempting cancellation.
            // The first click consumes the reply ledger. A repeated
            // click during the drain must never fall through to an
            // older command or replace the saved Continue messages.
            if orphan.owner_stopped {
                return json!({"stopped":true});
            }
            orphan.owner_stopped = true;
            if let Some(stopped) = self.state.orphan_replies.remove(&session) {
                self.state.stopped_reply = Some(crate::state::StoppedReply {
                    messages: self
                        .state
                        .awaiting
                        .iter()
                        .filter(|a| stopped.answers.contains(&a.id))
                        .cloned()
                        .collect(),
                    requires_approval: stopped.requires_approval,
                });
                self.state
                    .awaiting
                    .retain(|a| !stopped.answers.contains(&a.id));
                let home = self.state.conversation.as_ref();
                self.state
                    .relay_waiters
                    .retain(|id, chat| Some(&*chat) != home || !stopped.answers.contains(id));
                self.state.consume_carried(&stopped.answers);
                // A nudge may predate the reconnect. The independent
                // due dates of any unrelated messages remain armed.
                self.queue.retain(|q| !super::reply_ledger::is_nudge(q));
            }
            self.state.resumes.retain(|r| r.conversation.is_some());
            self.queue.retain(|q| {
                q.conversation.is_some() || !matches!(q.source, super::Source::Resume { .. })
            });
            if let Err(e) = self.file.save_with(&self.state, Vec::new()) {
                (self.log)(&format!("saving the Stop request failed: {e}"));
                self.fatal = Some("could not persist Stop".to_owned());
                return json!({"stopped":false,"error":"could not persist Stop"});
            }
            *selected = Some(session);
            return json!({"stopped": true});
        }
        if turn {
            if let Some(active) = self.state.turn.as_mut() {
                active.owner_stopped = true;
                active.pending_steer.clear();
                active.confirmed_steer.clear();
            }
            self.stop_turn_input();
            if self.turn_side().is_none() {
                let answers = self
                    .state
                    .turn
                    .as_ref()
                    .map(|t| t.answers.clone())
                    .unwrap_or_default();
                self.state.stopped_reply = Some(crate::state::StoppedReply {
                    messages: self
                        .state
                        .awaiting
                        .iter()
                        .filter(|a| answers.contains(&a.id))
                        .cloned()
                        .collect(),
                    requires_approval: self.turn_ask,
                });
            }
            self.save();
            self.owner_stopped = true;
            self.interrupt.request_hard();
            (self.log)("the owner stopped the running turn");
            self.release_turn_end();
        }
        json!({"stopped": turn})
    }
}

/// How many skills `offered.skills` names, and how many characters of a
/// description it keeps: a menu row shows one line, and the daemon refuses
/// an answer over 1 MiB (cmux-tui chief_control.rs `MAX_REPLY_BYTES`).
const OFFERED_SKILLS: usize = 1000;
const SKILL_DESCRIPTION_CHARS: usize = 300;

/// `offered.skills`: each listed skill as `{name, description, source}`,
/// `source` one of `chief`, `claude` or `plugin:<plugin>`, in lookup order.
fn offered_skills(skills: &[crate::slash_skills::SlashSkill]) -> Vec<Value> {
    use crate::slash_skills::Source;
    skills
        .iter()
        .take(OFFERED_SKILLS)
        .map(|s| {
            let source = match s.source {
                Source::Chief => "chief".to_owned(),
                Source::Claude => "claude".to_owned(),
                Source::Plugin => {
                    let plugin = s.skill.name.split(':').next().unwrap_or_default();
                    format!("plugin:{plugin}")
                }
            };
            let description: String = s
                .skill
                .description
                .chars()
                .take(SKILL_DESCRIPTION_CHARS)
                .collect();
            json!({"name": s.skill.name, "description": description, "source": source})
        })
        .collect()
}

/// The fields of a `turn.end` an engine panel shows.
fn turn_summary(end: &Value) -> Value {
    json!({
        "turn": end["turn"],
        "ts": end["ts"],
        "status": end["status"],
        "harness": end["harness"],
        "harness_profile": end["harness_profile"],
        // What answered (the harness's own report), else what was asked for (an older trace):
        // every panel that reads `recent` names the model that ran.
        "model": if end["served_model"].is_string() { &end["served_model"] } else { &end["model"] },
        "requested_model": end["model"],
        "effort": end["effort"],
        "ms": end["ms"],
        "tools": end["tools"],
        "tool_errors": end["tool_errors"],
        "cost_usd": end["cost_usd"],
        "usage": end["usage"],
        "reply": end["reply"]["prefix"],
        "error": end["error"]["prefix"],
    })
}

/// The model that answered the newest of `ends` (oldest first) that ran on `harness` asked for
/// `model` (None: the harness's own default), as the offered row it is (`models`), else as the
/// harness named it; None when no such turn said what answered.
fn served_model(
    ends: &[Value],
    harness: &str,
    model: Option<&str>,
    models: &[Value],
) -> Option<String> {
    let served = ends.iter().rev().find_map(|end| {
        let same = end["harness"].as_str() == Some(harness) && end["model"].as_str() == model;
        same.then(|| end["served_model"].as_str().filter(|id| !id.is_empty()))
            .flatten()
    })?;
    Some(offered_row(served, models).unwrap_or(served).to_owned())
}

/// OpenCode's background probe can omit configured providers until the
/// first session. Only offer models declared by this exact launcher. The
/// model ID goes to OpenCode as usual. No direct API turns, effort guesses
/// or changes to the default model and its receipts.
fn include_profile_models(
    models: &mut Vec<Value>,
    harness: &str,
    harnesses: &[Value],
    read: impl FnOnce() -> Vec<(&'static str, String)>,
) {
    if harness != "opencode"
        || !harnesses
            .iter()
            .any(|h| h["id"] == harness && h["unavailable"] == false)
    {
        return;
    }
    for (model, title) in read() {
        if offered_row(model, models).is_none() {
            models.push(
                json!({"id": model, "name": format!("{title} · Morph Ultra (opencode.json)")}),
            );
        }
    }
}

/// The offered row for a model id the API named: the row with that id or alias, else the row of
/// the id without its snapshot date (`claude-sonnet-5-5-20261101` is `claude-sonnet-5-5`).
fn offered_row<'a>(id: &str, models: &'a [Value]) -> Option<&'a str> {
    let row = |id: &str| {
        models.iter().find_map(|m| {
            let own = m["id"].as_str()?;
            let alias = m["aliases"]
                .as_array()
                .is_some_and(|a| a.iter().any(|x| x == id));
            (own != "default" && (own == id || alias)).then_some(own)
        })
    };
    row(id).or_else(|| {
        let (base, date) = id.rsplit_once('-')?;
        (date.len() == 8 && date.bytes().all(|b| b.is_ascii_digit()))
            .then(|| row(base))
            .flatten()
    })
}

/// Makes the `default` row (what runs while no model is chosen) name `served`, the model that
/// answered the last turn on the default, over acpmux's guess of it (`resolvedModel`, from
/// Claude Code's probe or the catalog): the Chief card, the phone and `cmux chief engine` read
/// the row. `resolves_to` is the phone's name for it.
fn follow_served_default(models: &mut Vec<Value>, served: &str) {
    if let Some(row) = models.iter_mut().find(|m| m["id"] == "default") {
        row["resolvedModel"] = json!(served);
        row["resolves_to"] = json!(served);
    } else if !models.is_empty() {
        models.push(json!({"id": "default", "name": "default", "resolvedModel": served, "resolves_to": served}));
    }
}

/// Adds the `default` row the Chief card reads as what runs while no model is
/// chosen (`resolvedModel`, as Claude Code's own "default" row carries): the
/// harness's catalog default (`default`). Without it the card selected its
/// first row: right after a switch to Codex, before acpmux's probe of it
/// answered, that was "GPT-6.1 Sol Healthcare" rather than GPT-6.2 Sol. A list
/// that has a `default` row, or does not offer the default, is left alone.
fn with_default_row(models: &mut Vec<Value>, default: impl FnOnce() -> Option<String>) {
    if models.is_empty() || models.iter().any(|m| m["id"] == "default") {
        return;
    }
    let Some(id) = default() else { return };
    if models.iter().any(|m| m["id"] == id.as_str()) {
        models.push(json!({"id": "default", "name": "default", "resolvedModel": id}));
    }
}

#[cfg(test)]
mod served_model_tests {
    use serde_json::json;

    use super::served_model;

    fn catalog() -> Vec<serde_json::Value> {
        vec![
            json!({"id": "default", "resolvedModel": "claude-opus-5-5"}),
            json!({"id": "claude-opus-5-5", "aliases": ["opus"]}),
            json!({"id": "claude-sonnet-5-5", "aliases": ["sonnet"]}),
        ]
    }

    #[test]
    fn the_newest_turn_on_this_engine_names_what_runs() {
        // Santiago, build 117: no model chosen, acpmux's default row says Opus, Claude Code ran Sonnet.
        let ends = vec![
            json!({"harness": "claude", "model": null, "served_model": "claude-opus-5-5"}),
            json!({"harness": "claude", "model": null, "served_model": "claude-sonnet-5-5-20261101"}),
        ];
        assert_eq!(
            served_model(&ends, "claude", None, &catalog()).as_deref(),
            Some("claude-sonnet-5-5")
        );
    }

    #[test]
    fn a_turn_on_another_engine_or_without_a_report_names_nothing() {
        let ends = vec![
            json!({"harness": "claude", "model": null, "served_model": "claude-sonnet-5-5"}),
            // A newer pick (Opus) has not run yet, and a codex turn is another engine.
            json!({"harness": "codex", "model": null, "served_model": "gpt-6.2-sol"}),
        ];
        assert_eq!(
            served_model(&ends, "claude", Some("claude-opus-5-5"), &catalog()),
            None
        );
        assert_eq!(
            served_model(&ends, "claude", None, &catalog()).as_deref(),
            Some("claude-sonnet-5-5")
        );
        // An older brain's trace names no served model.
        let old = vec![json!({"harness": "claude", "model": null})];
        assert_eq!(served_model(&old, "claude", None, &catalog()), None);
        // A model the catalog lacks keeps the harness's own id.
        let unlisted =
            vec![json!({"harness": "claude", "model": null, "served_model": "claude-mythos-6"})];
        assert_eq!(
            served_model(&unlisted, "claude", None, &catalog()).as_deref(),
            Some("claude-mythos-6")
        );
    }
}

#[cfg(test)]
mod served_default_tests {
    use serde_json::json;

    use super::{follow_served_default, turn_summary};

    #[test]
    fn the_default_row_names_the_model_that_answered() {
        let mut models = vec![
            json!({"id": "default", "name": "default", "resolvedModel": "claude-opus-5-5"}),
            json!({"id": "claude-opus-5-5"}),
            json!({"id": "claude-sonnet-5-5"}),
        ];
        follow_served_default(&mut models, "claude-sonnet-5-5");
        assert_eq!(models[0]["resolvedModel"], "claude-sonnet-5-5");
        assert_eq!(models[0]["resolves_to"], "claude-sonnet-5-5");
        // A list without a default row gets one; an empty list (acpmux did not answer) stays empty.
        let mut bare = vec![
            json!({"id": "claude-opus-5-5"}),
            json!({"id": "claude-sonnet-5-5"}),
        ];
        follow_served_default(&mut bare, "claude-sonnet-5-5");
        assert_eq!(bare.last().unwrap()["resolvedModel"], "claude-sonnet-5-5");
        let mut empty = Vec::new();
        follow_served_default(&mut empty, "claude-sonnet-5-5");
        assert!(empty.is_empty());
    }

    #[test]
    fn a_recent_turn_names_the_model_that_answered() {
        let end = json!({"ev": "turn.end", "harness": "claude", "model": null, "served_model": "claude-sonnet-5-5"});
        assert_eq!(turn_summary(&end)["model"], "claude-sonnet-5-5");
        assert_eq!(turn_summary(&end)["requested_model"], json!(null));
        let old = json!({"ev": "turn.end", "harness": "claude", "model": "claude-opus-5-5"});
        assert_eq!(turn_summary(&old)["model"], "claude-opus-5-5");
    }
}

#[cfg(test)]
mod profile_menu_tests {
    use super::*;

    const FLASH: &str = "morph-ultra/morph-dsv41flash";
    const KIMI: &str = "morph-ultra/morph-kimik31";

    #[test]
    fn configured_opencode_models_fill_a_gap_without_changing_live_rows() {
        let read = || vec![(FLASH, "My Flash".to_owned()), (KIMI, "Kimi".to_owned())];
        let original = vec![
            json!({"id":"default","resolvedModel":"cloud/one"}),
            json!({"id":"cloud/one","efforts":["high"]}),
            json!({"id":"canonical","aliases":[KIMI],"name":"Custom"}),
        ];
        let offer = |harness: &str, unavailable: bool| {
            let mut rows = original.clone();
            let hosts = [json!({"id":"opencode","unavailable":unavailable})];
            include_profile_models(&mut rows, harness, &hosts, read);
            rows
        };
        assert_eq!(offer("pi", false), original);
        assert_eq!(offer("opencode", true), original);
        let rows = offer("opencode", false);
        assert_eq!(rows[..3], original);
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[3]["id"], FLASH);
        assert_eq!(rows[3]["name"], "My Flash · Morph Ultra (opencode.json)");
        let mut again = rows.clone();
        let hosts = [json!({"id":"opencode","unavailable":false})];
        include_profile_models(&mut again, "opencode", &hosts, read);
        assert_eq!(again, rows);
    }
}

#[cfg(test)]
mod default_row_tests {
    use serde_json::json;

    use super::with_default_row;

    #[test]
    fn the_harness_default_becomes_the_default_row() {
        let mut models = vec![
            json!({"id": "gpt-6.1-sol-healthcare"}),
            json!({"id": "gpt-6.2-sol"}),
        ];
        with_default_row(&mut models, || Some("gpt-6.2-sol".into()));
        assert_eq!(
            models.last(),
            Some(&json!({"id": "default", "name": "default", "resolvedModel": "gpt-6.2-sol"}))
        );
    }

    #[test]
    fn a_list_with_a_default_row_or_without_the_default_is_left_alone() {
        let claude = vec![
            json!({"id": "default", "resolvedModel": "claude-opus-5-5"}),
            json!({"id": "opus"}),
        ];
        let mut kept = claude.clone();
        with_default_row(&mut kept, || {
            panic!("a list with a default row asks nothing")
        });
        assert_eq!(kept, claude);
        let mut missing = vec![json!({"id": "gpt-6.2-astra"})];
        with_default_row(&mut missing, || Some("gpt-6.2-sol".into()));
        assert_eq!(missing, vec![json!({"id": "gpt-6.2-astra"})]);
        let mut empty = Vec::new();
        with_default_row(&mut empty, || Some("gpt-6.2-sol".into()));
        assert!(empty.is_empty());
        let mut unknown = vec![json!({"id": "gpt-6.2-sol"})];
        with_default_row(&mut unknown, || None);
        assert_eq!(unknown, vec![json!({"id": "gpt-6.2-sol"})]);
    }
}
