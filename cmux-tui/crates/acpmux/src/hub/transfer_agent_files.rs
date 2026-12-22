//! Part of `Hub`; see `hub/mod.rs`. The agent's own session files going into a chat's bundle:
//! Claude Code's project file, Codex's rollout, pi's session, OpenCode's export and
//! cmux-harness's journal. A manual move (`transfer.rs` `export_grown`) and an Auto snapshot
//! (`auto_session/export/native.rs`) both carry the chat's agent memory through here, so the
//! two never name different files.

use super::transfer::NATIVE_DIGESTS;
use super::*;
use crate::native::antigravity as agy;

/// What [`Hub::export_agent_files`] put in a bundle, as the bundle's manifest names it.
pub(crate) struct AgentFiles {
    /// The manifest's `native` list: `{label, path, source?}`, `path` under the bundle's
    /// `native` folder.
    pub native: Vec<Value>,
    /// The manifest's `harness`: cmux-harness's durable state under the bundle's `harness`
    /// folder, null for any other agent.
    pub harness: Value,
}

impl Hub {
    /// Copies the agent's own files of the chat `meta` into its bundle folder `dir`.
    ///
    /// `grown` is a history-later prepare's copies of the files and what each holds
    /// (`transfer_precopy.rs` `PrefixFold`): a file that only grew past its copy moves into the
    /// bundle with that growth appended, and `dest`'s [`NATIVE_DIGESTS`] says what its first
    /// bytes hash to.
    pub(crate) fn export_agent_files(
        &self,
        meta: &SessionMeta,
        dir: &Path,
        dest: &Path,
        grown: Option<(&Path, &Value)>,
    ) -> Result<AgentFiles> {
        let native = crate::native::locate(meta);
        let harness = self.export_harness_state(meta, dir)?;
        let mut copied = Vec::new();
        if !native.is_empty() {
            crate::home_fs::create_dirs(dir.join("native"))?;
            let home = dirs::home_dir().unwrap_or_default();
            let mut digests = serde_json::Map::new();
            for (label, src) in native {
                let fast = grown.and_then(|(prepared, held)| {
                    let rel = crate::native::grow_into_from(
                        &src,
                        prepared,
                        &dir.join("native"),
                        &label,
                        &home,
                    );
                    let rel = rel
                        .inspect_err(|e| tracing::debug!("native file not grown: {e:#}"))
                        .ok()??;
                    let at = format!("native/{rel}");
                    if let Some(digest) = held.get(&at) {
                        digests.insert(at, digest.clone());
                    }
                    Some(rel)
                });
                let rel = match fast {
                    Some(rel) => Ok(rel),
                    None => crate::native::copy_into(&src, &dir.join("native"), &label),
                };
                if let Ok(rel) = rel {
                    copied.push(json!({"label": label, "path": rel, "source": src}));
                }
            }
            if !digests.is_empty() {
                let digests = Value::Object(digests).to_string();
                crate::home_fs::write(dest.join(NATIVE_DIGESTS), digests)?;
            }
        }
        // OpenCode keeps its sessions in a database: the session goes as its export. A failed
        // export still moves the chat, which then resumes from this log only.
        match crate::native::export_opencode(meta, &dir.join("native")) {
            Ok(Some(rel)) => {
                copied.push(json!({"label": crate::native::OPENCODE_EXPORT, "path": rel}))
            }
            Ok(None) => {}
            Err(e) => tracing::warn!(session = %meta.id, "opencode session not bundled: {e:#}"),
        }
        let agy_stores = self.antigravity_store_candidates(meta);
        match agy::export(meta, &agy_stores, &dir.join("native")) {
            Ok(xs) => copied.extend(xs.into_iter().map(|(l, p)| json!({"label": l, "path": p}))),
            Err(e) => tracing::warn!(session = %meta.id, "antigravity session not bundled: {e:#}"),
        }
        Ok(AgentFiles { native: copied, harness })
    }

    pub(super) fn antigravity_store_candidates(&self, meta: &SessionMeta) -> Vec<PathBuf> {
        let to_cli = agy::cli_store_from_gemini_dir;
        let mut out = Vec::new();
        let mut add = |p: PathBuf| {
            if !out.contains(&p) {
                out.push(p);
            }
        };
        if let Some(p) = meta.chat_store.as_ref().filter(|p| p.is_absolute()) {
            add(to_cli(p));
        }
        if let Some(v) = gemini_home_abs(&meta.session_env) {
            add(to_cli(&v));
        }
        if let Ok(cfg) = self.config.try_read()
            && let Ok(p) = super::resolve::session_profile_for_meta(&cfg, meta)
        {
            let h = dirs::home_dir().unwrap_or_default();
            let m = meta.model_request.as_deref().unwrap_or("");
            for env in [&p.env, &cfg.defaults_for(&meta.harness).env] {
                if let Some(v) = env.get("GEMINI_HOME").filter(|v| !v.is_empty()) {
                    let e = crate::config::expand_env_value(v, &meta.cwd, &h, m);
                    if !e.contains('$') && Path::new(&e).is_absolute() {
                        add(to_cli(Path::new(&e)));
                    }
                }
            }
        }
        add(self.harness_homes().antigravity);
        out
    }

    pub(super) async fn antigravity_target_store(&self, meta: &SessionMeta) -> PathBuf {
        let mut clean = meta.clone();
        (clean.chat_store, clean.session_env) = (None, Default::default());
        self.launch_env(&clean)
            .await
            .and_then(|(_, env)| gemini_home_abs(&env))
            .map(|d| agy::cli_store_from_gemini_dir(&d))
            .unwrap_or_else(|| self.harness_homes().antigravity)
    }

    pub(super) async fn restore_imported_native(
        &self,
        b: &Path,
        m: &SessionMeta,
        guarded: Option<super::transfer_guard::GuardedImport<'_>>,
        link: bool,
        the_chat: bool,
        replace_durable: bool,
    ) -> Result<usize, RpcError> {
        let base = match guarded {
            Some(g) => crate::native::guarded_plan(b, m)
                .map_err(anyhow::Error::msg)
                .and_then(|p| crate::native::restore_guarded(&p, g.replace_native))
                .map_err(|e| RpcError::new(-32000, format!("transfer.native: {e:#}")))?,
            None => crate::qos::off_worker(|| match (the_chat, link) {
                (true, _) => crate::native::restore_replacing(b, m),
                (false, true) => crate::native::restore_linked(b, m),
                (false, false) => crate::native::restore(b, m),
            })
            .unwrap_or_default(),
        };
        let store = self.antigravity_target_store(m).await;
        let (strict, rep) =
            guarded.map_or((false, the_chat || replace_durable), |g| (true, g.replace_native));
        match crate::qos::off_worker(|| agy::restore_into(b, m, &store, rep, strict)) {
            Ok(n) => Ok(base + n),
            Err(e) if strict => Err(RpcError::new(-32000, format!("transfer.native: {e:#}"))),
            Err(e) => {
                tracing::warn!(session = %m.id, "antigravity files not kept: {e:#}");
                Ok(base)
            }
        }
    }

    pub(super) async fn unacked_imported_native(&self, b: &Path, m: &SessionMeta) -> Vec<String> {
        let store = self.antigravity_target_store(m).await;
        crate::qos::off_worker(|| {
            [crate::native::unacked(b, m), agy::unacked(b, m, &store)].concat()
        })
    }
}

fn gemini_home_abs(env: &std::collections::BTreeMap<String, String>) -> Option<PathBuf> {
    env.get("GEMINI_HOME")
        .filter(|v| !v.is_empty() && !v.contains('$') && Path::new(v).is_absolute())
        .map(PathBuf::from)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_antigravity_tests.rs"]
mod antigravity_tests;
