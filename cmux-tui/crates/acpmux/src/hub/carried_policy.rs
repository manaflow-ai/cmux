//! Part of `Hub`; see `hub/mod.rs`. A chat started on another machine keeps the permission
//! setting chosen here: it starts there with the setting it would start with here.
//!
//! One rule decides both ([`Hub::start_limits`], [`Hub::start_policy`]; `start_mode.rs`,
//! "Inherit"): `lifecycle.rs` reads it for a chat here, and [`Hub::setting_here`] for the policy a
//! start on another machine carries when it names none:
//!
//! - A chat that takes its starter's limits (a sub-session, a starter in full access, any starter
//!   under `holdAgentStartsToStarter`) carries the policy it would inherit here.
//! - Any other chat of an agent, and the person's own, carries what the person's new chats get
//!   here: the harness's own default policy, else the daemon's, else the start level.
//! - A start that names a policy keeps it, checked here as a start here is
//!   (`full_access_children.rs`). One that names a full-access mode or a preset keeps that, except
//!   that a lockdown default and a narrower policy of the preset here still go along.
//! - A starter whose record is gone asks there, on purpose (`setting_here`).
//! - A start at the owner's VM boundary (`vm_boundary.rs`) goes as before: that machine settles it.
//! - A client that is neither the person's nor an agent's (a browser, a paired device) carries
//!   nothing: the other machine holds it by the start's `via`, as before.
//!
//! A chat that runs at the person's `standard` level here, in its harness's own mode (Claude Code's
//! Auto), says so beside its policy ([`LEVEL`]), so it runs in that mode there too. Only the
//! owner's own daemon is heard (`session_new.rs`); an older machine does not know the field, and
//! the chat asks there. A machine that serves this one as a remote client takes `ask` and
//! `deny-all` only, so a policy between them goes there as the one that runs no more unasked
//! ([`for_peer`]). A brief
//! (`_acpmux/dispatch` with a `host`) never carries approve-all, which a machine takes only from a
//! preset its own person approved: that machine's own default holds it, as before. A durable
//! brief keeps the policy its first send carried.

use super::full_access_children::Carried;
use super::start_mode::DefaultMode as Level;
use super::*;
use cmux_json::JsonSet as _;

/// The policy `policy` as a machine that serves this one as `served_as` takes it (module docs).
fn for_peer(policy: PermissionPolicy, served_as: Option<&str>) -> PermissionPolicy {
    match policy {
        PermissionPolicy::DenyAll | PermissionPolicy::ApproveAll => policy,
        // Review has no counterpart there; `deny-all` is the closest that machine takes.
        PermissionPolicy::Review if served_as == Some("remote") => PermissionPolicy::DenyAll,
        _ if served_as == Some("remote") => PermissionPolicy::Ask,
        _ => policy,
    }
}

/// A value of `key` in `session/new` params: at the top or in `_meta.acpmux`.
fn field<'a>(p: &'a Value, key: &str) -> Option<&'a Value> {
    p.pointer(&format!("/_meta/acpmux/{key}")).or_else(|| p.get(key)).filter(|v| !v.is_null())
}

/// `_meta.acpmux` of a start on another machine: the start level its chat runs at here, when that
/// is `standard` (module docs).
pub(crate) const LEVEL: &str = "carriedLevel";

/// Whether `params` carry [`LEVEL`].
pub(crate) fn at_standard(params: &Value) -> bool {
    field(params, LEVEL).and_then(Value::as_str) == Some("standard")
}

/// What a start carries: the policy, and whether its chat runs at `standard` here.
type Carry = (String, bool);

/// Sets what a start on another machine carries; without it, the request's own word for the
/// level never goes along.
pub(crate) fn set_carried(params: &mut Value, carried: Option<Carry>) {
    for at in ["", "/_meta/acpmux"] {
        if let Some(fields) = params.pointer_mut(at).and_then(Value::as_object_mut) {
            fields.remove(LEVEL);
        }
    }
    let Some((policy, standard)) = carried else { return };
    params.set("policy", json!(policy));
    if standard {
        params.set_path(&["_meta", "acpmux", LEVEL], json!("standard"));
    }
}

/// Whether this daemon marked the forwarded start `p` for the owner's VM boundary.
fn at_vm_boundary(p: &Value) -> bool {
    field(p, super::vm_boundary::FIELD).and_then(Value::as_bool) == Some(true)
}

/// The harness and model a dispatch names: `model` alone may be `harness` or `harness/model`.
pub(crate) fn dispatch_harness(params: &Value) -> (Option<String>, Option<String>) {
    let pick = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
    match (pick("harness"), pick("model")) {
        (None, Some(model)) => match model.split_once('/') {
            Some((harness, model)) => (Some(harness.to_owned()), Some(model.to_owned())),
            None => (Some(model), None),
        },
        named => named,
    }
}

impl Hub {
    /// The level the person's own new chats on profile `harness` start at now.
    pub(super) async fn person_level(&self, harness: &str) -> Level {
        self.start_level(harness).await.0
    }

    /// The start level of chat `meta`: the one it was started with on another machine
    /// (module docs) unless this machine's is forced, else [`Hub::start_level`].
    pub(super) async fn chat_level(&self, meta: &crate::store::SessionMeta) -> Level {
        match self.start_level(&meta.harness).await {
            (_, source)
                if meta.carried_standard && source != super::start_mode::Source::Managed =>
            {
                Level::Standard
            }
            (level, _) => level,
        }
    }

    /// The starter whose limits a chat it starts takes (`start_mode.rs`, "Inherit"): a
    /// sub-session's parent, a starter in full access, or any starter under
    /// `holdAgentStartsToStarter`. Else the chat starts at the person's configured default, as a
    /// start with no starter does (user 2026-11-03: an agent in Manual left the chats it opened in
    /// Manual). Never a session a remote connection started.
    pub(super) async fn start_limits(
        &self,
        starter: Option<&str>,
        subsession: bool,
    ) -> Option<String> {
        let s = starter.and_then(|id| self.resolve(id).ok().filter(|s| s.id == id))?;
        if s.read_meta(|m| m.remote_origin) {
            return None;
        }
        let held = subsession || self.config.read().await.hold_agent_starts_to_starter;
        let full = || self.caller_access(&s.meta()) == super::subsession_guard::Access::Full;
        (held || full()).then(|| s.id.clone())
    }

    /// The policy of its own a chat starts with: the one it `named`, else under a starter's
    /// limits ([`Hub::start_limits`]) the inherited one, else its `defaults`' (its family's or
    /// preset's).
    pub(super) async fn start_policy(
        &self,
        named: Option<PermissionPolicy>,
        limits_from: Option<&str>,
        defaults: Option<PermissionPolicy>,
    ) -> Option<PermissionPolicy> {
        match (named, limits_from) {
            (Some(named), _) => Some(named),
            (None, Some(id)) => {
                let daemon = self.config.read().await.permission_policy;
                super::start_mode::inherited_policy(defaults, self.own_policy(id), daemon)
            }
            (None, None) => defaults,
        }
    }

    /// Sets the policy the forwarded `session/new` `p` carries (module docs), if any, and says
    /// what chose an approve-all.
    pub(crate) async fn carry_start_policy(
        &self,
        person: bool,
        caller: Option<&str>,
        served_as: Option<&str>,
        p: &mut Value,
    ) -> Carried {
        set_carried(p, None);
        if at_vm_boundary(p) {
            return self.forward_start_policy(person, caller, p).await;
        }
        let Some((policy, standard, by)) = self.setting_here(person, caller, p).await else {
            return Carried::None;
        };
        let as_before = self.forward_start_policy(person, caller, &mut p.clone()).await;
        if policy == PermissionPolicy::ApproveAll && as_before == Carried::None {
            // It stays that machine's own start, as it was when it carried nothing.
            p.set_path(&["_meta", "acpmux", super::vm_boundary::FIELD], json!(false));
        }
        let policy = for_peer(policy, served_as).to_string();
        p.set_path(&["_meta", "acpmux", "policy"], json!(policy));
        if standard {
            p.set_path(&["_meta", "acpmux", LEVEL], json!("standard"));
        }
        by
    }

    /// The policy dispatch `params` carries to another machine (module docs), or the refusal of
    /// one its agent names wider than its own. A policy named with a preset is left to that
    /// machine, which takes it only from a preset its person approved.
    pub(crate) async fn dispatch_start_policy(
        &self,
        person: bool,
        caller: Option<&str>,
        served_as: Option<&str>,
        params: &Value,
    ) -> Result<Option<Carry>, RpcError> {
        let mut start = json!({"_meta": {"acpmux": {}}});
        for (key, value) in [
            ("harness", dispatch_harness(params).0.map(Value::from)),
            ("preset", params.get("preset").cloned()),
            ("policy", params.get("policy").cloned()),
        ] {
            if let Some(value) = value.filter(|v| !v.is_null()) {
                start.set_path(&["_meta", "acpmux", key], value);
            }
        }
        if field(&start, "policy").is_some() {
            if field(&start, "preset").is_none() {
                self.named_policy_check(caller, &start).await?;
            }
            return Ok(None);
        }
        let here = self.setting_here(person, caller, &start).await;
        Ok(here
            .filter(|(policy, ..)| *policy != PermissionPolicy::ApproveAll)
            .map(|(policy, standard, _)| (for_peer(policy, served_as).to_string(), standard)))
    }

    /// The policy the start `p` would run under here, when `p` names none (module docs), whether
    /// its chat would run at `standard`, and what chose the policy when that is approve-all.
    async fn setting_here(
        &self,
        person: bool,
        caller: Option<&str>,
        p: &Value,
    ) -> Option<(PermissionPolicy, bool, Carried)> {
        if field(p, "policy").is_some() {
            return None;
        }
        let lockdown =
            |p: PermissionPolicy| matches!(p, PermissionPolicy::DenyAll | PermissionPolicy::Review);
        let preset = field(p, "preset").and_then(Value::as_str);
        let (harness, defaults, daemon) = {
            let cfg = self.config.read().await;
            let harness = field(p, "harness")
                .and_then(Value::as_str)
                .filter(|h| !h.is_empty())
                .map(str::to_owned)
                .or_else(|| cfg.default_harness.clone());
            let defaults = match preset {
                Some(name) => cfg.presets.get(name).and_then(|p| p.policy),
                None => harness.as_deref().and_then(|h| cfg.defaults_for(h).policy),
            };
            (harness, defaults, cfg.permission_policy)
        };
        // On purpose: a proven starter whose record is gone asks there. That machine cannot look it
        // up either, and the stricter side costs only a question.
        if caller.is_some_and(|id| !self.resolve(id).is_ok_and(|s| s.id == id)) {
            let ask = if lockdown(daemon) { daemon } else { PermissionPolicy::Ask };
            return Some((ask, false, Carried::None));
        }
        // `session/new` starts no sub-session, here or there (`subsessions.rs` does).
        let limits = self.start_limits(caller, false).await;
        let own = self.start_policy(None, limits.as_deref(), defaults).await;
        let runs = match own.unwrap_or(daemon) {
            PermissionPolicy::ApproveAll if !self.full_access_allowed() => PermissionPolicy::Ask,
            runs => runs,
        };
        let all = PermissionPolicy::ApproveAll;
        let by = |runs| if runs == all { Carried::Person } else { Carried::None };
        if limits.is_some() {
            // Held to a starter in its harness's own mode, the chat takes that mode here.
            let own_mode = || {
                let theirs = caller.and_then(|id| self.resolve(id).ok());
                theirs.and_then(|s| crate::web_modes::mode_of(&s.meta())).as_deref()
                    == Some(crate::claude_stdio::OWN_MODE)
            };
            let standard = own.is_none() && !lockdown(runs) && own_mode();
            // The harness's own narrower default holds under any starter (`inherited_policy`).
            let harness_own = defaults.is_some() && own == defaults;
            return Some(match self.starter_runs_full_access(caller) {
                true if !lockdown(runs) && !harness_own => (all, false, Carried::Starter),
                _ if runs == all => (all, standard, Carried::Starter),
                _ => (runs, standard, Carried::None),
            });
        }
        if caller.is_none() && !person {
            return None;
        }
        // A policy of its own, and a lockdown default, hold at every start level (`policy_mode.rs`).
        if lockdown(runs) || own.is_some_and(|own| own != all) {
            return Some((runs, false, Carried::None));
        }
        if preset.is_some() {
            return None;
        }
        let modes: Vec<&str> = crate::web_modes::MODE_FIELDS
            .iter()
            .filter_map(|key| field(p, key).and_then(Value::as_str))
            .collect();
        if modes.iter().any(|mode| crate::web_modes::is_full_access(mode)) {
            return None;
        }
        if let Some(harness) = harness.filter(|_| modes.is_empty()) {
            match self.person_level(&harness).await {
                Level::FullAccess => return Some((all, false, Carried::Person)),
                Level::Standard => return Some((runs, true, by(runs))),
                Level::Ask => {}
            }
        }
        Some((runs, false, by(runs)))
    }
}
