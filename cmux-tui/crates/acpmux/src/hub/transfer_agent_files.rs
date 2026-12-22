//! Part of `Hub`; see `hub/mod.rs`. The agent's own session files going into a chat's bundle:
//! Claude Code's project file, Codex's rollout, pi's session, OpenCode's export and
//! cmux-harness's journal. A manual move (`transfer.rs` `export_grown`) and an Auto snapshot
//! (`auto_session/export/native.rs`) both carry the chat's agent memory through here, so the
//! two never name different files.

use super::transfer::NATIVE_DIGESTS;
use super::*;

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
        match crate::native::antigravity::export(
            meta,
            &self.antigravity_store_candidates(meta),
            &dir.join("native"),
        ) {
            Ok(exported) => {
                copied.extend(exported.into_iter().map(|(l, p)| json!({"label": l, "path": p})))
            }
            Err(e) => tracing::warn!(session = %meta.id, "antigravity session not bundled: {e:#}"),
        }
        Ok(AgentFiles { native: copied, harness })
    }

    pub(super) fn antigravity_store_candidates(&self, meta: &SessionMeta) -> Vec<PathBuf> {
        let to_cli = crate::native::antigravity::cli_store_from_gemini_dir;
        let mut raw = Vec::new();
        raw.extend(meta.chat_store.iter().filter(|p| p.is_absolute()).map(|p| to_cli(p)));
        raw.extend(gemini_home_abs(&meta.session_env).map(|v| to_cli(&v)));
        if let Ok(cfg) = self.config.try_read()
            && let Ok(p) = super::resolve::session_profile_for_meta(&cfg, meta)
        {
            let (home, model) =
                (dirs::home_dir().unwrap_or_default(), meta.model_request.as_deref().unwrap_or(""));
            for env in [&p.env, &cfg.defaults_for(&meta.harness).env] {
                if let Some(v) = env.get("GEMINI_HOME").filter(|v| !v.is_empty()) {
                    let exp = crate::config::expand_env_value(v, &meta.cwd, &home, model);
                    if !exp.contains('$') && Path::new(&exp).is_absolute() {
                        raw.push(to_cli(Path::new(&exp)));
                    }
                }
            }
        }
        raw.push(self.harness_homes().antigravity);
        raw.into_iter().fold(Vec::new(), |mut out, p| {
            if !out.contains(&p) {
                out.push(p);
            }
            out
        })
    }

    pub(super) async fn antigravity_target_store(&self, meta: &SessionMeta) -> PathBuf {
        let mut clean = meta.clone();
        (clean.chat_store, clean.session_env) = (None, Default::default());
        if let Some((_, env)) = self.launch_env(&clean).await
            && let Some(d) = gemini_home_abs(&env)
        {
            return crate::native::antigravity::cli_store_from_gemini_dir(&d);
        }
        self.harness_homes().antigravity
    }

    pub(super) async fn restore_imported_native(
        &self,
        bundle: &Path,
        meta: &SessionMeta,
        guarded: Option<super::transfer_guard::GuardedImport<'_>>,
        link: bool,
        the_chat: bool,
        replace_durable: bool,
    ) -> Result<usize, RpcError> {
        let base = match guarded {
            Some(g) => crate::native::guarded_plan(bundle, meta)
                .map_err(anyhow::Error::msg)
                .and_then(|p| crate::native::restore_guarded(&p, g.replace_native))
                .map_err(|e| RpcError::new(-32000, format!("transfer.native: {e:#}")))?,
            None => crate::qos::off_worker(|| match (the_chat, link) {
                (true, _) => crate::native::restore_replacing(bundle, meta),
                (false, true) => crate::native::restore_linked(bundle, meta),
                (false, false) => crate::native::restore(bundle, meta),
            })
            .unwrap_or_default(),
        };
        let store = self.antigravity_target_store(meta).await;
        let (strict, replace) =
            guarded.map_or((false, the_chat || replace_durable), |g| (true, g.replace_native));
        match crate::qos::off_worker(|| {
            crate::native::antigravity::restore_into(bundle, meta, &store, replace, strict)
        }) {
            Ok(n) => Ok(base + n),
            Err(e) if strict => Err(RpcError::new(-32000, format!("transfer.native: {e:#}"))),
            Err(e) => {
                tracing::warn!(session = %meta.id, "antigravity files not kept: {e:#}");
                Ok(base)
            }
        }
    }

    pub(super) async fn unacked_imported_native(&self, b: &Path, m: &SessionMeta) -> Vec<String> {
        let store = self.antigravity_target_store(m).await;
        crate::qos::off_worker(|| {
            [crate::native::unacked(b, m), crate::native::antigravity::unacked(b, m, &store)]
                .concat()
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
