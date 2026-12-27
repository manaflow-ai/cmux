//! The env a move's target is asked about (RFD 0181 B7): before the source freezes or copies
//! anything, `_acpmux/transfer_preflight` carries the names of the env the chat's first start
//! had that it does not carry itself (`session_manifest::env_to_ask`), and its preset. This
//! daemon builds the env a start of the chat would get here, from its own profile, defaults and
//! that preset (`Hub::spawn_profile_for`, as every start does), and answers the names it lacks
//! (`envLacking`). Names only: no value crosses, and nothing here is written.
//!
//! Before, a move to a machine without the chat's key showed only at the start there (step 4's
//! `manifest-env` line), after the chat had moved. Off unless `ACPMUX_SESSION_MANIFEST=1` here.

use super::admission::configured_numbered_profile;
use super::*;

impl Hub {
    /// Checks cached harness auth on this destination during `_acpmux/transfer_preflight`.
    /// Fails closed with `transfer.auth` when this machine is known to be signed out or expired
    /// for the target harness. Numbered Antigravity profiles need their own positive check.
    /// Other harnesses keep accepting an unknown result on a freshly started daemon.
    /// Enriches a `_acpmux/transfer_preflight` answer with destination auth verification
    /// (failing closed on `SignedOut`/`Expired`, never copying OAuth tokens) and `envLacking`.
    pub(in crate::hub) async fn preflight_check_env_and_auth(
        &self,
        manifest: &Value,
        as_harness: Option<&str>,
        answer: &mut Value,
    ) -> Result<(), RpcError> {
        let auth = {
            let cfg = self.config.read().await;
            self.preflight_auth_check(&cfg, manifest, as_harness)?
        };
        if let Some(auth) = auth {
            answer.set("auth", json!(auth));
        }
        let lacking = self.env_lacking_here(manifest, as_harness).await;
        if !lacking.is_empty() {
            answer.set("envLacking", json!(lacking));
        }
        Ok(())
    }

    pub(in crate::hub) fn preflight_auth_check(
        &self,
        cfg: &crate::config::Config,
        manifest: &Value,
        as_harness: Option<&str>,
    ) -> Result<Option<&'static str>, RpcError> {
        use crate::harness_health::Auth;
        let harness = as_harness
            .or(manifest.pointer("/session/harness").and_then(Value::as_str))
            .unwrap_or_default();
        if harness.is_empty() {
            return Ok(None);
        }
        let rows = self.health.rows();
        let agent = crate::config::name_agent(harness);
        let exact = rows.iter().find(|r| r.id == harness);
        if configured_numbered_profile(cfg, harness).is_some()
            && exact.is_none_or(|r| r.auth == Auth::Unknown)
        {
            return Err(transfer_error(
                "auth",
                format!(
                    "Cannot confirm the sign-in for {harness:?} on this machine. Check that profile before moving the chat."
                ),
            ));
        }
        let row = exact.or_else(|| {
            // Removed aliases lose their family before the health cache refreshes.
            let antigravity = agent == "antigravity"
                || cfg
                    .harnesses
                    .get(harness)
                    .is_some_and(|p| crate::config::base_agent(harness, p) == "antigravity");
            rows.iter().find(|r| {
                crate::config::name_agent(&r.id) == agent
                    && (!antigravity || cfg.harnesses.contains_key(&r.id))
                    && configured_numbered_profile(cfg, &r.id).is_none()
            })
        });
        let Some(row) = row else {
            return Ok(None);
        };
        match row.auth {
            Auth::SignedIn => Ok(Some("signedIn")),
            Auth::SignedOut | Auth::Expired => {
                let state = if row.auth == Auth::Expired { "expired" } else { "signed out" };
                let hint = row
                    .login
                    .as_deref()
                    .map(|cmd| format!("run `{cmd}` on that machine"))
                    .unwrap_or_else(|| "sign in on that machine".to_owned());
                Err(transfer_error(
                    "auth",
                    format!(
                        "harness {:?} is {state} on this machine ({hint}; session move never copies OAuth tokens)",
                        row.id
                    ),
                ))
            }
            Auth::Unknown => Ok(None),
        }
    }

    /// The names of `manifest.env` a start of the chat would lack here, under `as_harness` (the
    /// move's `--as`) or its own harness. Empty while off, with nothing asked, or for a harness
    /// this daemon cannot build a start for (the admission names that refusal).
    pub(in crate::hub) async fn env_lacking_here(
        &self,
        manifest: &Value,
        as_harness: Option<&str>,
    ) -> Vec<String> {
        self.env_lacking_with(crate::session_manifest::on(), manifest, as_harness).await
    }

    pub(super) async fn env_lacking_with(
        &self,
        on: bool,
        manifest: &Value,
        as_harness: Option<&str>,
    ) -> Vec<String> {
        let asked: Vec<String> = manifest
            .get("env")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default();
        if !on || asked.is_empty() {
            return Vec::new();
        }
        let harness = as_harness
            .or(manifest.pointer("/session/harness").and_then(Value::as_str))
            .unwrap_or_default();
        // The chat as a start here would see it: its harness and preset. Its own session env and
        // store went unasked (`env_to_ask`); a folder only expands values, never adds a name.
        let Ok(meta) = serde_json::from_value::<crate::store::SessionMeta>(json!({
            "schema": crate::store::META_SCHEMA, "id": manifest.get("sessionId"), "name": "move",
            "harness": harness, "preset": manifest.get("preset"), "cwd": "/",
            "status": "idle", "createdAt": 0, "updatedAt": 0,
        })) else {
            return Vec::new();
        };
        let (profile, defaults) = {
            let cfg = self.config.read().await;
            match crate::hub::resolve::session_profile(&cfg, harness, &meta.cwd, false) {
                Ok(profile) => (profile, cfg.defaults_for(harness)),
                Err(_) => return Vec::new(),
            }
        };
        let Ok(profile) = self.read_profile_for(&meta, &profile, &defaults.env).await else {
            return Vec::new();
        };
        crate::session_manifest::env_lacking(&asked, &profile.env)
    }

    /// The same question for a move over the hub, which asks nothing before its freeze: op
    /// `move`'s `envAsk` (`{names, preset}`, the source's `manifestEnv`) against the moved chat's
    /// harness (`manifest.session.harness`), answered in the move's own `moved` reply
    /// (`hub/transfer_pull.rs`). Empty from a source older than the question.
    pub(in crate::hub) async fn env_lacking_for_move(
        &self,
        body: &Value,
        manifest: &Value,
    ) -> Vec<String> {
        match hub_ask(body, manifest) {
            Some(ask) => self.env_lacking_here(&ask, None).await,
            None => Vec::new(),
        }
    }
    /// The offered values of a move's finish that a start of the chat would lack here (RFD 0181
    /// B7 step 10, `transfer_secrets.rs`), by its `envAsk` against the chat's manifest: a name
    /// not lacking, or a finish with no `envAsk`, is not set. On with the move's offers
    /// (`chat_secrets::move_offers_on`).
    pub(in crate::hub) async fn offers_lacking(
        &self,
        offered: crate::chat_secrets::Offered,
        params: &Value,
        manifest: &Value,
    ) -> crate::chat_secrets::Offered {
        if offered.0.is_empty() {
            return offered;
        }
        let on = crate::chat_secrets::move_offers_on();
        let lacking = match hub_ask(params, manifest) {
            Some(ask) => self.env_lacking_with(on, &ask, None).await,
            None => Vec::new(),
        };
        crate::chat_secrets::Offered(
            offered.0.into_iter().filter(|(n, _)| lacking.contains(n)).collect(),
        )
    }
}

/// The preflight-shaped manifest [`Hub::env_lacking_with`] reads, made from op `move`'s `envAsk`
/// and the moved chat's manifest: None when the source sent no names.
fn hub_ask(body: &Value, manifest: &Value) -> Option<Value> {
    let ask = body.get("envAsk")?;
    let names = ask.get("names").filter(|n| n.is_array())?;
    Some(json!({"sessionId": manifest.get("sessionId"),
                "session": {"harness": manifest.pointer("/session/harness")},
                "env": names, "preset": ask.get("preset")}))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_env_ask_tests.rs"]
mod tests;
