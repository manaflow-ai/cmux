//! Part of `Hub`; see `hub/mod.rs`. The model and effort a new chat starts
//! on when its request names none (cx-qtmy2, cx-fusxy; Lawrence 2026-10-13):
//!
//! 0. the cmux settings `agents.defaults.<family>.model` and `.effort`
//!    (`model_settings.rs`, Settings > Agents): what the person chose for every
//!    new chat of Claude Code or Codex. Above the saved default, which every
//!    pick in a chat rewrites; shown to the app as `saved`, the person's choice;
//! 1. the saved default in config.json `defaults` (family, then profile):
//!    what `acpmux defaults <family> model=… effort=…` sets, and what the
//!    person's pick in a chat writes (`note_pick`: the app pane's
//!    `session/set_model` or effort `session/set_config_option`), so a pick
//!    carries to the next new chat and across restarts;
//! 2. the harness CLI's own config (`harness_config`, cx-uq9xi; Leo
//!    2026-10-14): Codex's config.toml `model` and `model_reasoning_effort`,
//!    Claude Code's settings.json `model` (a `[1m]` variant suffix dropped),
//!    when the catalog lists that model (an alias names its id); the effort
//!    when it fits the running model and the config names no model or one the
//!    catalog lists. Codex runs the model its config.toml names even when the
//!    catalog does not list it (a provider's own model, or one newer than the
//!    snapshot), with the config's effort, as raw `codex` does (user
//!    2026-10-20). The file is read only when the saved default leaves a
//!    value open;
//! 3. the model and effort Codex advertises for this profile, falling back
//!    to the curated catalog when the profile supplies no answer.
//!
//! An explicit value in the request, a preset, a folder profile, a
//! profile's own `model`/`effort` (or a model in its argv or env) and an
//! adopted conversation keep today's chain (`new_session`). A start value
//! the harness refuses (a retired model, an effort the model lacks) is
//! skipped with a warning and a `start_default_skipped` event: the chat then
//! runs the harness's own default and is never refused for it.

use super::*;

use crate::catalog::CatalogHarness;
use cmux_json::JsonSet as _;

/// Longest model id or effort a pick saves (the pane's own limits).
const MAX_VALUE: usize = 256;

/// Whether `id` (a harness's own option id) carries thinking effort.
pub(super) fn is_effort_id(id: &str) -> bool {
    super::model_options::EFFORT_OPTION_IDS.contains(&id)
}

/// The effort a `session/set_config_option` sets, if it sets one: an effort
/// option's value, or Claude Code's Ultracode switch (on runs `ultracode`,
/// off leaves xhigh).
pub(super) fn effort_of<'a>(config_id: &str, value: &'a Value) -> Option<&'a str> {
    if config_id == crate::claude_stdio::ULTRACODE_OPTION {
        return Some(if value == "on" { "ultracode" } else { "xhigh" });
    }
    if is_effort_id(config_id) { value.as_str() } else { None }
}

/// Records that `session` runs `model` now. A model change can reset the
/// harness's effort (Codex does), so the recorded effort is dropped.
pub(super) fn model_applied(session: &Session, model: &str) {
    let mut applied = session.applied.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    applied.model = Some(model.to_owned());
    applied.effort = None;
}

/// An attaching new chat already has an authoritative start effort. Keep that answer in
/// its first listed/attached summary until any options arrive, including an empty list.
/// No config read on the render path; the create resolved the value before publishing it.
pub(super) fn pending_effort(session: &Session, meta: &SessionMeta) -> Option<String> {
    if meta.turn_count != 0 || meta.config_options.is_some() {
        return None;
    }
    session.pending_start_effort.get().cloned()
}

/// Env keys that choose a harness's main model (not a background or
/// subagent model such as `ANTHROPIC_SMALL_FAST_MODEL`).
const MAIN_MODEL_ENV: [&str; 5] =
    ["ANTHROPIC_MODEL", "OPENAI_MODEL", "CODEX_MODEL", "GEMINI_MODEL", "MODEL"];

/// Interpreters whose `-m` names a module, not a model.
const INTERPRETERS: [&str; 7] = ["python", "node", "ruby", "perl", "bun", "deno", "uv"];

/// Whether a profile chooses its main model itself: `--model`, `--model=…`,
/// `-m` (not after an interpreter), `-c`/`--config model=…` in its argv, or a
/// main-model key in its env or its defaults' env. Then no start model is
/// set over it.
pub(super) fn profile_sets_model(
    profile: &HarnessProfile,
    defaults_env: &std::collections::BTreeMap<String, String>,
) -> bool {
    let argv = &profile.argv;
    let program = argv.first().map(|a| {
        std::path::Path::new(a)
            .file_name()
            .map(|f| f.to_string_lossy().to_lowercase())
            .unwrap_or_default()
    });
    let interpreter =
        program.as_deref().is_some_and(|p| INTERPRETERS.iter().any(|i| p.starts_with(i)));
    let in_argv = argv.iter().enumerate().any(|(i, a)| {
        a == "--model"
            || a.starts_with("--model=")
            || (a == "-m" && !interpreter)
            || ((a == "-c" || a == "--config")
                && argv.get(i + 1).is_some_and(|v| v.trim_start().starts_with("model=")))
    });
    let in_env = |env: &std::collections::BTreeMap<String, String>| {
        env.keys().any(|k| MAIN_MODEL_ENV.contains(&k.to_ascii_uppercase().as_str()))
    };
    in_argv || in_env(&profile.env) || in_env(defaults_env)
}

/// Where a start value came from (`_acpmux/harnesses` `start.*Source`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum StartSource {
    /// config.json `defaults` (an `acpmux defaults` write or a pick), or the
    /// person's Settings row (`model_settings.rs`): both are their own choice.
    Saved,
    /// The profile's own `model`/`effort`.
    Profile,
    /// The harness CLI's own config or advertised default.
    Harness,
    /// The curated catalog's default.
    Catalog,
}

impl StartSource {
    fn as_str(self) -> &'static str {
        match self {
            StartSource::Saved => "saved",
            StartSource::Profile => "profile",
            StartSource::Harness => "harness",
            StartSource::Catalog => "catalog",
        }
    }
}

/// A start value and where it came from. Every start value is soft: a
/// refusal skips it (module docs).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct StartValue {
    pub value: String,
    pub source: StartSource,
}

/// The effort the person picked (a Settings row or their saved pick) that the
/// model the chat starts on does not offer. The chat starts on the model's own
/// level instead, the model stays as picked, and the pick itself is kept: the
/// app shows the mismatch on the effort chip (`start.effortUnfit`) and the chat
/// logs it (`start_default_skipped`) instead of changing anything silently
/// (Leo 2026-11-28: "never silently change the model when reasoning effort is
/// unsupported; show the incompatibility and keep the human's choice").
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct UnfitEffort {
    pub effort: String,
    pub model: String,
}

/// The request and its defaults, resolved once before creating the session.
pub(super) struct SessionStart {
    pub model: Option<String>,
    pub model_from_catalog: bool,
    pub model_soft: bool,
    pub effort: Option<String>,
    pub effort_soft: bool,
    pub service_tier: Option<String>,
    pub retry_effort: Option<String>,
    pub unfit_effort: Option<UnfitEffort>,
}

fn usable(value: &str) -> bool {
    !value.is_empty() && value.len() <= MAX_VALUE && value != "default"
}

impl Hub {
    /// `session/set_model`. The model the chat already runs (acpmux's start
    /// value, or the same pick again) is not sent again: a Codex model set
    /// resets its effort. Any other model is sent; from the app pane
    /// (`pick`), once the harness takes it, it is the person's saved pick.
    pub async fn client_set_model(
        self: &Arc<Self>,
        session: &Arc<Session>,
        model: &str,
        pick: bool,
    ) -> Result<Value, RpcError> {
        self.client_set_model_with_inference(session, model, pick, None).await
    }

    /// `session/set_model` with the optional cmux inference route selected by the pane.
    pub async fn client_set_model_with_inference(
        self: &Arc<Self>,
        session: &Arc<Session>,
        model: &str,
        pick: bool,
        inference_mode: Option<&str>,
    ) -> Result<Value, RpcError> {
        // As the catalog names it (`model_alias.rs`); the reply's `modelRewrite` says so, for
        // the CLI's `model X -> Y` line.
        let given = model;
        let canonical = self.rewrite_session_model(session, given, "set_model").await?;
        let model = canonical.as_str();
        let rewrite = (model != given.trim()).then(|| json!({"from": given.trim(), "to": model}));
        let with_rewrite = |mut r: Value| {
            if let (Some(rewrite), Some(obj)) = (&rewrite, r.as_object_mut()) {
                obj.insert("modelRewrite".into(), rewrite.clone());
            }
            r
        };
        let meta = session.meta();
        let wire_mode = crate::session_env::inference::model_change(
            &meta.session_env,
            &meta.harness,
            inference_mode,
        )?;
        let activate_cloud = wire_mode
            .filter(|_| crate::session_env::inference::stored(&meta.session_env).is_none());
        // Only a fresh draft can opt in. Saving a new Free pin on an unmarked fork
        // would make the next bridge treat the copied history as already shared.
        if activate_cloud == Some("free") && (meta.turn_count > 0 || meta.parent_id.is_some()) {
            return Err(crate::session_env::inference::new_chat());
        }
        // The bridge's initial selection can come from a machine cache. Only suppress a
        // pinned Cloud pick after this session has actually applied the same model.
        let applied = || {
            let state = session.applied.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            state.model.as_deref() == Some(model)
        };
        let runs = match super::model_options::current_model(&meta) {
            Some(current) => current == model && (wire_mode.is_none() || applied()),
            None => applied(),
        };
        if runs && activate_cloud.is_none() {
            return Ok(with_rewrite(json!({})));
        }
        let r = self.set_model_with_inference(session, model, wire_mode).await?;
        if let Some(mode) = activate_cloud {
            session
                .meta
                .lock_or_recover()
                .session_env
                .insert(crate::session_env::inference::KEY.to_owned(), mode.to_owned());
            self.save_meta_answered(session)?;
        }
        if pick {
            self.note_pick(session, Some(model), None).await;
        }
        Ok(with_rewrite(r))
    }

    /// `session/set_config_option`. From the app pane (`pick`), an effort the
    /// chat did not already run is the person's saved pick once the harness
    /// takes it.
    pub async fn client_set_config(
        self: &Arc<Self>,
        session: &Arc<Session>,
        config_id: &str,
        value: Value,
        pick: bool,
    ) -> Result<Value, RpcError> {
        let before = session
            .applied
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .effort
            .clone();
        let r = self.set_config(session, config_id, value.clone()).await?;
        let resolved = super::model_options::resolve_config_id(&session.meta(), config_id);
        let effort = effort_of(&resolved, &value);
        if pick && effort.is_some() && before.as_deref() != effort {
            self.note_pick(session, None, effort).await;
        }
        Ok(r)
    }

    /// Saves a pick on `session` as the saved default of its harness profile
    /// (config.json `defaults`, the entry `acpmux defaults` writes). Not for
    /// a preset's chat (an orchestration's settings are not the person's
    /// choice) or a folder profile's (its file decides). A value of
    /// "default" (the harness's own), or one the profile pins itself, saves
    /// nothing.
    async fn note_pick(&self, session: &Session, model: Option<&str>, effort: Option<&str>) {
        let meta = session.meta();
        if meta.preset.is_some() || meta.harness.is_empty() {
            return;
        }
        let mut cfg = self.config.write().await;
        if !cfg.harnesses.contains_key(&meta.harness) {
            return;
        }
        let defaults_env = cfg.defaults_for(&meta.harness).env;
        let Some(profile) = cfg.harnesses.get(&meta.harness) else { return };
        let model_pinned = profile.model.is_some() || profile_sets_model(profile, &defaults_env);
        let effort_pinned = profile.effort.is_some();
        let model = model.filter(|m| usable(m) && !model_pinned);
        let effort = effort.filter(|e| usable(e) && !effort_pinned);
        if model.is_none() && effort.is_none() {
            return;
        }
        let entry = cfg.defaults.entry(meta.harness.clone()).or_default();
        let before = (entry.model.clone(), entry.effort.clone());
        if let Some(m) = model {
            entry.model = Some(m.to_owned());
        }
        if let Some(e) = effort {
            entry.effort = Some(e.to_owned());
        }
        if (entry.model.clone(), entry.effort.clone()) == before {
            return;
        }
        if let Err(e) = cfg.save() {
            tracing::warn!(harness = %meta.harness, "pick not saved to config.json: {e}");
        }
        // The pick is now the harness's `start` in `_acpmux/harnesses`: pages already open (a
        // prewarmed New Tab) read it again instead of drawing the old start model and effort.
        let names: Vec<&String> = cfg.harnesses.keys().collect();
        self.send_harness_change(
            json!({"harnesses": names, "diagnostics": cfg.profile_diagnostics}),
        );
    }

    /// Tells open pages every harness's `start` may have changed (a Settings row of
    /// `model_settings.rs`), so a prewarmed New Tab draws the new start model and effort.
    pub(super) async fn start_settings_changed(&self) {
        let cfg = self.config.read().await;
        let names: Vec<&String> = cfg.harnesses.keys().collect();
        self.send_harness_change(
            json!({"harnesses": names, "diagnostics": cfg.profile_diagnostics}),
        );
    }

    pub(super) fn resolve_session_start(
        &self,
        agent: &str,
        profile: &HarnessProfile,
        defaults: &crate::config::SessionDefaults,
        settings: Option<crate::model_settings::ChatDefaults>,
        model: Option<String>,
        effort: Option<String>,
    ) -> SessionStart {
        // Presets, folder profiles and adopted conversations skip chat defaults.
        let eligible = settings.is_some();
        let model_pinned = model.is_some()
            || !eligible
            || profile.model.is_some()
            || profile_sets_model(profile, &defaults.env);
        let effort_pinned = effort.is_some() || !eligible || profile.effort.is_some();
        let pinned_model =
            if model_pinned { model.or_else(|| defaults.model.clone()) } else { None };
        // Keep the same settings snapshot until the session can confirm a level missing
        // from the catalog. A Settings choice takes priority over an earlier chat pick.
        let mut retry_effort = None;
        let (start_model, start_effort, unfit_effort, service_tier) = if let Some(chosen) = settings
        {
            if !effort_pinned && crate::config::derive_family(agent, profile) == "codex" {
                retry_effort = chosen.effort.clone().or_else(|| defaults.effort.clone());
            }
            self.start_defaults_with_settings(
                agent,
                profile,
                defaults,
                pinned_model.as_deref(),
                chosen,
            )
        } else {
            (None, None, None, None)
        };
        let retry_effort = retry_effort.filter(|level| {
            usable(level) && start_effort.as_ref().is_none_or(|start| start.value != *level)
        });
        // Only a start whose effort acpmux chose passed the person's level over.
        let unfit_effort = unfit_effort.filter(|_| !effort_pinned);
        // A catalog default (not a saved pick) is skipped when the harness doesn't offer it.
        let model_from_catalog =
            !model_pinned && start_model.as_ref().is_some_and(|s| s.source == StartSource::Catalog);
        let (model, model_soft) = match (model_pinned, start_model) {
            (true, _) | (false, None) => (pinned_model, false),
            (false, Some(start)) => (Some(start.value), true),
        };
        let (effort, effort_soft) = match (effort_pinned, start_effort) {
            // A level the model rejected must not return as a mandatory request.
            (false, None) if unfit_effort.is_some() || retry_effort.is_some() => (None, false),
            (true, _) | (false, None) => (effort.or_else(|| defaults.effort.clone()), false),
            (false, Some(start)) => (Some(start.value), true),
        };
        SessionStart {
            model,
            model_from_catalog,
            model_soft,
            effort,
            effort_soft,
            service_tier,
            retry_effort,
            unfit_effort,
        }
    }

    /// The model and effort a new chat on `agent` starts on when nothing
    /// pins them (module docs). `model`: the model the chat runs when the
    /// request or a pin names it, which only the effort then follows.
    pub(super) fn start_defaults(
        &self,
        agent: &str,
        profile: &HarnessProfile,
        saved: &crate::config::SessionDefaults,
        model: Option<&str>,
    ) -> (Option<StartValue>, Option<StartValue>, Option<UnfitEffort>) {
        let family = crate::config::derive_family(agent, profile);
        let chosen = crate::model_settings::ChatDefaults::current(&family);
        let (model, effort, unfit, _) =
            self.start_defaults_with_settings(agent, profile, saved, model, chosen);
        (model, effort, unfit)
    }

    pub(super) fn start_defaults_with_settings(
        &self,
        agent: &str,
        profile: &HarnessProfile,
        saved: &crate::config::SessionDefaults,
        model: Option<&str>,
        chosen: crate::model_settings::ChatDefaults,
    ) -> (Option<StartValue>, Option<StartValue>, Option<UnfitEffort>, Option<String>) {
        let curated = super::models_view::curated_for(&self.catalog, agent, profile);
        // Share one config read across model, effort and speed.
        let read = std::cell::OnceCell::new();
        // Never a capture fixture's harness (`harness_fixture.rs`): this host's config would show.
        let fixture = crate::harness_fixture::active().is_some_and(|f| f.names(agent));
        let own = || {
            read.get_or_init(|| {
                if fixture {
                    return crate::harness_config::Choice::default();
                }
                crate::harness_config::read(
                    &crate::config::derive_family(agent, profile),
                    &[&profile.env, &saved.env],
                )
            })
        };
        // The config's model as the catalog names it; one the catalog does not list (a retired
        // model, a typo) gives way to the catalog default.
        let own_model = || {
            own().model.as_deref().and_then(|m| {
                curated
                    .as_ref()?
                    .models
                    .iter()
                    .find(|x| x.id == m || x.aliases.iter().flatten().any(|a| a == m))
            })
        };
        // The catalog default only when the harness offers it: an account that
        // lacks it (Codex refusing GPT-6.1 Sol at the first prompt) starts on the
        // harness's own default, its config's model, instead (cnx-ios full verify D4).
        let reported = self.reported_model_ids(agent);
        // Codex: a config model the catalog does not list still runs (module docs).
        let family = crate::config::derive_family(agent, profile);
        let codex = family == "codex";
        let live = if codex { self.live_models_for(agent) } else { None };
        let live = live.as_deref().unwrap_or_default();
        let own_unlisted =
            || own().model.clone().filter(|m| codex && !m.is_empty() && own_model().is_none());
        let start_model = match model {
            Some(_) => None,
            None => chosen
                .model
                .clone()
                .or_else(|| saved.model.clone())
                .map(|value| StartValue { value, source: StartSource::Saved })
                .or_else(|| {
                    own_model()
                        .map(|m| StartValue { value: m.id.clone(), source: StartSource::Harness })
                })
                .or_else(|| {
                    own_unlisted().map(|value| StartValue { value, source: StartSource::Harness })
                })
                .or_else(|| {
                    live.iter()
                        .find(|m| {
                            m.is_default
                                && usable(&m.id)
                                && !curated.as_ref().is_some_and(|c| c.disabled.contains(&m.id))
                        })
                        .map(|m| StartValue { value: m.id.clone(), source: StartSource::Harness })
                })
                .or_else(|| {
                    curated
                        .as_ref()
                        .and_then(|c| c.default_model.clone())
                        .filter(|m| {
                            let ids: Vec<String> = c_ids(curated.as_ref());
                            offers(&reported, &ids, m)
                        })
                        .map(|value| StartValue { value, source: StartSource::Catalog })
                }),
        };
        let runs = model.or(start_model.as_ref().map(|m| m.value.as_str()));
        // The same profile can add or withdraw levels on an existing release. Follow the
        // picker overlay even when the bundled catalog already contains the model.
        let entry = runs.and_then(|id| {
            curated
                .as_ref()?
                .models
                .iter()
                .find(|m| m.id == id || (codex && m.aliases.iter().flatten().any(|a| a == id)))
        });
        let advertised = live.iter().find(|m| {
            Some(m.id.as_str()) == runs
                || entry.is_some_and(|row| {
                    row.id == m.id || row.aliases.iter().flatten().any(|a| a == &m.id)
                })
        });
        let live_levels = advertised.map(|m| &m.efforts).filter(|l| !l.is_empty());
        let levels = live_levels.or_else(|| entry.and_then(|m| m.efforts.as_ref()));
        let described =
            runs.is_none() || curated.is_none() || entry.is_some() || live_levels.is_some();
        let fits = |e: &String| {
            let level = if !codex && e == "ultracode" { "xhigh" } else { e.as_str() };
            described && levels.is_none_or(|list| list.iter().any(|v| v == level))
        };
        let unfit =
            chosen.effort.clone().or_else(|| saved.effort.clone()).filter(|e| usable(e)).and_then(
                |e| {
                    let m = runs.filter(|_| described)?;
                    (!fits(&e)).then(|| UnfitEffort { effort: e, model: m.to_owned() })
                },
            );
        let start_effort = chosen
            .effort
            .clone()
            .filter(fits)
            .or_else(|| saved.effort.clone().filter(fits))
            .map(|value| StartValue { value, source: StartSource::Saved })
            .or_else(|| {
                // Codex applies its effort to whatever model runs, so an effort with no model
                // in the config is taken; one paired with a model the catalog refused was
                // chosen for that model, not the catalog default, and is not.
                let paired = own().model.is_none() || own_model().is_some();
                // The config's own unlisted model runs with the config's effort as it is.
                let own_runs = own_unlisted().is_some_and(|m| runs == Some(m.as_str()));
                own()
                    .effort
                    .clone()
                    .filter(|e| {
                        (own_runs && live_levels.is_none()) || ((own_runs || paired) && fits(e))
                    })
                    .map(|value| StartValue { value, source: StartSource::Harness })
            })
            .or_else(|| {
                advertised
                    .and_then(|m| m.default_effort.clone())
                    .filter(fits)
                    .map(|value| StartValue { value, source: StartSource::Harness })
            })
            .or_else(|| {
                entry
                    .and_then(|m| m.default_effort.clone())
                    .filter(fits)
                    .map(|value| StartValue { value, source: StartSource::Catalog })
            });
        let tier = own().service_tier.clone();
        (start_model, start_effort, unfit, tier)
    }

    /// The model ids `agent` itself reported (its last session or probe);
    /// empty when it reported none (Claude Code, a harness not probed yet).
    pub(super) fn reported_model_ids(&self, agent: &str) -> Vec<String> {
        self.model_lists
            .acp(agent)
            .map(|list| list.into_iter().map(|(id, _)| id).collect())
            .unwrap_or_default()
    }

    /// Whether the catalog start model `model` is one `agent`'s harness offers ([`offers`]).
    pub(super) fn harness_offers(
        &self,
        agent: &str,
        profile: &HarnessProfile,
        model: &str,
    ) -> bool {
        let curated = super::models_view::curated_for(&self.catalog, agent, profile);
        offers(&self.reported_model_ids(agent), &c_ids(curated.as_ref()), model)
    }

    /// `start` for one `_acpmux/harnesses` row: `{model?, effort?,
    /// modelSource?, effortSource?}`, what a new chat there starts on.
    pub(super) fn start_view(
        &self,
        cfg: &crate::config::Config,
        agent: &str,
        profile: &HarnessProfile,
    ) -> Option<Value> {
        let saved = cfg.defaults_for(agent);
        if profile_sets_model(profile, &saved.env) {
            return None;
        }
        let pinned = profile.model.clone();
        let (model, effort, unfit) = self.start_defaults(agent, profile, &saved, pinned.as_deref());
        let model = match pinned.clone() {
            Some(value) => Some(StartValue { value, source: StartSource::Profile }),
            None => model,
        };
        let effort = match &profile.effort {
            Some(value) => Some(StartValue { value: value.clone(), source: StartSource::Profile }),
            None => effort,
        };
        if model.is_none() && effort.is_none() && unfit.is_none() {
            return None;
        }
        let mut v = json!({});
        if let Some(m) = model {
            v.set("model", json!(m.value));
            v.set("modelSource", json!(m.source.as_str()));
        }
        // A profile's own effort pins it: nothing of the person's was passed over.
        let unfit = unfit.filter(|_| profile.effort.is_none());
        if let Some(e) = effort {
            v.set("effort", json!(e.value));
            v.set("effortSource", json!(e.source.as_str()));
        }
        if let Some(u) = unfit {
            v.set("effortUnfit", json!({"effort": u.effort, "model": u.model}));
        }
        // New Tab's own start model (Leo 2026-11-27: "it should purely just be new tab"): the one
        // above without the saved default a pick in a chat rewrites (`note_pick`), so a chat's pick
        // never becomes New Tab's model. Settings rows and the profile still decide it. Sent only
        // when it differs; the page then asks for it by name.
        if pinned.is_none() && saved.model.is_some() {
            let own = crate::config::SessionDefaults { model: None, ..saved.clone() };
            let (new_tab, level, mismatch) = self.start_defaults(agent, profile, &own, None);
            let shown = v.get("model").and_then(Value::as_str);
            match new_tab {
                Some(m) if shown == Some(m.value.as_str()) => {}
                Some(m) => {
                    // New Tab changes the model, not the person's effort preference. Resolve it
                    // against that model just as a request naming that model will.
                    let mut tab = json!({"model": m.value, "modelSource": m.source.as_str()});
                    if let Some(e) = profile.effort.clone().or_else(|| level.map(|e| e.value)) {
                        tab.set("effort", json!(e));
                    }
                    if let Some(u) = mismatch.filter(|_| profile.effort.is_none()) {
                        tab.set("effortUnfit", json!({"effort": u.effort, "model": u.model}));
                    }
                    v.set("newTab", tab);
                }
                // Nothing below the saved pick names a model: New Tab names none either.
                None => {
                    v.set("newTab", json!({}));
                }
            }
        }
        Some(v)
    }
}

/// The curated model ids of a catalog entry.
fn c_ids(curated: Option<&CatalogHarness>) -> Vec<String> {
    curated.map(|c| c.models.iter().map(|m| m.id.clone()).collect()).unwrap_or_default()
}

/// Whether reported id `id` names `model`: the same id, or a DSH route
/// (`["provider","model"]`) for `model` or `provider/model`, as
/// `model_catalog::resolve` accepts them.
pub(super) fn names(id: &str, model: &str) -> bool {
    id == model
        || serde_json::from_str::<Vec<String>>(id)
            .is_ok_and(|p| p.len() == 2 && (p[1] == model || format!("{}/{}", p[0], p[1]) == model))
}

/// Whether a harness that reported `reported` offers the catalog's `model`.
/// Any model when it reported none, or when its ids are not the catalog's
/// (Claude Code's aliases `default`/`opus`/`sonnet`): then the harness decides,
/// as before. Otherwise only a model it lists, so an account that lacks the
/// catalog default (Codex without GPT-6.1 Sol) starts on its own default.
pub(super) fn offers(reported: &[String], curated: &[String], model: &str) -> bool {
    if reported.is_empty() || !reported.iter().any(|r| curated.iter().any(|c| names(r, c))) {
        return true;
    }
    reported.iter().any(|r| names(r, model))
}

#[cfg(all(test, acpmux_tests_hub))]
mod pending_effort_tests {
    use super::*;

    #[tokio::test]
    async fn pending_effort_summary_carries_only_the_owning_sessions_start_value() {
        let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "pending-effort", "name": "pending-effort",
            "harness": "claude", "cwd": "/tmp", "status": crate::store::SessionStatus::Idle,
            "createdAt": 1, "updatedAt": 1
        }))
        .unwrap();
        let session = hub.make_session(meta);
        // A restored session has no new-start promise, even when it has never had a turn.
        assert!(hub.session_summary(&session).get("pendingEffort").is_none());
        session.pending_start_effort.set("high".into()).unwrap();
        assert_eq!(hub.session_summary(&session)["pendingEffort"], "high");
        assert_eq!(hub.session_detail(&session)["pendingEffort"], "high");
        // A remote-origin session carries its own answer; no viewer's cache participates.
        session.meta.lock().unwrap().remote_origin = true;
        assert_eq!(hub.session_summary(&session)["pendingEffort"], "high");
        // Any reported options end the promise, even when no effort option is offered.
        session.meta.lock().unwrap().config_options = Some(json!([]).into());
        assert!(hub.session_summary(&session).get("pendingEffort").is_none());
        session.meta.lock().unwrap().config_options = Some(
            json!([{
                "id": "effort", "currentValue": "low", "options": [{"value": "low"}]
            }])
            .into(),
        );
        let settled = hub.session_summary(&session);
        assert!(settled.get("pendingEffort").is_none());
        assert_eq!(settled["effort"], "low");
        // A later restart with options temporarily absent cannot revive a first-start label.
        let mut meta = session.meta.lock().unwrap();
        meta.config_options = None;
        meta.turn_count = 1;
        drop(meta);
        assert!(hub.session_summary(&session).get("pendingEffort").is_none());
    }
}
