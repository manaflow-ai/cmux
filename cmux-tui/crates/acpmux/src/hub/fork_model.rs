//! Part of `Hub`; see `hub/mod.rs`. The model a fork names (`session/fork` with
//! `_meta.acpmux.model`, `fork.rs` `Retarget::model`), on the chat's own harness or another:
//! the fork runs that model from its first prompt, or the fork call is refused. A model change
//! on the chat's own harness was dropped (the fork ran the chat's model), and a model its
//! harness does not list (`claude/haiku`, the `-m HARNESS/MODEL` spelling `acpmux new` takes)
//! was accepted and failed the first prompt (Leo 2026-11-22: "are their permissions/model
//! locked right then and there? does it make sense to be able to reveal the fork or whatever
//! switching model behaviour for it?").

use super::*;

/// A model change on a fork of the chat's own harness ([`Hub::own_fork_model`]).
pub(super) struct OwnModel {
    /// As the harness lists it.
    pub model: String,
    /// The harness takes its model at spawn (`${model}`): it is the fork's `model_request`.
    pub spawn: bool,
    /// The chat's own list names it. When it does not, the fork decides once its agent answered
    /// `session/fork` ([`Hub::start_on_model`]): a Cloud v2 chat lists only its own agent's
    /// models once it has started, while its fork, which has no thread yet, lists every agent's,
    /// so a DeepSeek chat forks onto `claude/claude-fable-5-2` (cmux#76325).
    pub listed: bool,
    /// The spellings' heads (`fork.rs` `retarget_to`: the harness, its agent, its family).
    pub heads: Vec<String>,
}

/// `requested` as one of `listed` names it, or None when `listed` has models and none of
/// them is it. Tried as written, then without a leading `HEAD/` of `heads` (`claude/haiku`
/// is `haiku` on Claude Code), then as `HEAD/MODEL` of the first head (`big-pickle` is
/// OpenCode's `opencode/big-pickle`), as `session/new` reads `-m`. A harness that lists
/// nothing decides itself; Claude Code also runs any Claude model id it does not list.
pub(super) fn listed_model(
    requested: &str,
    heads: &[&str],
    listed: &[String],
    claude: bool,
) -> Option<String> {
    let bare: Vec<&str> = heads
        .iter()
        .filter_map(|h| requested.strip_prefix(h)?.strip_prefix('/'))
        .filter(|m| !m.is_empty())
        .collect();
    let spellings = std::iter::once(requested.to_owned())
        .chain(bare.iter().map(|m| (*m).to_owned()))
        .chain(heads.first().map(|h| format!("{h}/{requested}")));
    let named = |m: &String| listed.iter().any(|id| super::start_defaults::names(id, m));
    if let Some(m) = spellings.into_iter().find(named) {
        return Some(m);
    }
    if claude
        && let Some(m) = std::iter::once(requested)
            .chain(bare.iter().copied())
            .find(|m| super::model_hint::looks_like_claude_model_id(m))
    {
        return Some(m.to_owned());
    }
    listed.is_empty().then(|| requested.to_owned())
}

/// `model` as the model `meta` records (its `model` option, its `models.currentModelId`), so a
/// start that replays the meta's settings (`lifecycle.rs` `replay_config`) asks for it.
pub(super) fn record_model(meta: &mut SessionMeta, model: &str) {
    if let Some(options) = meta.config_options.as_mut().and_then(|o| o.as_array_mut()) {
        for option in options.iter_mut() {
            if option.get("id").and_then(Value::as_str) == Some("model")
                && let Some(option) = option.as_object_mut()
            {
                option.insert("currentValue".into(), Value::String(model.to_owned()));
            }
        }
    }
    if let Some(models) = meta.models.as_mut().and_then(Value::as_object_mut) {
        models.insert("currentModelId".into(), Value::String(model.to_owned()));
    }
}

/// The fork's `models`: the chat's, with the models the agent's `session/fork` answer lists for
/// the new session when it lists any. The current model stays the chat's (an agent may answer
/// with its defaults, `replay_config`); the list is the fork's own, which can be wider than the
/// chat's: a started Cloud v2 chat lists its own agent's models, its fork every agent's until
/// its first prompt (cmux#76325).
pub(super) fn fork_models(chat: Option<&Value>, answer: Option<&Value>) -> Option<Value> {
    let Some(listed) = answer
        .and_then(|a| a.get("availableModels"))
        .filter(|l| l.as_array().is_some_and(|l| !l.is_empty()))
    else {
        return chat.cloned();
    };
    let mut models = match chat {
        Some(Value::Object(chat)) => chat.clone(),
        _ => answer.and_then(Value::as_object).cloned().unwrap_or_default(),
    };
    models.insert("availableModels".into(), listed.clone());
    Some(Value::Object(models))
}

fn owned(heads: &[&str]) -> Vec<String> {
    heads.iter().map(|h| (*h).to_owned()).collect()
}

/// The `availableModels` ids of a meta's `models`.
fn available_ids(meta: &SessionMeta) -> Vec<String> {
    meta.models
        .as_ref()
        .and_then(|m| m.get("availableModels"))
        .and_then(Value::as_array)
        .map(|l| l.iter().filter_map(|m| m.get("modelId")?.as_str().map(str::to_owned)).collect())
        .unwrap_or_default()
}

/// Whether the fork's agent listed a model its chat's did not ([`fork_models`]): a fork that can
/// run more than its chat (the Cloud bridge's, which has no thread yet).
fn fork_widens(chat: &SessionMeta, fork: &SessionMeta) -> bool {
    let chat = available_ids(chat);
    available_ids(fork).iter().any(|id| !chat.contains(id))
}

/// Why a fork's model is refused: its harness lists it in no spelling.
pub(super) fn not_listed(model: &str, agent: &str, listed: &[String]) -> RpcError {
    let mut shown: Vec<&str> = listed.iter().map(String::as_str).take(20).collect();
    shown.dedup();
    RpcError::invalid_params(format!(
        "model {model:?} is not one harness {agent} lists; models: {}",
        shown.join(", ")
    ))
}

impl Hub {
    /// The model ids `agent` lists: those `meta` (a chat of it) reports, its profile's, what
    /// it reported before (`known_models`), and the curated catalog's (`catalog_ids`).
    pub(super) fn listed_models(
        &self,
        cfg: &crate::config::Config,
        agent: &str,
        meta: Option<&SessionMeta>,
    ) -> Vec<String> {
        let mut ids: Vec<String> = Vec::new();
        if let Some(meta) = meta {
            if let Some(option) = meta
                .config_options
                .as_deref()
                .and_then(Value::as_array)
                .and_then(|opts| opts.iter().find(|o| o["id"] == "model"))
            {
                ids.extend(crate::model_catalog::choices(option).into_iter().map(|(id, _)| id));
            }
            if let Some(models) = meta
                .models
                .as_ref()
                .and_then(|m| m.get("availableModels"))
                .and_then(Value::as_array)
            {
                ids.extend(
                    models.iter().filter_map(|m| m.get("modelId")?.as_str().map(str::to_owned)),
                );
            }
        }
        if let Some(p) = cfg.harnesses.get(agent) {
            ids.extend(p.models.iter().map(|m| m.id().to_owned()));
            if p.kind == crate::config::HarnessKind::ClaudeStdio {
                ids.extend(crate::claude_stdio::models().iter().map(|(id, _)| id.clone()));
            }
            ids.extend(super::models_view::curated_ids(&self.catalog, agent, p));
        }
        ids.extend(self.reported_model_ids(agent));
        ids.sort();
        ids.dedup();
        ids
    }

    /// The model a fork of `parent` on its own harness (of `kind`) runs: `requested` as the chat's
    /// harness lists it, or refused before any fork is made.
    pub(super) fn own_fork_model(
        &self,
        cfg: &crate::config::Config,
        parent: &SessionMeta,
        kind: crate::config::HarnessKind,
        heads: &[&str],
        requested: &str,
        spawn: bool,
    ) -> Result<OwnModel, RpcError> {
        let agent = parent.harness.as_str();
        let listed = self.listed_models(cfg, agent, Some(parent));
        let claude = kind == crate::config::HarnessKind::ClaudeStdio;
        match listed_model(requested, heads, &listed, claude) {
            Some(model) => Ok(OwnModel { model, spawn, listed: true, heads: owned(heads) }),
            // Set over ACP after the fork exists: the fork decides (`start_on_model`).
            None if !spawn => Ok(OwnModel {
                model: requested.to_owned(),
                spawn,
                listed: false,
                heads: owned(heads),
            }),
            None => Err(not_listed(requested, agent, &listed)),
        }
    }

    /// `requested` as `fork`'s harness (`agent`), now up, lists it; None when `explicit` is
    /// false and the harness lists it in no spelling (a profile's own model: the harness
    /// decides), refused when the fork named it.
    pub(super) async fn started_fork_model(
        &self,
        fork: &Session,
        agent: &str,
        kind: crate::config::HarnessKind,
        heads: &[&str],
        requested: &str,
        explicit: bool,
    ) -> Result<String, RpcError> {
        let requested = self.rewrite_session_model(fork, requested, "session/fork").await?;
        let requested = requested.as_str();
        let listed = {
            let cfg = self.config.read().await;
            self.listed_models(&cfg, agent, Some(&fork.meta()))
        };
        let claude = kind == crate::config::HarnessKind::ClaudeStdio;
        match listed_model(requested, heads, &listed, claude) {
            Some(m) => Ok(m),
            None if explicit => Err(not_listed(requested, agent, &listed)),
            None => Ok(requested.to_owned()),
        }
    }

    /// A fork on its own harness with a model change ([`OwnModel`], not at spawn): its agent up
    /// and on that model before the reply, through `set_model` as a person's pick, so the fork's
    /// meta and its agent agree; or the error, and the caller closes the fork. A model the
    /// chat's list did not name (`OwnModel::listed`) is refused as before unless the harness is
    /// the Cloud v2 bridge (`CLOUD_V2_PROFILE`) or the fork's `session/fork` answer listed models
    /// the chat's did not ([`fork_widens`]): then it runs as that list spells it, or, named in no
    /// spelling, the agent's `set_model` decides. The Cloud bridge's machines list Claude Code's
    /// aliases (`claude/opus`) and may only have one agent cached, while the bridge runs any
    /// `<agent>/<model>` (`claude/claude-fable-5-2`, `claude/default`, `codex/gpt-5.6`).
    pub(super) async fn start_on_model(
        self: &Arc<Self>,
        fork: &Arc<Session>,
        own: &OwnModel,
        chat: &SessionMeta,
    ) -> Result<(), RpcError> {
        self.child_for(fork).await?;
        let model = if own.listed {
            own.model.clone()
        } else {
            let meta = fork.meta();
            let agent = meta.harness.as_str();
            let (listed, claude, cloud_v2) = {
                let cfg = self.config.read().await;
                let profile = cfg.harnesses.get(agent);
                let claude =
                    profile.is_some_and(|p| p.kind == crate::config::HarnessKind::ClaudeStdio);
                let cloud_v2 = agent == crate::config::CLOUD_V2_PROFILE
                    || profile.and_then(|p| p.family.as_deref())
                        == Some(crate::config::CLOUD_V2_PROFILE);
                (self.listed_models(&cfg, agent, Some(&meta)), claude, cloud_v2)
            };
            let heads: Vec<&str> = own.heads.iter().map(String::as_str).collect();
            match listed_model(&own.model, &heads, &listed, claude) {
                Some(m) => m,
                None if cloud_v2 || fork_widens(chat, &meta) => own.model.clone(),
                None => return Err(not_listed(&own.model, agent, &listed)),
            }
        };
        let model = model.as_str();
        Box::pin(self.set_model(fork, model)).await.map_err(|e| {
            RpcError::invalid_params(format!(
                "model {model:?} for {}: {}",
                fork.read_meta(|m| m.harness.clone()),
                e.message
            ))
        })?;
        Ok(())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_model_tests.rs"]
mod tests;

impl Hub {
    /// The person switched chat `parent` onto another harness or model in its pane
    /// (`server/fork_through.rs` `replaced`): the fork took the chat's place, so the parent's
    /// waiting continuation of a turn a capacity error cut (`auto_resume.rs`) stops as Stop stops
    /// it (a chat the rate limit holds is parked, as Stop parks it). Left alone it ran the same
    /// task again in a chat no pane showed, and a close of the fork's workspace then left it
    /// unreachable (cmux#71740: a claude-sr2 chat switched to another harness after two 429s ran
    /// on for over an hour out of sight).
    pub(crate) fn switched_from(&self, parent: &Session) {
        self.stop_auto_resume(parent);
    }
}
