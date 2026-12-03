//! Part of `transfer_in.rs`: a daemon that died midway through taking a chat in puts back what it
//! staged at its next start (an outer store staged for a replacement, a durable transfer marker).

use super::*;

/// The marker of a chat new here whose move is under way (`.{id}.move-in`, beside its store).
const MOVE_IN: &str = ".move-in";

/// Held by a finish while the chat it takes in is new here and its `transferred_in` not yet
/// durable; dropped on every answer. One a stop left behind is read at the next start
/// (`recover_unreceipted_moves`).
pub(in crate::hub) struct MoveIn(PathBuf);

impl Drop for MoveIn {
    fn drop(&mut self) {
        let _ = crate::home_fs::remove_file(&self.0);
    }
}

impl Hub {
    /// What a daemon that died midway through taking a chat in left, put right at its start.
    pub(in crate::hub) fn recover_transfers_in(&self) {
        self.recover_unreceipted_moves();
        self.recover_staged_replacements();
    }

    /// Marks chat `id`, new here, as taken in by move `transfer_id` until its receipt. Not
    /// synced (no sync under the freeze): it outlives the daemon's death (a quit, a crash, a
    /// kill), which is what cuts a move.
    pub(in crate::hub) fn mark_move_in(&self, id: &str, transfer_id: &Value) -> Option<MoveIn> {
        let root = self.store.session_path(id)?.parent()?.to_path_buf();
        let path = root.join(format!(".{id}{MOVE_IN}"));
        let tmp = root.join(format!(".{id}{MOVE_IN}.tmp"));
        let bytes = serde_json::to_vec(&json!({"id": id, "transferId": transfer_id})).ok()?;
        let written =
            crate::home_fs::write(&tmp, bytes).and_then(|()| crate::home_fs::rename(&tmp, &path));
        if let Err(error) = written {
            tracing::warn!(session = %id, "move-in marker not written: {error}");
            let _ = crate::home_fs::remove_file(&tmp);
            return None;
        }
        Some(MoveIn(path))
    }

    /// A chat new here whose move was cut before its `transferred_in` was durable never landed:
    /// its finish never answered and this machine's word is that it has no such move, so the
    /// source keeps the chat. Its copy here goes before the chats load, or it would come back as
    /// a second live chat. One whose receipt is in its log stays; one whose log does not read
    /// stays marked for the next start.
    pub(in crate::hub) fn recover_unreceipted_moves(&self) {
        let Some(probe) = self.store.session_path("__cmux_harness_recovery_probe__") else {
            return;
        };
        let Some(root) = probe.parent() else { return };
        let Ok(entries) = std::fs::read_dir(root) else { return };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') && name.ends_with(&format!("{MOVE_IN}.tmp")) {
                let _ = crate::home_fs::remove_file(entry.path());
                continue;
            }
            let Some(id) = name.strip_prefix('.').and_then(|n| n.strip_suffix(MOVE_IN)) else {
                continue;
            };
            if !super::transfer::is_plain_id(id) {
                continue;
            }
            let transfer_id = std::fs::read(entry.path())
                .ok()
                .and_then(|raw| serde_json::from_slice::<Value>(&raw).ok())
                .and_then(|v| v.get("transferId").and_then(Value::as_str).map(str::to_owned));
            let mut landed = false;
            let read = self.store.scan_kinds(id, &["transferred_in"], &mut |e: EventRecord| {
                landed |= e.kind == "transferred_in"
                    && e.msg.get("transferId").and_then(Value::as_str) == transfer_id.as_deref();
                !landed
            });
            if read.is_err() && self.store.session_path(id).is_some_and(|p| p.exists()) {
                continue;
            }
            if !landed {
                tracing::warn!(session = %id, "a move cut before its receipt left its copy here: removed");
                if let Err(error) = self.store.delete(id) {
                    tracing::warn!(session = %id, "remove an unreceipted move's copy: {error:#}");
                    continue;
                }
            }
            let _ = crate::home_fs::remove_file(entry.path());
        }
    }

    /// Recover an outer session store staged for a replacement before a daemon crash.
    pub(in crate::hub) fn recover_staged_replacements(&self) {
        let Some(probe) = self.store.session_path("__cmux_harness_recovery_probe__") else {
            return;
        };
        let Some(root) = probe.parent() else { return };
        let Ok(entries) = std::fs::read_dir(root) else { return };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.ends_with(".durable-transfer-state.importing")
                || name.ends_with(".replacement-state.json.importing")
            {
                let _ = crate::home_fs::remove_file(entry.path());
            } else if is_retired_backup(&name) {
                // A committed move's old store whose delete a stop cut short.
                let _ = crate::home_fs::remove_dir_all(entry.path());
            }
        }
        let Ok(entries) = std::fs::read_dir(root) else { return };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(id) =
                name.strip_prefix(".").and_then(|n| n.strip_suffix(".replacement-backup"))
            else {
                continue;
            };
            if !super::transfer::is_plain_id(id) {
                continue;
            }
            let target = root.join(id);
            let state = entry.path().with_extension("replacement-state.json");
            let Ok(raw) = std::fs::read(&state) else {
                // Unmarked: its finish stopped before the marker beside the import landed, so it
                // never answered and the source holds the chat; the old store comes back.
                // Not under a finish here, which marks or puts back its own (held, it is busy).
                if std::fs::symlink_metadata(&state).is_err()
                    && RECEIVES.try_lock().is_ok()
                    && let Some(agent) = backup_agent(&entry.path())
                    && recovery_owner(root, &agent, id)
                {
                    if std::fs::symlink_metadata(&target).is_ok() {
                        let _ = crate::home_fs::remove_dir_all(&target);
                    }
                    let _ = crate::home_fs::rename(entry.path(), &target);
                }
                continue;
            };
            let Ok(value) = serde_json::from_slice::<Value>(&raw) else { continue };
            let owner_agent = value.get("agentId").and_then(Value::as_str).unwrap_or("");
            if value.get("id").and_then(Value::as_str) != Some(id)
                || !recovery_owner(root, owner_agent, id)
            {
                continue;
            }
            let phase = value.get("phase").and_then(Value::as_str).unwrap_or("");
            if phase != "staged" && phase != "committed" {
                continue;
            }
            let landed = if let Some(transfer_id) = value.get("transferId").and_then(Value::as_str)
            {
                let mut landed = false;
                let _ =
                    self.store.scan_kinds(id, &["transferred_in"], &mut |event: EventRecord| {
                        landed |= event.kind == "transferred_in"
                            && event.msg.get("transferId").and_then(Value::as_str)
                                == Some(transfer_id);
                        !landed
                    });
                landed
            } else {
                false
            };
            let committed = phase == "committed" || landed;
            if committed {
                let _ = crate::home_fs::remove_dir_all(entry.path());
            } else {
                if std::fs::symlink_metadata(&target).is_ok() {
                    let _ = crate::home_fs::remove_dir_all(&target);
                }
                let _ = crate::home_fs::rename(entry.path(), target);
            }
        }
        let Ok(entries) = std::fs::read_dir(root) else { return };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some(agent_id) =
                name.strip_prefix(".").and_then(|n| n.strip_suffix(".durable-transfer-state"))
            else {
                continue;
            };
            if !super::transfer::is_plain_id(agent_id) {
                continue;
            }
            let _state_lock = super::transfer::harness_state_lock();
            self.recover_durable_marker(root, &entry.path(), agent_id);
        }
        if let Ok(entries) = std::fs::read_dir(root) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if !name.starts_with(".") || !name.ends_with(".replacement-state.json") {
                    continue;
                }
                if let Ok(raw) = std::fs::read(entry.path())
                    && let Ok(value) = serde_json::from_slice::<Value>(&raw)
                {
                    let agent = value.get("agentId").and_then(Value::as_str).unwrap_or("");
                    let outer = value.get("outerId").and_then(Value::as_str).unwrap_or("");
                    let phase = value.get("phase").and_then(Value::as_str).unwrap_or("");
                    if matches!(phase, "prepared" | "staged" | "committed")
                        && recovery_owner(root, agent, outer)
                    {
                        let _ = crate::home_fs::remove_file(entry.path());
                    }
                }
            }
        }
    }

    /// Recover one durable session's transfer marker (`.{agent_id}.durable-transfer-state` at
    /// `path`): the chat it stood for comes back as it was before the transfer, or keeps what a
    /// committed one installed, and the marker goes.
    pub(in crate::hub) fn recover_durable_marker(&self, root: &Path, path: &Path, agent_id: &str) {
        let Ok(marker) = std::fs::read(path) else { return };
        let Ok(value) = serde_json::from_slice::<Value>(&marker) else { return };
        sweep_pause(agent_id);
        let phase = value.get("phase").and_then(Value::as_str).unwrap_or("");
        if phase == "prepared" {
            let outer_id = value.get("outerId").and_then(Value::as_str).unwrap_or("");
            let replace_durable =
                value.get("replaceDurable").and_then(Value::as_bool).unwrap_or(false);
            let target = root.join(outer_id);
            let backup = root.join(format!(".{outer_id}.replacement-backup"));
            if target.join("session.json").exists() || backup.join("session.json").exists() {
                if value.get("agentId").and_then(Value::as_str) != Some(agent_id)
                    || !recovery_owner(root, agent_id, outer_id)
                {
                    return;
                }
                if !replace_durable {
                    let _ = crate::home_fs::remove_dir_all(target);
                }
            }
            let _ = crate::home_fs::remove_file(path);
            return;
        }
        if phase != "staged" && phase != "committed" {
            return;
        }
        let filename = value.get("piFilename").and_then(Value::as_str).unwrap_or("");
        let outer_id = value.get("outerId").and_then(Value::as_str).unwrap_or("");
        let replace_durable = value.get("replaceDurable").and_then(Value::as_bool).unwrap_or(false);
        if value.get("agentId").and_then(Value::as_str) != Some(agent_id)
            || !recovery_owner(root, agent_id, outer_id)
        {
            return;
        }
        if !filename.is_empty()
            && (Path::new(filename).components().count() != 1 || !filename.ends_with(".jsonl"))
        {
            return;
        }
        let Some(had_journal) = value.get("hadJournal").and_then(Value::as_bool) else {
            return;
        };
        let Some(had_pi) = value.get("hadPi").and_then(Value::as_bool) else { return };
        let Some(dir_was_present) = value.get("journalDirWasPresent").and_then(Value::as_bool)
        else {
            return;
        };
        let landed = if let (Some(transfer_id), true) = (
            value.get("transferId").and_then(Value::as_str),
            super::transfer::is_plain_id(outer_id),
        ) {
            let mut landed = false;
            let _ =
                self.store.scan_kinds(outer_id, &["transferred_in"], &mut |event: EventRecord| {
                    landed |= event.kind == "transferred_in"
                        && event.msg.get("transferId").and_then(Value::as_str) == Some(transfer_id);
                    !landed
                });
            landed
        } else {
            false
        };
        let outer_committed = phase == "committed"
            || landed
            || std::fs::read(root.join(format!(".{outer_id}.replacement-state.json")))
                .ok()
                .and_then(|raw| serde_json::from_slice::<Value>(&raw).ok())
                .and_then(|v| {
                    v.get("phase").and_then(Value::as_str).map(|phase| phase == "committed")
                })
                .unwrap_or(false);
        let journal = root.join(agent_id).join("journal.ndjson");
        let journal_backup = root.join(agent_id).join("journal.ndjson.transfer-backup");
        let pi = root.join(filename);
        let pi_backup = root.join(format!("{filename}.transfer-backup"));
        if outer_committed {
            let _ = crate::home_fs::remove_file(&journal_backup);
            let _ = crate::home_fs::remove_file(&pi_backup);
        } else {
            if std::fs::symlink_metadata(&journal_backup).is_ok() {
                let _ = crate::home_fs::remove_file(&journal);
                let _ = crate::home_fs::rename(&journal_backup, &journal);
            } else if !had_journal {
                let _ = crate::home_fs::remove_file(&journal);
            }
            if std::fs::symlink_metadata(&pi_backup).is_ok() {
                let _ = crate::home_fs::remove_file(&pi);
                let _ = crate::home_fs::rename(&pi_backup, &pi);
            } else if !had_pi {
                let _ = crate::home_fs::remove_file(&pi);
            }
        }
        let _ = crate::home_fs::remove_file(root.join(agent_id).join("journal.ndjson.importing"));
        let _ = crate::home_fs::remove_file(root.join(format!("{filename}.importing")));
        if !dir_was_present {
            let _ = crate::home_fs::remove_dir(root.join(agent_id));
        }
        if !replace_durable && !outer_committed && super::transfer::is_plain_id(outer_id) {
            let _ = crate::home_fs::remove_dir_all(root.join(outer_id));
        }
        let _ = crate::home_fs::remove_file(path);
    }
}
