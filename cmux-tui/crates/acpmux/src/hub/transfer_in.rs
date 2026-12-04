//! Part of `Hub`; see `hub/mod.rs`. Taking a chat moved from another daemon
//! (`acpmux.transfer.v1`; the source side and the whole flow are in `transfer_out.rs`):
//!
//! - `_acpmux/transfer_receive {manifest}`: the source's `transfer_begin` answer. Refused when a
//!   chat with its id is here already, or its agent is not configured here. Answers `{receiveId}`.
//! - `_acpmux/transfer_preflight {manifest}`: the same question with nothing begun, for a dry
//!   run and for a move before it freezes the chat. Answers `{takes: true}` or that refusal.
//! - `_acpmux/transfer_write {receiveId, path, offset, data}`: one page (base64), in order.
//! - `_acpmux/transfer_finish {receiveId, cwd?, sameFolder?, name?, from?}`: the chat is imported
//!   (its history, draft and agent store), in `cwd` when its folder has another path here, and its
//!   queue runs here at once, held prompts still held. `sameFolder`: the move made `cwd` the
//!   chat's own folder, so its namespace manifest rebinds to it. Answers the session summary.
//! - `_acpmux/transfer_forget {transferId, sessionId}`: the source's question about a move whose
//!   client went away (`transfer_watch.rs`): any receive of the move is dropped and a later
//!   one refused (`transfers/forgot-<transferId>`, swept like the rest), so a late
//!   `transfer_finish` or `transfer_receive` fails, and the answer `{landed}` says whether the
//!   chat came here.
//!
//! A receive of a pre-copied move names its staged prefix (`transfer_receive {manifest,
//! stageId}`, `transfer_precopy.rs`), which its finish imports first.
//!
//! A receive with a `guard` (`transfer_guard.rs`) keeps it for its write and finish calls, and
//! answers `guarded: true`.

use super::transfer_guard::{Guard, bundle_path_kind};
use super::transfer_out::transfer_precopy::names_prefix;
use super::transfer_out::{
    DURABLE_TRANSFER_SCHEMA, MAX_FILES, MAX_PAGE, TRANSFER_SCHEMA, inside, parse_epoch,
    reject_stale_epoch, require_epoch, transfers_dir,
};
use super::*;
use cmux_json::JsonSet as _;

/// What a start here would lack of the env a move asks about (RFD 0181 B7).
#[path = "transfer_env_ask.rs"]
mod env_ask;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_harness_family_tests.rs"]
mod harness_family_tests;
/// A chat new here stays marked until its receipt; a start removes one whose move was cut.
#[path = "transfer_move_in.rs"]
mod move_in;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_move_in_tests.rs"]
mod move_in_tests;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_retired_backup_tests.rs"]
mod retired_backup_tests;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_unmarked_backup_tests.rs"]
mod unmarked_backup_tests;

/// Held by a receive, a finish and a forget, so a forget either sees the move landed or drops its
/// receive before the finish reads it, and no receive of it starts after.
static RECEIVES: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

const RETIRED_BACKUP_TAG: &str = ".replacement-retired-";

/// A committed move's old store, renamed aside to be deleted (`retire_committed_backup`).
fn is_retired_backup(name: &str) -> bool {
    name.starts_with('.') && name.contains(RETIRED_BACKUP_TAG)
}

/// Drop a committed move's old store (`.{id}.replacement-backup`) without holding the move's
/// freeze for the delete: deleting a whole chat store was most of `finish.finalize` (117 ms
/// p95 in the super-highway ring). One rename moves it aside under a unique name, so the next
/// move of the chat finds its backup path free, its state file goes, and the delete runs in
/// the background. A daemon stopped before that delete ends sweeps the rest at its next start
/// (`recover_staged_replacements`). When the rename fails, the delete runs here as before.
fn retire_committed_backup(backup: &Path) {
    let state = backup.with_extension("replacement-state.json");
    let name = backup.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let retired = backup
        .with_file_name(format!("{name}{RETIRED_BACKUP_TAG}{}", uuid::Uuid::now_v7().simple()));
    if std::fs::rename(backup, &retired).is_err() {
        let _ = std::fs::remove_dir_all(backup);
        let _ = std::fs::remove_file(state);
        return;
    }
    let _ = std::fs::remove_file(state);
    let delete = move || {
        let _ = crate::home_fs::remove_dir_all(&retired);
    };
    match tokio::runtime::Handle::try_current() {
        Ok(runtime) => drop(runtime.spawn_blocking(delete)),
        Err(_) => delete(),
    }
}

/// How long a finish waits for its receipt's journal sync (`Hub::receipt_durable`) before it fails
/// the move, which the source then keeps: as long as a seq's sync waits (`sync_log_through`).
const RECEIPT_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// A failed finish's old store back in place of what the import left. Only while the store set
/// aside is still there: the import's own failure may have swept it back already
/// (`recover_staged_replacements`), and that store is the one at `source_store` then.
fn put_back(source_store: &Path, backup: &Path) {
    if std::fs::symlink_metadata(backup).is_ok() {
        let _ = std::fs::remove_dir_all(source_store);
        let _ = std::fs::rename(backup, source_store);
    }
}

/// The agent id an old store set aside at `backup` names in its own `session.json`.
fn backup_agent(backup: &Path) -> Option<String> {
    let raw = std::fs::read(backup.join("session.json")).ok()?;
    serde_json::from_slice::<SessionMeta>(&raw).ok()?.agent_session_id
}

fn recovery_owner(root: &Path, agent_id: &str, outer_id: &str) -> bool {
    if !super::transfer::is_plain_id(agent_id) || !super::transfer::is_plain_id(outer_id) {
        return false;
    }
    for candidate in [root.join(outer_id), root.join(format!(".{outer_id}.replacement-backup"))] {
        let path = candidate.join("session.json");
        let Ok(raw) = std::fs::read(path) else { continue };
        let Ok(meta) = serde_json::from_slice::<SessionMeta>(&raw) else { continue };
        return meta.id == outer_id
            && meta.harness == "cmux-harness"
            && meta.agent_session_id.as_deref() == Some(agent_id);
    }
    false
}

/// A test's hook: given the agent id of the marker the sweep read.
#[cfg(test)]
type PauseFn = Box<dyn FnMut(&str)>;
/// Each agent id a hook was reached for.
#[cfg(test)]
type Reached = std::rc::Rc<std::cell::RefCell<Vec<String>>>;

#[cfg(test)]
thread_local! {
    /// A test's hook right after a sweep read a durable marker, to run another writer there.
    ///
    /// One per test thread, not per process: the harness runs tests on parallel threads, and a
    /// process-wide hook let one test's hook replace or clear another's before its sweep ran,
    /// so the race it forced never happened. A sweep on another thread never sees it, which a
    /// test catches through [`SweepPause::reached`].
    static SWEEP_PAUSE: std::cell::RefCell<Option<(PauseFn, Reached)>> =
        const { std::cell::RefCell::new(None) };
}

/// The hook [`on_sweep_pause`] put on this thread; dropping it takes it off.
#[cfg(test)]
pub(super) struct SweepPause {
    reached: Reached,
}

#[cfg(test)]
impl SweepPause {
    /// Each agent id the hook was reached for, in order.
    pub(super) fn reached(&self) -> Vec<String> {
        self.reached.borrow().clone()
    }
}

#[cfg(test)]
impl Drop for SweepPause {
    fn drop(&mut self) {
        SWEEP_PAUSE.with(|slot| slot.borrow_mut().take());
    }
}

/// Runs `hook` right after every sweep on this thread reads a durable marker, until the
/// returned guard drops.
#[cfg(test)]
pub(super) fn on_sweep_pause(hook: impl FnMut(&str) + 'static) -> SweepPause {
    let reached = Reached::default();
    SWEEP_PAUSE.with(|slot| {
        let mut slot = slot.borrow_mut();
        assert!(slot.is_none(), "a sweep pause hook is already on this thread");
        *slot = Some((Box::new(hook), std::rc::Rc::clone(&reached)));
    });
    SweepPause { reached }
}

fn sweep_pause(_agent_id: &str) {
    #[cfg(test)]
    {
        // Out of the slot while it runs, so the hook may itself run a sweep.
        let Some((mut hook, reached)) = SWEEP_PAUSE.with(|slot| slot.borrow_mut().take()) else {
            return;
        };
        reached.borrow_mut().push(_agent_id.to_owned());
        hook(_agent_id);
        SWEEP_PAUSE.with(|slot| {
            let mut slot = slot.borrow_mut();
            if slot.is_none() {
                *slot = Some((hook, reached));
            }
        });
    }
}

fn transfer_error(what: &str, message: impl std::fmt::Display) -> RpcError {
    RpcError::new(-32000, format!("transfer.{what}: {message}"))
}

/// Where `transfer_forget` marks a move this daemon must not take.
fn forgotten(transfer_id: &str) -> Option<PathBuf> {
    super::transfer::is_plain_id(transfer_id)
        .then(|| transfers_dir().join(format!("forgot-{transfer_id}")))
}

/// A receive's directory: its manifest, and the bundle as it arrives.
fn receive_dir(receive_id: &str) -> Result<PathBuf, RpcError> {
    let dir = inside(&transfers_dir(), &format!("in-{receive_id}"))?;
    if !dir.is_dir() {
        return Err(RpcError::not_found(format!("transfer.unknown: no receive {receive_id:?}")));
    }
    Ok(dir)
}

/// The manifest a receive began with, and each file's declared size.
fn receive_manifest(dir: &Path) -> Result<(Value, Vec<(String, u64)>), RpcError> {
    let text = std::fs::read_to_string(dir.join("manifest.json"))
        .map_err(|e| transfer_error("unknown", e))?;
    let manifest: Value = serde_json::from_str(&text).map_err(|e| transfer_error("unknown", e))?;
    let files = manifest["files"]
        .as_array()
        .map(|files| {
            files
                .iter()
                .filter_map(|f| Some((f["path"].as_str()?.to_owned(), f["size"].as_u64()?)))
                .collect()
        })
        .unwrap_or_default();
    Ok((manifest, files))
}

fn manifest_epoch(manifest: &Value) -> Result<Option<u64>, RpcError> {
    parse_epoch(manifest.get("epoch"))
}

impl Hub {
    /// A chat that moved from here to another daemon: closed, its move committed (also before a
    /// restart, which does not rebuild a closed chat's state).
    pub(super) fn moved_away(&self, session: &Session) -> bool {
        if session.status() != SessionStatus::Closed {
            return false;
        }
        if session.read_meta(|m| m.moved_to.clone()).is_some() {
            return true;
        }
        // A move only begun is not: a stopped chat is closed for its whole move.
        if session.moving().is_some() {
            return false;
        }
        // A move committed before `moved_to` was recorded: its log says so.
        let mut moved = false;
        // Its `transferred` records, from the kind index (a whole log's parse was minutes of a
        // big chat's move, cmux#54461), off the runtime's workers (`qos::off_worker`).
        let _ = crate::qos::off_worker(|| {
            self.store.scan_kinds(&session.id, &["transferred"], &mut |e: EventRecord| {
                // The daemon's own records only: an agent's update may carry any kind.
                moved |= e.dir == "mux" && e.kind == "transferred";
                !moved
            })
        });
        moved
    }

    /// Recover an outer session store staged for a replacement before a daemon crash.
    pub(super) fn recover_staged_replacements(&self) {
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
    pub(super) fn recover_durable_marker(&self, root: &Path, path: &Path, agent_id: &str) {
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

    /// Fence the outgoing instance before staging the incoming durable store. Keep
    /// this boundary shared by transfer_finish and its admission-race regression.
    pub(super) async fn retire_transfer_instance(
        &self,
        old: &Arc<Session>,
    ) -> Result<(), RpcError> {
        // Retry tasks hold the same lock across their replaced check and append.
        self.seal_retry_replacement(old);
        // Drain an earlier retention commit before replacing the journal.
        drop(old.append_lock.lock().unwrap_or_else(|e| e.into_inner()));
        let why =
            crate::close_why::CloseWhy::by("daemon", "replaced by an import of the same chat")
                .outcome("moved");
        self.kill_why(old, false, why).await
    }

    /// `_acpmux/transfer_preflight {manifest, guard?}`: whether this daemon would take the chat
    /// the manifest describes, asked before the source freezes or copies anything. The manifest
    /// is what the source knows by then (`schema`, `sessionId`, `session.harness`, and `epoch`,
    /// `approvedWaiting`, `files`, and the recorded `env` names with its `preset` when it has
    /// them); the answer is `transfer_receive`'s own ([`Self::receive_admission`]):
    /// `{takes: true}` with `envLacking`, the names a start here would lack
    /// (`transfer_env_ask.rs`), or the refusal the receive would give, code and text. Nothing is
    /// written and no receive begins.
    pub(super) async fn transfer_preflight(&self, params: &Value) -> Result<Value, RpcError> {
        let manifest = params.get("manifest").cloned().unwrap_or(Value::Null);
        manifest_epoch(&manifest)?;
        let guard = match params.get("guard") {
            Some(g) => Some(Guard::parse(g).await?),
            None => None,
        };
        let lands =
            self.receive_admission(&manifest, guard.as_ref(), as_harness_of(params), true).await?;
        let as_harness = lands.as_deref();
        let mut answer = json!({"takes": true, "sessionId": manifest.get("sessionId")});
        // The chat's harness is not here by name: it lands on this machine's harness for the
        // same agent (`received_harness`), said before the source freezes anything.
        if let Some(name) = as_harness {
            answer.set("landsOn", json!(name));
        }
        // The recorded env a start here would lack, said before the source freezes anything
        // (`transfer_env_ask.rs`): a statement, never a refusal.
        let lacking = self.env_lacking_here(&manifest, as_harness).await;
        if !lacking.is_empty() {
            answer.set("envLacking", json!(lacking));
        }
        Ok(answer)
    }

    /// Every refusal this daemon can give a chat from its manifest alone, before one byte of the
    /// bundle: the one check behind `transfer_receive` and `transfer_preflight`, so a dry run
    /// and the move it previews hear the same answer. `preflight`: the source has not begun the
    /// move, so a manifest without an epoch has none yet and is not judged stale. Answers the
    /// harness here the chat lands on when it is not its own name's (`received_harness`).
    async fn receive_admission(
        &self,
        manifest: &Value,
        guard: Option<&Guard>,
        as_harness: Option<&str>,
        preflight: bool,
    ) -> Result<Option<String>, RpcError> {
        let incoming_epoch = manifest_epoch(manifest)?;
        let incoming_floor = incoming_epoch.unwrap_or(0);
        let schema = manifest["schema"].as_str().unwrap_or("");
        if schema != TRANSFER_SCHEMA && schema != DURABLE_TRANSFER_SCHEMA {
            return Err(transfer_error(
                "schema",
                format!("this daemon takes {TRANSFER_SCHEMA} or {DURABLE_TRANSFER_SCHEMA}"),
            ));
        }
        // Prompts the owner approved that still wait for their place (`transfer_out.rs`): taken
        // only by a daemon that runs them under the approved rules (`queue_approve.rs`).
        if let Some(ids) = manifest
            .get("approvedWaiting")
            .filter(|ids| ids.as_array().is_some_and(|a| !a.is_empty()))
            && !self.understands_queue_approval()
        {
            let why = "this daemon does not understand queue approval";
            return Err(super::approved_prompts_error(ids.clone(), why));
        }
        let id = manifest["sessionId"].as_str().unwrap_or("");
        if !super::transfer::is_plain_id(id) {
            return Err(RpcError::invalid_params(format!("transfer: bad session id {id:?}")));
        }
        // A chat that moved away from here may come back (`finish` replaces its closed copy).
        let here = self.session_get(id);
        if let Some(existing) = here.as_ref() {
            if !existing.ownership_epoch_is_valid() {
                return Err(transfer_error("epoch_unreadable", "ownership history is unreadable"));
            }
            // A delayed bundle for an older owner must not replace a newer moved copy.
            self.restore_ownership_epoch(existing)
                .map_err(|e| transfer_error("store", format!("ownership epoch unreadable: {e}")))?;
            let judged = if preflight {
                incoming_epoch.is_some()
            } else {
                incoming_floor != 0 || schema != TRANSFER_SCHEMA
            };
            if judged {
                reject_stale_epoch(existing.ownership_epoch(), incoming_floor)?;
            }
        }
        if here.is_some_and(|s| !self.moved_away(&s)) {
            return Err(transfer_error("exists", format!("chat {id} is here already")));
        }
        let harness = manifest["session"]["harness"].as_str().unwrap_or("");
        if harness == "cmux-harness" && schema != DURABLE_TRANSFER_SCHEMA {
            return Err(transfer_error(
                "schema",
                "cmux-harness durable transfers require acpmux.transfer.v2",
            ));
        }
        // `--as`: the chat lands on this machine's own harness for the same agent.
        let family = manifest["harnessFamily"].as_str();
        let agent = manifest["harnessAgent"].as_str();
        let lands = {
            let cfg = self.config.read().await;
            // A dry run's manifest comes from the chat's info, which does not say the agent its
            // harness runs: with `--as` and neither side knowing it, only the name is checked
            // here, and `transfer_receive` checks the agent with the real manifest.
            let unknown = preflight && family.is_none() && cfg.family(harness).is_none();
            match as_harness.filter(|_| unknown) {
                Some(name) if cfg.family(name).is_some() => Some(name.to_owned()),
                _ => received_harness(&cfg, harness, as_harness, family, agent)?,
            }
        };
        let files = manifest["files"].as_array().cloned().unwrap_or_default();
        for f in &files {
            inside(Path::new("/"), f["path"].as_str().unwrap_or(""))?;
            if f["size"].as_u64().is_none() {
                return Err(RpcError::invalid_params("transfer: file size must be a u64"));
            }
        }
        if files.len() > MAX_FILES {
            return Err(transfer_error("size", format!("{} files", files.len())));
        }
        if let Some(g) = guard {
            self.guarded_receive_check(g, manifest).await?;
        }
        Ok(lands)
    }

    pub(super) async fn transfer_receive(&self, params: &Value) -> Result<Value, RpcError> {
        self.receive_guarded(params, None).await
    }

    /// `transfer_receive`, and for `pulled` (a hub move between the same person's daemons, built
    /// only by `hub/transfer_pull.rs` from this daemon's own config, never from a request) that
    /// guard, a peer one that keeps the chat's own origin (`Guard::owner`).
    pub(super) async fn receive_guarded(
        &self,
        params: &Value,
        pulled: Option<Guard>,
    ) -> Result<Value, RpcError> {
        let manifest = params.get("manifest").cloned().unwrap_or(Value::Null);
        manifest_epoch(&manifest)?;
        let guard = match (pulled, params.get("guard")) {
            (Some(g), _) => Some(g),
            (None, Some(g)) => Some(Guard::parse(g).await?),
            (None, None) => None,
        };
        let lands =
            self.receive_admission(&manifest, guard.as_ref(), as_harness_of(params), false).await?;
        let as_harness = lands.as_deref();
        let id = manifest["sessionId"].as_str().unwrap_or("");
        // A delta bundle comes with the prefix staged for it (`transfer_precopy.rs`), never alone.
        let stage_id = params.get("stageId").and_then(Value::as_str);
        if names_prefix(&manifest) != stage_id.is_some() {
            return Err(transfer_error(
                "unstaged",
                "a manifest with a prefix needs its stageId, and only it does",
            ));
        }
        let _receives = RECEIVES.lock().await;
        let transfer_id = manifest["transferId"].as_str().unwrap_or("");
        let Some(mark) = forgotten(transfer_id) else {
            return Err(RpcError::invalid_params(format!("transfer: bad move id {transfer_id:?}")));
        };
        if mark.exists() {
            return Err(transfer_error("forgotten", format!("move {transfer_id} was given up")));
        }
        self.sweep();
        let receive_id = uuid::Uuid::now_v7().to_string();
        let dir = transfers_dir().join(format!("in-{receive_id}"));
        let made = crate::home_fs::create_dirs(dir.join("bundle")).and_then(|()| {
            // The guard first: a receive with a manifest and no guard file is an unguarded one.
            if let Some(g) = &guard {
                g.store(&dir)?;
            }
            // `transfer_finish` lands it on the `--as` harness.
            let mut stored = manifest.clone();
            if let Some(name) = as_harness {
                stored.set("asHarness", json!(name));
            }
            crate::home_fs::write(dir.join("manifest.json"), serde_json::to_vec(&stored)?)
        });
        made.map_err(|e| RpcError::internal(format!("transfer: {e}")))?;
        let mut have = Vec::new();
        let control = guard.as_ref().map(|g| g.control);
        match stage_id.map(|stage| self.take_stage(stage, &manifest, &dir, control)) {
            Some(Err(e)) => {
                let _ = crate::home_fs::remove_dir_all(&dir);
                return Err(e);
            }
            Some(Ok(seeded)) => have = seeded,
            None => {}
        }
        super::transfer_watch::note_activity(&dir, None);
        let mut answer = json!({"receiveId": receive_id, "sessionId": id});
        // What the stage's native files already hold, for the client to page only the rest
        // (`transfer_live.rs`).
        if !have.is_empty() {
            answer.set("have", json!(have));
        }
        if guard.is_some() {
            answer.set("guarded", json!(true));
        }
        Ok(answer)
    }

    /// Appends one page to a bundle file; pages come in order, each at the size written so far.
    pub(super) fn transfer_write(&self, params: &Value) -> Result<Value, RpcError> {
        let text = |k: &str| params.get(k).and_then(Value::as_str).unwrap_or("");
        let dir = receive_dir(text("receiveId"))?;
        let (manifest, files) = receive_manifest(&dir)?;
        require_epoch(manifest_epoch(&manifest)?.unwrap_or(0), parse_epoch(params.get("epoch"))?)?;
        let path = text("path");
        let Some(&(_, size)) = files.iter().find(|(p, _)| p == path) else {
            return Err(transfer_error("path", format!("{path:?} is not in the manifest")));
        };
        if Guard::stored(&dir)?.is_some() && bundle_path_kind(path).is_none() {
            return Err(transfer_error(
                "path",
                format!("{path:?} is not a file a guarded move takes"),
            ));
        }
        // Compressed by a client for a slow link (`transfer_live.rs`).
        let data = super::transfer_out::transfer_live::page_bytes(params)?;
        let file = inside(&dir.join("bundle"), path)?;
        let mut have = std::fs::metadata(&file).map_or(0, |m| m.len());
        let offset = params.get("offset").and_then(Value::as_u64).unwrap_or(0);
        // A resumed stage whose bytes the source's new prepare does not hold as they are is
        // written again from where they part (`transfer_live.rs`); a move's bundle never is.
        let staging = manifest.get("schema").and_then(Value::as_str)
            == Some(super::transfer_out::transfer_precopy::PREFIX_SCHEMA);
        if offset < have && (staging || super::transfer_out::transfer_live::seeded(&dir, path)) {
            super::transfer_out::transfer_live::truncate_stage_file(&dir, path, offset)?;
            have = offset;
        }
        if offset != have {
            let e = transfer_error("offset", format!("{path:?} has {have} bytes, not {offset}"));
            return Err(e.with_data(json!({"size": have})));
        }
        if data.len() as u64 > MAX_PAGE
            || size.checked_sub(have).is_none_or(|left| data.len() as u64 > left)
        {
            return Err(transfer_error("size", format!("{path:?} is {size} bytes")));
        }
        use std::io::Write;
        let wrote = crate::home_fs::create_dirs(file.parent().unwrap_or(&dir)).and_then(|()| {
            crate::home_fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&file)?
                .write_all(&data)
        });
        wrote.map_err(|e| RpcError::internal(format!("transfer: {e}")))?;
        // Kept from the sweep while pages come (`transfer_out.rs` `sweep_transfers`).
        let _ = crate::home_fs::write(dir.join("alive"), offset.to_string());
        Ok(json!({"next": have + data.len() as u64}))
    }

    /// The received chat's metadata `meta` (the bundle's `session.json`) put on this machine's
    /// harness `name`, which runs the same agent (`received_harness`): its launch is this one's,
    /// its conversation and modes stay. Moving back `--as` the old name restores it.
    async fn land_on_harness(
        &self,
        bundle: &Path,
        meta: &mut SessionMeta,
        name: &str,
    ) -> Result<(), RpcError> {
        let profile = self.config.read().await.harnesses.get(name).cloned();
        let Some(profile) = profile else {
            let e = transfer_error("harness", format!("agent {name:?} is not configured here"));
            return Err(e.with_data(json!({"harness": name})));
        };
        meta.harness = name.to_owned();
        meta.harness_argv = profile.argv.clone();
        meta.family = Some(crate::config::derive_family(name, &profile));
        // The source machine's launch and preset name nothing here.
        meta.spawn_argv = None;
        meta.launch_digest = None;
        meta.preset = None;
        let path = bundle.join("session.json");
        let wrote = serde_json::to_vec_pretty(&*meta)
            .map_err(anyhow::Error::from)
            .and_then(|raw| Ok(crate::home_fs::write(&path, raw)?));
        wrote.map_err(|e| RpcError::internal(format!("transfer: {e}")))
    }

    /// The finish's `transferred_in` receipt, and the import before it, durable before the finish
    /// answers: the source withdraws its copy once it does. A journaled store's lines are durable
    /// once their records are (a replay writes a lost log line again), and a new chat's folder once
    /// its entry in `sessions/` is synced: the outbound gate's durable watch passes both, at the
    /// journal's next group sync, which this asks for at once. Not `flush_session`, whose syncs of
    /// the log, its folders and `session.json`, the log's under the store's writer lock, were the
    /// finish's longest step under the freeze on a busy disk (super-highway 2026-11-29 07:41Z
    /// window: receipt p95 530 ms of a 1744 ms freeze). A store that journals nothing flushes.
    async fn receipt_durable(&self, id: &str) -> anyhow::Result<()> {
        let (Some(durability), Some(lsn)) = (self.store.durability(), self.store.appended_lsn())
        else {
            return self.store.flush_session(id);
        };
        (durability.ask)(lsn);
        let mut durable = durability.durable;
        match tokio::time::timeout(RECEIPT_WAIT, durable.wait_for(|at| *at >= lsn)).await {
            Ok(Ok(_)) => Ok(()),
            Ok(Err(_)) => anyhow::bail!("the event journal's writer ended"),
            Err(_) => anyhow::bail!("the event journal did not sync within {RECEIPT_WAIT:?}"),
        }
    }

    /// Imports the received chat and runs its queue here.
    pub(super) async fn transfer_finish(
        self: &Arc<Self>,
        params: &Value,
    ) -> Result<Value, RpcError> {
        let text = |k: &str| params.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
        // The owner's login for the chat's agent (`agent_credentials.rs`), which a new Cloud
        // machine has none of: held on the chat before its queue runs, so the turn the move
        // continues starts signed in. Never recorded; a bad one fails the finish before anything.
        let credential = crate::agent_credentials::requested(Some(params))?;
        // Env values the target said it lacks, offered by the person moving the chat (RFD 0181
        // B7 step 9): its chat secrets here (`chat_secrets.rs`), in memory only, never recorded.
        let on = crate::chat_secrets::move_offers_on();
        let offered = crate::chat_secrets::Offered::from_finish(on, params)
            .map_err(|refused| transfer_error("secrets", refused))?;
        let mut steps = super::transfer_out::transfer_live::MoveSteps::new("finish");
        let _receives = RECEIVES.lock().await;
        steps.step("lock");
        let dir = receive_dir(text("receiveId").unwrap_or(""))?;
        let (manifest, files) = receive_manifest(&dir)?;
        // Only names a start here lacks, by the finish's `envAsk` (step 10,
        // `transfer_secrets.rs`): a name this daemon does not lack, or no `envAsk`, is not set.
        let offered = self.offers_lacking(offered, params, &manifest).await;
        let secrets_set: Vec<String> = offered.names().map(str::to_owned).collect();
        let incoming_epoch = manifest_epoch(&manifest)?;
        let incoming_floor = incoming_epoch.unwrap_or(0);
        require_epoch(incoming_floor, parse_epoch(params.get("epoch"))?)?;
        let guard = Guard::stored(&dir)?;
        let staged = Self::staged_prefix(&dir, &manifest)?;
        let bundle = dir.join("bundle");
        for (path, size) in &files {
            let have = std::fs::metadata(inside(&bundle, path)?).map_or(0, |m| m.len());
            if have != *size {
                return Err(transfer_error("incomplete", format!("{path:?}: {have} of {size}")));
            }
        }
        steps.step("check");
        let from = params.get("from").cloned().unwrap_or(Value::Null);
        // Back where it once moved from: its closed copy gives way (below). Bind the
        // bundle's outer identity, harness, and ACP identity before any source is killed.
        let id = manifest["sessionId"].as_str().unwrap_or("");
        let bundle_meta: SessionMeta = serde_json::from_slice(
            &std::fs::read(bundle.join("session.json"))
                .map_err(|e| transfer_error("schema", format!("read session metadata: {e}")))?,
        )
        .map_err(|e| transfer_error("schema", format!("invalid session metadata: {e}")))?;
        if bundle_meta.id != id
            || manifest["session"]["harness"].as_str() != Some(bundle_meta.harness.as_str())
            || (bundle_meta.harness == "cmux-harness"
                && manifest["session"]["agentSessionId"].as_str()
                    != bundle_meta.agent_session_id.as_deref())
        {
            return Err(transfer_error(
                "schema",
                "bundle identity does not match transfer manifest",
            ));
        }
        let mut bundle_meta = bundle_meta;
        if let Some(name) = manifest["asHarness"].as_str().filter(|n| *n != bundle_meta.harness) {
            self.land_on_harness(&bundle, &mut bundle_meta, name).await?;
        }
        // After the harness is settled: the login must serve the agent the chat lands on.
        if let Some(credential) = &credential {
            self.credential_serves(&bundle_meta.harness, credential).await?;
        }
        // Set before the import, so the start the move continues has them; dropped again on
        // any refusal below.
        let planted = offered.plant(id).map_err(|refused| transfer_error("secrets", refused))?;
        let old = self.session_get(id);
        let old = old.filter(|s| self.moved_away(s));
        steps.step("moved_away");
        if let Some(existing) = old.as_ref() {
            if !existing.ownership_epoch_is_valid() {
                return Err(transfer_error("epoch_unreadable", "ownership history is unreadable"));
            }
            self.restore_ownership_epoch(existing)
                .map_err(|e| transfer_error("store", format!("ownership epoch unreadable: {e}")))?;
            if incoming_floor != 0 || manifest["schema"].as_str() != Some(TRANSFER_SCHEMA) {
                reject_stale_epoch(existing.ownership_epoch(), incoming_floor)?;
            }
        }
        // Only cmux-harness binds durable state (its journal) to the agent session id. Another
        // harness that cannot load its session starts a new one on each machine it moves to
        // (an ACP agent without loadSession), so its id differs on the way back and the chat
        // is still this one: the outer id and the harness say so.
        let replacing_durable = old.as_ref().is_some_and(|existing| {
            let existing_meta = existing.meta();
            existing_meta.harness == bundle_meta.harness
                && (existing_meta.agent_session_id == bundle_meta.agent_session_id
                    || bundle_meta.harness != "cmux-harness")
        });
        if old.is_some() && !replacing_durable {
            return Err(transfer_error(
                "exists",
                "closed session identity does not match transfer bundle",
            ));
        }
        // From here until the folder that came in is in place, no fork references the chat, and
        // the forks that do hold its history: the incoming folder may hold it compacted elsewhere
        // (review of #37020).
        let _fence = if replacing_durable {
            Some(
                crate::store::fence_history(self.store.as_ref(), id)
                    .map_err(|e| transfer_error("store", format!("chat {id}: {e}")))?,
            )
        } else {
            None
        };
        steps.step("fence");
        let mut replace_native = false;
        if let Some(g) = &guard {
            let replaceable =
                old.as_ref().and_then(|o| o.read_meta(|m| m.agent_session_id.clone()));
            let (meta, replace) =
                self.guard_session(&bundle, g, text("cwd"), &from, replaceable.as_deref()).await?;
            replace_native = replace;
            steps.step("guard");
            // The chat it imports is the one the receive was refused or allowed for.
            if Some(meta.id.as_str()) != manifest["sessionId"].as_str() {
                return Err(transfer_error("schema", "session.json names another chat"));
            }
        }
        // Its folder may have another path here (a remote machine's checkout). Its namespace
        // manifest rebinds to it only when the move's folder plan says it is the chat's own
        // folder (`sameFolder`, `cli/session_move_plan.rs` `same_folder`); a guarded receive's
        // only for the person's own move. Any other keeps the old folder, which a start here
        // reads as no record, so it records anew (`session_manifest.rs`).
        let same_folder = params.get("sameFolder") == Some(&Value::Bool(true))
            && guard.as_ref().is_none_or(|g| g.owner);
        // One read and one write of session.json for every edit here: each write is a
        // durable replace (a sync), and two of them sat in the freeze.
        {
            let path = bundle.join("session.json");
            let edited = std::fs::read(&path).map_err(anyhow::Error::from).and_then(|raw| {
                let mut meta: Value = serde_json::from_slice(&raw)?;
                if guard.is_none() || same_folder {
                    // A guarded receive set its folder already (`guard_session`).
                    if guard.is_none()
                        && let Some(cwd) = text("cwd")
                    {
                        meta.set("cwd", json!(cwd));
                    }
                    if same_folder && let Some(cwd) = meta["cwd"].as_str().map(str::to_owned) {
                        crate::session_manifest::rebind(&mut meta, &cwd);
                    }
                }
                // Its agent memory follows it (`memory_follow.rs`): after the guard, which
                // clears the env a bundle brings, the move's own answer says whether the chat
                // had memory.
                crate::memory_follow::apply_to_meta(&mut meta, &manifest);
                Ok(crate::home_fs::write(&path, serde_json::to_vec_pretty(&meta)?)?)
            });
            edited.map_err(|e| RpcError::internal(format!("transfer: {e}")))?;
        }
        steps.step("meta_edits");
        if let Some(old) = old.as_ref() {
            if let Some(g) = &guard
                && g.folder(&old.read_meta(|m| m.cwd.clone()).to_string_lossy()).await.is_none()
            {
                return Err(transfer_error(
                    "exists",
                    format!("chat {id} is here already, in a folder outside the move's roots"),
                ));
            }
            let cwd = text("cwd").map(PathBuf::from).or_else(|| {
                let raw = std::fs::read(bundle.join("session.json")).ok()?;
                let meta: Value = serde_json::from_slice(&raw).ok()?;
                meta["cwd"].as_str().map(PathBuf::from)
            });
            if !cwd.as_ref().is_some_and(|c| c.is_dir()) {
                let e = transfer_error("cwd", "the chat's folder is not here; pass cwd");
                return Err(e.with_data(json!({"reason": "cwd_missing", "cwd": cwd})));
            }
            self.retire_transfer_instance(old).await?;
            steps.step("retire");
        }
        let source_store = if replacing_durable {
            crate::store::folder_to_replace(self.store.as_ref(), id)
                .map_err(|e| transfer_error("store", format!("chat {id}: {e}")))?
        } else {
            None
        };
        let mut backup_marked: Option<tokio::task::JoinHandle<anyhow::Result<()>>> = None;
        let source_store_backup = if let Some(source_store) = source_store.as_ref() {
            let backup = source_store
                .parent()
                .map(|parent| parent.join(format!(".{id}.replacement-backup")))
                .ok_or_else(|| transfer_error("store", "source store has no parent"))?;
            if std::fs::symlink_metadata(source_store).is_ok() {
                if std::fs::symlink_metadata(&backup).is_ok() {
                    return Err(transfer_error("store", "source-store backup path is occupied"));
                }
                // The store steps aside first and its marker is written and synced beside the
                // import, joined before the receipt answers: its two syncs were the freeze's
                // `backup` step (super-highway ring 2026-11-29 12:10Z: p95 559 ms of 3181). A
                // stop before the marker lands finds the backup unmarked, which only a finish
                // that never answered leaves, and puts it back (`recover_staged_replacements`).
                std::fs::rename(source_store, &backup)
                    .map_err(|e| transfer_error("store", format!("stage source store: {e}")))?;
                let state = backup.with_extension("replacement-state.json");
                let marker = json!({"id": id, "agentId": bundle_meta.agent_session_id, "transferId": manifest["transferId"], "phase": "staged"});
                backup_marked = Some(tokio::task::spawn_blocking(move || {
                    super::transfer::write_json_atomic(&state, &marker)
                }));
                Some((source_store.clone(), backup))
            } else {
                None
            }
        } else {
            None
        };
        // A chat new here is not one until its `transferred_in` is durable: a stop before that
        // leaves the marker, and the next start removes the copy (`recover_unreceipted_moves`).
        let _move_in = (source_store_backup.is_none() && self.session_get(id).is_none())
            .then(|| self.mark_move_in(id, manifest.get("transferId").unwrap_or(&Value::Null)))
            .flatten();
        steps.step("backup");
        let transfer_id = manifest["transferId"].clone();
        let name = text("name").map(str::to_owned);
        let guarded = guard
            .as_ref()
            .map(|guard| super::transfer_guard::GuardedImport { guard, replace_native });
        let session = match self
            .import_into(
                &bundle,
                name,
                super::transfer::Live::Moved(credential),
                guarded,
                replacing_durable,
                true,
                staged.as_ref(),
            )
            .await
        {
            Ok(session) => {
                steps.step("import");
                session.restore_ownership_epoch(incoming_floor);
                let (_, appended) = self.append_at(
                    &session,
                    "mux",
                    "transferred_in",
                    json!({"transferId": transfer_id, "from": from, "epoch": incoming_floor}),
                    None,
                    None,
                );
                let stored = appended
                    && match self.receipt_durable(&session.id).await {
                        Ok(()) => true,
                        Err(error) => {
                            tracing::warn!(session = %session.id, "sync transferred_in receipt: {error:#}");
                            false
                        }
                    };
                let marked = match backup_marked.take() {
                    None => true,
                    Some(marking) => match marking.await {
                        Ok(Ok(())) => true,
                        Ok(Err(error)) => {
                            tracing::warn!(session = %session.id, "write replacement state: {error:#}");
                            false
                        }
                        Err(error) => {
                            tracing::warn!(session = %session.id, "write replacement state: {error}");
                            false
                        }
                    },
                };
                if !stored || !marked {
                    if source_store_backup.is_none() {
                        self.recover_staged_replacements();
                        let _ = self.kill(&session, true).await;
                    } else {
                        let _ = self.kill(&session, true).await;
                        if let Some((source_store, backup)) = source_store_backup.as_ref() {
                            put_back(source_store, backup);
                            let _ = std::fs::remove_file(
                                backup.with_extension("replacement-state.json"),
                            );
                        }
                        self.recover_staged_replacements();
                    }
                    return Err(transfer_error("store", "could not durably record transferred_in"));
                }
                steps.step("receipt");
                if guard.is_none() {
                    self.note_received(&session, &transfer_id, bundle_meta.last_seq);
                }
                // A prefix whose history follows the chat: awaited here (`transfer_history.rs`).
                self.note_history_pending(&session, &dir);
                // No synced `committed` marker before the old store retires just below: the
                // durable `transferred_in` of this `transferId` already reads as committed to
                // `recover_staged_replacements`, and the marker lived only until that rename (its
                // syncs were most of the freeze's `finalize` step, p95 328 ms in the same ring).
                if let Err(error) = self.finalize_harness_state(&session.meta()) {
                    if let Err(mark_error) = self.mark_harness_state_committed(&session.meta()) {
                        tracing::warn!(session = %session.id, "durable commit marker deferred: {mark_error:#}");
                    }
                    tracing::warn!(session = %session.id, "durable transfer finalization deferred: {error:#}");
                }
                if let Some((_, backup)) = source_store_backup.as_ref() {
                    retire_committed_backup(backup);
                }
                steps.step("finalize");
                session
            }
            Err(error) => {
                if let Some(marking) = backup_marked.take() {
                    // Its marker goes with the store's return below, not after it.
                    let _ = marking.await;
                }
                if let Some((source_store, backup)) = source_store_backup.as_ref() {
                    put_back(source_store, backup);
                    let _ = std::fs::remove_file(backup.with_extension("replacement-state.json"));
                }
                return Err(error);
            }
        };
        if let Some(g) = &guard {
            self.append(&session, "mux", "transfer_guarded", g.to_value());
        }
        // Its queue (back since the import) runs here now; the source withdraws it on commit.
        self.resume_queue_of(&session);
        steps.step("queues");
        let _ = crate::home_fs::remove_dir_all(&dir);
        steps.step("cleanup");
        let mut summary = self.session_summary(&session);
        steps.step("summary");
        let mut split = steps.split();
        if let Some(import) = super::transfer_out::transfer_live::take_import_steps(&session.id) {
            split.set("importSteps", import);
        }
        summary.set("finishSteps", split);
        if !secrets_set.is_empty() {
            summary.set(super::transfer_secrets::SET_FIELD, json!(secrets_set));
        }
        planted.keep();
        Ok(summary)
    }

    /// Drops every receive of move `transferId` and says whether its chat landed here.
    pub(super) async fn transfer_forget(&self, params: &Value) -> Result<Value, RpcError> {
        let text = |k: &str| params.get(k).and_then(Value::as_str).unwrap_or("");
        let (transfer_id, session_id) = (text("transferId"), text("sessionId"));
        if transfer_id.is_empty() {
            return Err(RpcError::invalid_params("transfer_forget: transferId is required"));
        }
        let Some(mark) = forgotten(transfer_id) else {
            return Err(RpcError::invalid_params("transfer_forget: bad transferId"));
        };
        let _receives = RECEIVES.lock().await;
        let made = crate::home_fs::create_dirs(&mark);
        made.map_err(|e| RpcError::internal(format!("transfer: {e}")))?;
        for entry in std::fs::read_dir(transfers_dir()).into_iter().flatten().flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with("in-")
                && receive_manifest(&entry.path())
                    .is_ok_and(|(manifest, _)| manifest["transferId"] == transfer_id)
            {
                let _ = crate::home_fs::remove_dir_all(entry.path());
            }
        }
        let here = self.session_get(session_id);
        let mut landed = false;
        if let Some(session) = here {
            // Its `transferred_in` records, from the kind index, off the runtime's workers.
            let _ = crate::qos::off_worker(|| {
                self.store.scan_kinds(&session.id, &["transferred_in"], &mut |e: EventRecord| {
                    landed |= e.kind == "transferred_in" && e.msg["transferId"] == transfer_id;
                    !landed
                })
            });
        }
        Ok(json!({"transferId": transfer_id, "landed": landed}))
    }
}

impl Hub {
    /// Whether this daemon runs a prompt the owner approved under the approved rules
    /// (`queue_approve.rs`, `author::QUEUE_APPROVAL_FEATURE` in its `initialize`): every build
    /// with this code does; a test stands in for an older one.
    pub(super) fn understands_queue_approval(&self) -> bool {
        #[cfg(test)]
        if self.queue_approval_off.load(Ordering::SeqCst) {
            return false;
        }
        true
    }
}

fn as_harness_of(params: &Value) -> Option<&str> {
    params.get("asHarness").and_then(Value::as_str).filter(|s| !s.is_empty())
}

/// Where a chat on the source's harness `source` (of the family `family` and running the agent
/// program `agent`, when the source says) lands here: on `as_harness` (`session move --as`),
/// else on its own name, else on this machine's profile for the same agent. A custom profile
/// (`claude-router`, Claude Code through a router; `codex-work`) is the source
/// machine's own: the move runs the same agent on this machine's profile for it, under the
/// owner's login (`transfer_finish`), on any target (a Cloud machine, a VM, another Mac). The
/// agent is the source's word (`config::base_agent`), else its family, else the name's first
/// word. `Ok(None)`: it lands on its own name. `Ok(Some(name))`: on `name`, as `--as name`
/// would. Refused only when nothing here runs that agent.
pub(super) fn received_harness(
    cfg: &crate::config::Config,
    source: &str,
    as_harness: Option<&str>,
    family: Option<&str>,
    agent: Option<&str>,
) -> Result<Option<String>, RpcError> {
    let missing = |name: &str, hint: String| {
        // What to do next, for whoever reads it on the source: nothing here runs that agent,
        // so the machine it moves to needs a profile for it.
        let e = transfer_error(
            "harness",
            format!(
                "agent {name:?} is not configured here: this machine needs a harness profile \
                 named {name:?}, or one for the same agent (a `harnesses` entry in its acpmux \
                 config), before the chat can move to it{hint}"
            ),
        );
        e.with_data(json!({"harness": name}))
    };
    let Some(name) = as_harness else {
        if cfg.harnesses.contains_key(source) {
            return Ok(None);
        }
        let named = crate::config::name_agent(source);
        for want in [agent, family, Some(named.as_str())].into_iter().flatten() {
            // Profiles here, by name, that run that agent.
            let same: Vec<&String> = cfg
                .harnesses
                .iter()
                .filter(|(n, p)| crate::config::base_agent(n, p) == want)
                .map(|(n, _)| n)
                .collect();
            let Some(first) = same.first() else { continue };
            // The family's preferred profile here (`acpmux defaults FAMILY prefer=…`), else the
            // one named like the agent, else the first by name.
            let lands = cfg
                .resolve_harness(want)
                .ok()
                .filter(|n| same.contains(&n))
                .or_else(|| same.iter().find(|n| n.as_str() == want).map(|n| (*n).clone()))
                .unwrap_or_else(|| (*first).clone());
            return Ok(Some(lands));
        }
        return Err(missing(source, String::new()));
    };
    let Some(theirs) = cfg.family(name) else {
        return Err(missing(name, String::new()));
    };
    if name == source {
        return Ok(None);
    }
    // A source that does not say which agent runs its harness: judged by the same name here.
    let Some(ours) = family.map(str::to_owned).or_else(|| cfg.family(source)) else {
        let e = transfer_error(
            "harness",
            format!(
                "the source does not say which agent {source:?} runs, so --as {name} is not checked: update its acpmux"
            ),
        );
        return Err(e.with_data(json!({"harness": source, "as": name})));
    };
    // A custom profile's own family (`claude-router`) still runs the agent `theirs` runs.
    let same_agent = agent.or(Some(ours.as_str())).is_some_and(|a| {
        cfg.harnesses.get(name).is_some_and(|p| crate::config::base_agent(name, p) == a)
    });
    if ours != theirs && !same_agent {
        let e = transfer_error(
            "harness",
            format!(
                "--as {name}: {name:?} runs {theirs} here and the chat's {source:?} runs {ours}; a chat moves only onto a harness for the same agent"
            ),
        );
        return Err(e.with_data(json!({"harness": source, "as": name, "family": ours})));
    }
    Ok(Some(name.to_owned()))
}
