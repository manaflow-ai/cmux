use super::*;

impl Hub {
    /// A Claude binding held by the source cannot launch here. Restore the destination's
    /// usual Claude launch only when its own configured route or login is ready.
    pub(crate) async fn prepare_claude_move_without_credential(
        &self,
        meta: &mut SessionMeta,
    ) -> Result<(), RpcError> {
        let unavailable = super::credentials::credential_needed;
        let (profile, defaults) = {
            let config = self.config.read().await;
            let profile = super::resolve::session_profile_checked(
                &config,
                &meta.harness,
                &meta.cwd,
                meta.remote_origin,
            )
            .map_err(|_| unavailable())?;
            (profile, config.defaults_for(&meta.harness))
        };
        if crate::config::derive_family(&meta.harness, &profile) != "claude" {
            return Err(unavailable());
        }
        meta.credential_connection = None;
        meta.credential_model = None;
        meta.credential_withdrawn = false;
        meta.claude_token_recovery = None;
        meta.claude_login_restart_pending = None;
        let launch = self
            .spawn_profile_with(meta, &profile, &defaults.env, None)
            .await
            .map_err(|_| unavailable())?;
        let env = crate::agent::resolved_profile_env(&launch).map_err(|_| unavailable())?;
        if ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"]
            .iter()
            .any(|key| env.get(*key).is_some_and(|value| !value.trim().is_empty()))
        {
            return Ok(());
        }
        if !crate::claude_cloud_auth::launches_claude_itself(&launch.argv) {
            return Err(unavailable());
        }
        let cli = crate::agent_login::Cli { program: launch.argv[0].clone(), globals: vec![], env };
        let machine = crate::agent_login::Machine {
            root: self.vm_marker_root(),
            home: dirs::home_dir().unwrap_or_default(),
        };
        let status =
            crate::agent_login::claude_status(&machine, &cli).await.map_err(|_| unavailable())?;
        if status["signedIn"] == true || status["apiKey"] == true {
            Ok(())
        } else {
            Err(unavailable())
        }
    }

    pub(crate) fn harness_pi_session_optional(
        root: &Path,
        agent_id: &str,
    ) -> Result<Option<(PathBuf, Vec<u8>)>> {
        if !plain_agent_session(agent_id) {
            return Err(anyhow::anyhow!("invalid cmux-harness ACP session id"));
        }
        let mut found = None;
        for entry in std::fs::read_dir(root)? {
            let entry = entry?;
            let path = entry.path();
            let file_type = std::fs::symlink_metadata(&path)?.file_type();
            if !file_type.is_file() || path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                continue;
            }
            let bytes = std::fs::read(&path)?;
            let first = bytes.splitn(2, |b| *b == b'\n').next().unwrap_or_default();
            let Ok(header) = serde_json::from_slice::<Value>(first) else { continue };
            let id = header.get("id").and_then(Value::as_str);
            let valid = header.get("type").and_then(Value::as_str) == Some("session")
                && header.get("cwd").and_then(Value::as_str).is_some();
            if valid && id == Some(agent_id) {
                if found.is_some() {
                    return Err(anyhow::anyhow!("multiple Pi sessions match ACP session id"));
                }
                found = Some((path, bytes));
            }
        }
        Ok(found)
    }

    pub(crate) fn harness_pi_session(root: &Path, agent_id: &str) -> Result<(PathBuf, Vec<u8>)> {
        Self::harness_pi_session_optional(root, agent_id)?
            .ok_or_else(|| anyhow::anyhow!("Pi session file for ACP session id is missing"))
    }

    pub(crate) fn rebind_harness_pi_session(bytes: &[u8], agent_id: &str, cwd: &Path) -> Result<Vec<u8>> {
        let Some(split) = bytes.iter().position(|b| *b == b'\n') else {
            return Err(anyhow::anyhow!("Pi session file has no header"));
        };
        let mut header: Value = serde_json::from_slice(bytes.get(..split).unwrap_or_default())?;
        let id = header.get("id").and_then(Value::as_str);
        if header.get("type").and_then(Value::as_str) != Some("session")
            || header.get("cwd").and_then(Value::as_str).is_none()
            || id != Some(agent_id)
        {
            return Err(anyhow::anyhow!(
                "Pi session header is not a valid session for this ACP id"
            ));
        }
        header.set("cwd", Value::String(cwd.to_string_lossy().into_owned()));
        let mut out = serde_json::to_vec(&header)?;
        out.push(b'\n');
        out.extend_from_slice(bytes.get(split + 1..).unwrap_or_default());
        Ok(out)
    }

    pub(crate) fn prepare_harness_state(
        &self,
        meta: &SessionMeta,
        replace_durable: bool,
    ) -> Result<()> {
        if meta.harness != "cmux-harness" {
            return Ok(());
        }
        let Some(agent_id) = meta.agent_session_id.as_deref() else { return Ok(()) };
        if !plain_agent_session(agent_id) {
            return Err(anyhow::anyhow!("invalid cmux-harness ACP session id"));
        }
        let Some(session_dir) = self.store.session_dir(&meta.id) else { return Ok(()) };
        let Some(root) = session_dir.parent() else { return Ok(()) };
        let marker = root.join(format!(".{agent_id}.durable-transfer-state"));
        let _state_lock = harness_state_lock();
        if std::fs::symlink_metadata(&marker).is_ok() {
            return Err(anyhow::anyhow!("durable transfer recovery marker is already present"));
        }
        let prepared = write_json_atomic(
            &marker,
            &json!({
                "outerId": meta.id,
                "agentId": agent_id,
                "replaceDurable": replace_durable,
                "phase": "prepared",
            }),
        );
        if prepared.is_err() && marker_names(&marker, &meta.id) {
            // Renamed into place before a later step failed: no marker was here before, so it is
            // this import's, and the failed preparation must not leave it.
            let _ = crate::home_fs::remove_file(&marker);
        }
        prepared
    }

    /// Undo a failed import's prepared durable state as a restart would (`recover_durable_marker`),
    /// so a retry on this daemon finds no marker of it. Before its store goes: that names the
    /// owner. A staged one (files installed, backups taken) is left whole for the next start's
    /// sweep, which rolls it back before any chat loads. Returns whether the failed import's store
    /// must stay for that sweep to prove the marker's owner: not for a replacement, whose owner is
    /// the store the receive moved aside and puts back (`transfer_in.rs`).
    #[must_use]
    pub(crate) fn abort_harness_state(&self, meta: &SessionMeta) -> bool {
        if meta.harness != "cmux-harness" {
            return false;
        }
        let Some(agent_id) = meta.agent_session_id.as_deref() else { return false };
        let Some(session_dir) = self.store.session_dir(&meta.id) else { return false };
        let Some(root) = session_dir.parent() else { return false };
        let marker = root.join(format!(".{agent_id}.durable-transfer-state"));
        let _state_lock = harness_state_lock();
        let Some(value) =
            std::fs::read(&marker).ok().and_then(|raw| serde_json::from_slice::<Value>(&raw).ok())
        else {
            return false;
        };
        if value.get("outerId").and_then(Value::as_str) != Some(meta.id.as_str()) {
            return false;
        }
        if value.get("phase").and_then(Value::as_str) == Some("prepared") {
            self.recover_durable_marker(root, &marker, agent_id);
            return false;
        }
        value.get("replaceDurable").and_then(Value::as_bool) != Some(true)
    }

    /// A failed import's store goes once its durable state is rolled back (`abort_harness_state`).
    pub(crate) fn drop_failed_import(&self, meta: &SessionMeta) {
        if self.abort_harness_state(meta) {
            // The store stays; its log writer goes, as `delete` drops it: a sweep may remove the
            // store before a retry writes it again.
            self.store.close_log(&meta.id);
            tracing::warn!(session = %meta.id, "a failed import's staged durable state waits for the next start to roll it back");
        } else {
            self.remove_cached_closed_summary(&meta.id);
            // The book tee (`book_tee.rs`) needs no `forget` here, as a purge does: it holds no
            // actor for this chat. Its hook runs in `write_record_locked`, which an import's
            // lines never pass (`copy_bundle_events` appends to the store), and its drain and
            // pass act only on chats in `sessions`, which an import joins after its last
            // rollback.
            let _ = self.store.delete(&meta.id);
        }
    }

    pub(crate) fn export_harness_state(&self, meta: &SessionMeta, dir: &Path) -> Result<Value> {
        if meta.harness != "cmux-harness" {
            return Ok(Value::Null);
        }
        let agent_id = meta.agent_session_id.as_deref().ok_or_else(|| {
            anyhow::anyhow!("cmux-harness durable state requires an ACP session id")
        })?;
        if !plain_agent_session(agent_id) {
            return Err(anyhow::anyhow!("invalid cmux-harness ACP session id"));
        }
        let Some(session_dir) = self.store.session_dir(&meta.id) else {
            return Err(anyhow::anyhow!(
                "cmux-harness durable state requires a local session store"
            ));
        };
        let root =
            session_dir.parent().ok_or_else(|| anyhow::anyhow!("invalid session store root"))?;
        let legacy_root = dirs::home_dir()
            .map(|home| home.join(".cmux-harness").join("sessions"))
            .filter(|legacy| legacy != root);
        let current_state_present = std::fs::symlink_metadata(root.join(agent_id)).is_ok()
            || std::fs::read_dir(root).into_iter().flatten().flatten().any(|entry| {
                let path = entry.path();
                if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                    return false;
                }
                let Ok(bytes) = std::fs::read(path) else { return false };
                let first = bytes.splitn(2, |b| *b == b'\n').next().unwrap_or_default();
                serde_json::from_slice::<Value>(first).ok().and_then(|header| {
                    header
                        .get("id")
                        .or_else(|| header.get("sessionId"))
                        .and_then(Value::as_str)
                        .map(|id| id == agent_id)
                }) == Some(true)
            });
        let (journal_root, pi_session_path, session_bytes) =
            match Self::harness_pi_session_optional(root, agent_id)? {
                Some((path, bytes)) => (root.to_path_buf(), path, bytes),
                None if !current_state_present => {
                    let legacy = legacy_root.ok_or_else(|| {
                        anyhow::anyhow!("Pi session file for ACP session id is missing")
                    })?;
                    let durable = legacy
                        .parent()
                        .map(|parent| parent.join("durable"))
                        .ok_or_else(|| anyhow::anyhow!("invalid legacy harness root"))?;
                    let (path, bytes) = Self::harness_pi_session(&legacy, agent_id)?;
                    (durable, path, bytes)
                }
                None => {
                    return Err(anyhow::anyhow!(
                        "current cmux-harness state is present but its Pi session is invalid"
                    ));
                }
            };
        let journal = journal_root.join(agent_id).join("journal.ndjson");
        let pi_filename = pi_session_path
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or_else(|| anyhow::anyhow!("Pi session filename is not valid UTF-8"))?;
        if pi_filename.is_empty()
            || pi_filename.len() > 256
            || !pi_filename.ends_with(".jsonl")
            || Path::new(pi_filename).components().count() != 1
        {
            return Err(anyhow::anyhow!("Pi session filename is unsafe"));
        }
        let read_private = |path: &Path, label: &str| -> Result<Vec<u8>> {
            let meta = std::fs::symlink_metadata(path)?;
            if !meta.file_type().is_file() {
                return Err(anyhow::anyhow!("{label} is not a regular file"));
            }
            std::fs::read(path).map_err(|e| anyhow::anyhow!("read {label}: {e}"))
        };
        let journal_bytes = read_private(&journal, "durable journal")?;
        let target = dir.join("harness");
        crate::home_fs::create_dirs(&target)?;
        crate::home_fs::write(target.join("journal.ndjson"), &journal_bytes)?;
        crate::home_fs::write(target.join("session.jsonl"), &session_bytes)?;
        Ok(json!({
            "sessionId": agent_id,
            "journal": {"path": "harness/journal.ndjson", "size": journal_bytes.len(), "sha256": crate::sha256::sha256_hex(&journal_bytes)},
            "session": {"path": "harness/session.jsonl", "filename": pi_filename, "size": session_bytes.len(), "sha256": crate::sha256::sha256_hex(&session_bytes)},
        }))
    }

    pub(crate) fn restore_harness_state(
        &self,
        bundle: &Path,
        meta: &SessionMeta,
        replace_durable: bool,
    ) -> Result<()> {
        if meta.harness != "cmux-harness" {
            return Ok(());
        }
        let agent_id = meta.agent_session_id.as_deref().ok_or_else(|| {
            anyhow::anyhow!("cmux-harness durable transfer requires an ACP session id")
        })?;
        if !plain_agent_session(agent_id) {
            return Err(anyhow::anyhow!("invalid cmux-harness ACP session id"));
        }
        let manifest: Value =
            serde_json::from_str(&std::fs::read_to_string(bundle.join("manifest.json"))?)?;
        let spec = manifest
            .get("harness")
            .filter(|v| !v.is_null())
            .ok_or_else(|| anyhow::anyhow!("missing cmux-harness durable manifest"))?;
        if spec.get("sessionId").and_then(Value::as_str) != Some(agent_id) {
            return Err(anyhow::anyhow!("cmux-harness ACP session id mismatch"));
        }
        let checked = |key: &str, path: &str| -> Result<Vec<u8>> {
            let item = spec
                .get(key)
                .ok_or_else(|| anyhow::anyhow!("missing cmux-harness {key} manifest"))?;
            if item.get("path").and_then(Value::as_str) != Some(path) {
                return Err(anyhow::anyhow!("invalid cmux-harness durable path"));
            }
            let bytes = std::fs::read(bundle.join(path))?;
            if item.get("size").and_then(Value::as_u64) != Some(bytes.len() as u64)
                || item.get("sha256").and_then(Value::as_str)
                    != Some(crate::sha256::sha256_hex(&bytes).as_str())
            {
                return Err(anyhow::anyhow!("cmux-harness durable digest mismatch"));
            }
            Ok(bytes)
        };
        let journal_bytes = checked("journal", "harness/journal.ndjson")?;
        let session_bytes = checked("session", "harness/session.jsonl")?;
        let pi_filename_owned;
        let mut pi_filename = spec
            .get("session")
            .and_then(|v| v.get("filename"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if pi_filename.is_empty() {
            pi_filename_owned = format!("{agent_id}.jsonl");
            pi_filename = &pi_filename_owned;
        }
        if pi_filename.is_empty()
            || pi_filename.len() > 256
            || !pi_filename.ends_with(".jsonl")
            || Path::new(pi_filename).components().count() != 1
        {
            return Err(anyhow::anyhow!("Pi session filename is unsafe"));
        }
        let session_bytes = Self::rebind_harness_pi_session(&session_bytes, agent_id, &meta.cwd)?;
        let _state_lock = HARNESS_STATE_LOCK
            .lock()
            .map_err(|_| anyhow::anyhow!("durable transfer lock poisoned"))?;
        let session_dir = self
            .store
            .session_dir(&meta.id)
            .ok_or_else(|| anyhow::anyhow!("target has no local session store"))?;
        let root = session_dir
            .parent()
            .ok_or_else(|| anyhow::anyhow!("invalid target session store root"))?;
        let journal_dir = root.join(agent_id);
        let journal_dir_was_present = std::fs::symlink_metadata(&journal_dir).is_ok();
        if let Ok(meta) = std::fs::symlink_metadata(&journal_dir)
            && (meta.file_type().is_symlink() || !meta.file_type().is_dir())
        {
            return Err(anyhow::anyhow!("target durable session is not a real directory"));
        }
        if std::fs::symlink_metadata(&journal_dir).is_ok() && !replace_durable {
            return Err(anyhow::anyhow!("target durable session is already occupied"));
        }
        if let Ok(owner) = std::fs::symlink_metadata(journal_dir.join("owner.sqlite"))
            && owner.file_type().is_symlink()
        {
            return Err(anyhow::anyhow!("target durable owner lock is symlinked"));
        }
        if !replace_durable && Self::harness_pi_session_optional(root, agent_id)?.is_some() {
            return Err(anyhow::anyhow!("target already has a Pi session for this ACP id"));
        }
        let existing_pi =
            if replace_durable { Self::harness_pi_session_optional(root, agent_id)? } else { None };
        let pi_target = existing_pi
            .as_ref()
            .map(|(path, _)| path.clone())
            .unwrap_or_else(|| root.join(pi_filename));
        if let Ok(meta) = std::fs::symlink_metadata(&pi_target) {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(anyhow::anyhow!("target Pi session is not a real file"));
            }
            if existing_pi.is_none() {
                return Err(anyhow::anyhow!("target Pi session filename is already occupied"));
            }
        }
        let journal = journal_dir.join("journal.ndjson");
        let journal_tmp = journal_dir.join("journal.ndjson.importing");
        let journal_backup = journal_dir.join("journal.ndjson.transfer-backup");
        let target_filename = pi_target
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or_else(|| anyhow::anyhow!("Pi session target filename is invalid"))?;
        let session_tmp = root.join(format!("{target_filename}.importing"));
        let session_backup = root.join(format!("{target_filename}.transfer-backup"));
        for path in [&journal_tmp, &session_tmp, &journal_backup, &session_backup] {
            if std::fs::symlink_metadata(path).is_ok() {
                return Err(anyhow::anyhow!("durable transfer temporary path is occupied"));
            }
        }
        let durable_state = root.join(format!(".{agent_id}.durable-transfer-state"));
        if let Ok(raw) = std::fs::read(&durable_state) {
            let prepared: Value = serde_json::from_slice(&raw)?;
            if prepared.get("outerId").and_then(Value::as_str) != Some(meta.id.as_str()) {
                return Err(anyhow::anyhow!(
                    "durable transfer recovery marker belongs to another session"
                ));
            }
        }
        write_json_atomic(
            &durable_state,
            &json!({
                "agentId": agent_id,
                "outerId": meta.id,
                "replaceDurable": replace_durable,
                "phase": "staged",
                "transferId": manifest["transferId"],
                "piFilename": target_filename,
                "journalDirWasPresent": journal_dir_was_present,
                "hadJournal": std::fs::symlink_metadata(&journal).is_ok(),
                "hadPi": std::fs::symlink_metadata(&pi_target).is_ok(),
            }),
        )?;
        crate::home_fs::create_dirs(&journal_dir)?;
        let mut installed_journal = false;
        let mut installed_pi = false;
        let mut backed_journal = false;
        let mut backed_pi = false;
        let install = (|| -> Result<()> {
            use std::io::Write;
            let mut file = crate::home_fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&journal_tmp)?;
            file.write_all(&journal_bytes)?;
            file.sync_all()?;
            let mut file = crate::home_fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&session_tmp)?;
            file.write_all(&session_bytes)?;
            file.sync_all()?;
            if replace_durable {
                if std::fs::symlink_metadata(&journal).is_ok() {
                    crate::home_fs::rename(&journal, &journal_backup)?;
                    backed_journal = true;
                }
                if std::fs::symlink_metadata(&pi_target).is_ok() {
                    if let Err(e) = crate::home_fs::rename(&pi_target, &session_backup) {
                        let _ = crate::home_fs::rename(&journal_backup, &journal);
                        backed_journal = false;
                        return Err(e.into());
                    }
                    backed_pi = true;
                }
            }
            crate::home_fs::rename(&journal_tmp, &journal)?;
            installed_journal = true;
            crate::home_fs::rename(&session_tmp, &pi_target)?;
            installed_pi = true;
            std::fs::File::open(&journal_dir)?.sync_all()?;
            std::fs::File::open(root)?.sync_all()?;
            Ok(())
        })();
        if let Err(e) = install {
            let _ = crate::home_fs::remove_file(&journal_tmp);
            let _ = crate::home_fs::remove_file(&session_tmp);
            if installed_journal {
                let _ = crate::home_fs::remove_file(&journal);
            }
            if installed_pi {
                let _ = crate::home_fs::remove_file(&pi_target);
            }
            let mut restored = true;
            if backed_journal {
                restored &= crate::home_fs::rename(&journal_backup, &journal).is_ok();
            }
            if backed_pi {
                restored &= crate::home_fs::rename(&session_backup, &pi_target).is_ok();
            }
            if !journal_dir_was_present {
                let _ = crate::home_fs::remove_dir(&journal_dir);
            }
            // A backup that could not go back keeps the marker, staged: the next start's sweep
            // puts it back (`recover_durable_marker`) instead of it being lost.
            if restored {
                let _ = crate::home_fs::remove_file(&durable_state);
            }
            return Err(e);
        }
        Ok(())
    }

    pub(crate) fn mark_harness_state_committed(&self, meta: &SessionMeta) -> Result<()> {
        if meta.harness != "cmux-harness" {
            return Ok(());
        }
        let Some(agent_id) = meta.agent_session_id.as_deref() else { return Ok(()) };
        let Some(session_dir) = self.store.session_dir(&meta.id) else { return Ok(()) };
        let Some(root) = session_dir.parent() else { return Ok(()) };
        let state = root.join(format!(".{agent_id}.durable-transfer-state"));
        let mut marker = serde_json::from_slice::<Value>(&std::fs::read(&state)?)?;
        marker.set("phase", json!("committed"));
        write_json_atomic(&state, &marker)
    }

    pub(crate) fn finalize_harness_state(&self, meta: &SessionMeta) -> Result<()> {
        if meta.harness != "cmux-harness" {
            return Ok(());
        }
        let Some(agent_id) = meta.agent_session_id.as_deref() else { return Ok(()) };
        let Some(session_dir) = self.store.session_dir(&meta.id) else { return Ok(()) };
        let Some(root) = session_dir.parent() else { return Ok(()) };
        let state = root.join(format!(".{agent_id}.durable-transfer-state"));
        let mut marker = serde_json::from_slice::<Value>(&std::fs::read(&state)?)?;
        marker.set("phase", json!("committed"));
        write_json_atomic(&state, &marker)?;
        let filename = marker.get("piFilename").and_then(Value::as_str).unwrap_or("");
        if !filename.is_empty() {
            crate::home_fs::remove_file(root.join(format!("{filename}.transfer-backup"))).or_else(
                |e| {
                    if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) }
                },
            )?;
        }
        crate::home_fs::remove_file(root.join(agent_id).join("journal.ndjson.transfer-backup"))
            .or_else(|e| if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) })?;
        crate::home_fs::remove_file(&state)
            .or_else(|e| if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) })?;
        std::fs::File::open(root)?.sync_all()?;
        Ok(())
    }
}
