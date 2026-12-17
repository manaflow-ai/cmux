//! Part of `Hub`; see `hub/mod.rs`. The `_acpmux/harnesses` reply.

use super::*;

use crate::config::folder_profiles::{self, FolderProfile};
use cmux_json::JsonSet as _;

#[cfg(test)]
thread_local! {
    /// How many times this thread walked every chat in a daemon for a harness's `reported` row.
    pub(super) static SESSION_WALKS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

impl Hub {
    /// Every configured harness: its profile, family, defaults, launcher and
    /// probe problems, and a profile file's display, capability, auth and
    /// sessions data; plus the profile sources' diagnostics.
    pub async fn harnesses_view(&self) -> Value {
        // Before the config lock: the table reads it with `try_read`.
        let web_modes = self.web_modes();
        let cfg = self.config.read().await;
        let chats = self.sessions_by_harness();
        let mut agents = serde_json::Map::new();
        for (name, p) in &cfg.harnesses {
            let mut v = serde_json::to_value(p).unwrap_or(Value::Null);
            if let Some(o) = v.as_object_mut() {
                let family = crate::config::derive_family(name, p);
                // The one icon every client draws (`config/harness_icon.rs`).
                let meta = cfg.profile_meta.get(name);
                let icon = crate::config::harness_icon::resolve(
                    name,
                    meta.and_then(|m| m.display_name.as_deref()),
                    p,
                    &family,
                    meta.map(|m| &m.loaded_icon),
                );
                o.insert("iconSpec".into(), json!(icon));
                o.insert("family".into(), json!(family));
                if crate::byo_endpoint::Kind::of_env(&p.env).is_some() {
                    o.insert("endpoint".into(), json!(true));
                }
                // Particle's inference: the app lists it only while Particle's release gate is open.
                if crate::byo_endpoint::is_particle(name, p) {
                    o.insert("particle".into(), json!(true));
                }
                // Pickers can't see remote endpoints. Explicit false distinguishes a custom
                // endpoint using a builtin name from an older host that omits the field.
                if crate::session_env::inference::local_harness(name) {
                    let required = crate::session_env::inference::local_router(name, p).is_some();
                    o.insert("requiresInferenceMode".into(), json!(required));
                }
                // What a remote device (a phone) may start with it: the modes
                // a session it starts runs in, the start mode first, or why
                // not (`web_modes::remote_start`, the remote guard's rules).
                let remote = match crate::web_modes::remote_start(&web_modes, name, p) {
                    Ok(modes) => json!({"startable": true, "modes": modes}),
                    Err(reason) => json!({"startable": false, "reason": reason}),
                };
                o.insert("remote".into(), remote);
                if let Some(r) = cfg.unavailable.get(name) {
                    o.insert("unavailable".into(), json!(r));
                }
                let (probe_error, confirmed, checking) = self.probe_view(name);
                if let Some(r) = probe_error {
                    // A sign-in the agent's login clears: the picker offers that login.
                    if crate::recovery::probe_wants_sign_in(&r) {
                        o.insert("probeSignIn".into(), json!(true));
                    }
                    o.insert("probeError".into(), json!(r));
                    if confirmed {
                        o.insert("probeErrorConfirmed".into(), json!(true));
                    }
                } else if checking {
                    o.insert("probeChecking".into(), json!(true));
                }
                let d = cfg.defaults_for(name);
                if !d.is_empty() {
                    o.insert("defaults".into(), json!(d));
                }
                // What a new chat here starts on (start_defaults.rs), for the composer's chip.
                if let Some(start) = self.start_view(&cfg, name, p) {
                    o.insert("start".into(), start);
                }
                // The modes and options its chats report (`start_mode.rs` `reported_options`):
                // a new chat's Mode and option pickers before any chat of it is open.
                if let Some(reported) =
                    self.reported_options(chats.get(name).map_or(&[], Vec::as_slice), name, p)
                {
                    o.insert("reported".into(), reported);
                }
                // A profile file's display, capability, auth and sessions data.
                if let Some(Value::Object(meta)) =
                    cfg.profile_meta.get(name).and_then(|m| serde_json::to_value(m).ok())
                {
                    for (k, x) in meta {
                        o.insert(k, x);
                    }
                }
            }
            agents.insert(name.clone(), v);
        }
        let mut view = json!({"harnesses": agents, "defaultHarness": cfg.default_harness, "families": cfg.families(), "defaults": cfg.defaults, "presets": cfg.presets, "diagnostics": cfg.profile_diagnostics, "catalog": self.catalog_harnesses(&cfg)});
        // The agent and model the person's app picked last for a new chat
        // (`_acpmux/new_chat_picks_set`): a remote device's New Agent Chat
        // starts there, as the app's does.
        if let Some(picks) = self.person.new_chat_picks() {
            view.set("lastPicks", picks);
        }
        view
    }
}

impl Hub {
    /// `_acpmux/harnesses {cwd?}`: the catalog (`harnesses_view`) and, with an
    /// absolute `cwd`, `folderProfiles`: the folder profiles a chat there
    /// sees, with their state (`folder_profile_row`). A Web or peer
    /// connection (`remote`) never gets them: a folder file is not catalog
    /// data, and its rows must not reach another device.
    pub async fn harnesses_reply(&self, params: &Value, remote: bool) -> Result<Value, RpcError> {
        let cwd = params.get("cwd").and_then(Value::as_str).filter(|c| !c.is_empty());
        let cwd = match cwd.map(PathBuf::from) {
            Some(cwd) if !cwd.is_absolute() => {
                return Err(RpcError::invalid_params("cwd must be an absolute path"));
            }
            other => other,
        };
        // Until startup has read the login shell, PATH is the app's bare one and
        // the catalog lacks every harness installed under the person's home. Not
        // the rest of startup: launcher checks can take seconds each.
        let _ = self.catalog_ready.subscribe().wait_for(|ready| *ready).await;
        // A start's own read (`forStart`, cmux-tui's `ready_catalog`) resolves the harness it will
        // start as `session/new` does (`rediscover.rs`): the start refuses `harness_missing` from
        // this reply before `session/new` runs, so a Claude the bare startup PATH missed (the 3 s
        // login shell read failed on a just-created Cloud machine) refused the chat although
        // `session/new` would have found it (prod app-chat probe, 5 starts in 24 h, 11-24).
        if params.get("forStart").and_then(Value::as_bool) == Some(true) {
            let harness = params.get("harness").and_then(Value::as_str).filter(|h| !h.is_empty());
            self.rediscover_head(harness, None).await;
        }
        let mut view = self.harnesses_view().await;
        let Some(cwd) = cwd.filter(|_| !remote) else { return Ok(view) };
        let cfg = self.config.read().await.clone();
        let rows = tokio::task::spawn_blocking(move || match cfg.folder_gate.as_ref() {
            Some(gate) => folder_profiles::scan_for_cwd(&cfg, gate, &cwd)
                .iter()
                .map(folder_profile_row)
                .collect(),
            None => Vec::new(),
        })
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
        view.set("folderProfiles", Value::Array(rows));
        Ok(view)
    }
}

/// One `folderProfiles` row: id, folder, path, state, diagnostics, and when
/// the file parsed displayName?, icon?, kind and family. Never the command
/// line or env.
fn folder_profile_row(fp: &FolderProfile) -> Value {
    let mut row = json!({
        "id": fp.id,
        "folder": fp.folder,
        "path": fp.path,
        "state": fp.state,
        "diagnostics": fp.diagnostics,
    });
    if let Some(meta) = &fp.meta {
        if let Some(name) = &meta.display_name {
            row.set("displayName", json!(name));
        }
        if let Some(icon) = &meta.icon {
            row.set("icon", json!(icon));
        }
    }
    if let Some(profile) = &fp.profile {
        row.set("kind", json!(profile.kind));
        row.set("family", json!(crate::config::derive_family(&fp.id, profile)));
    }
    row
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "harness_view_tests.rs"]
mod tests;
