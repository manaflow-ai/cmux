//! Part of `Hub`; see `hub/mod.rs`.

use super::transfer_guard::plain_agent_session;
use super::*;
use cmux_json::JsonSet as _;
use std::sync::Mutex;

// A moved chat's uploads, behind `ACPMUX_MOVE_UPLOADS` (a child here: `mod.rs` is at its size cap).
#[path = "transfer_uploads.rs"]
pub(crate) mod transfer_uploads;

// The bundles folder's cap: old bundles go after each export and import.
#[path = "bundle_cap.rs"]
pub(crate) mod bundle_cap;

#[path = "transfer/harness_state.rs"]
mod harness_state_impl;

static HARNESS_STATE_LOCK: Mutex<()> = Mutex::new(());

/// Durable markers are made, rolled back and swept under one lock (`HARNESS_STATE_LOCK`), so a
/// sweep that read a marker finishes with it before its import's rollback or a retry runs.
pub(super) fn harness_state_lock() -> std::sync::MutexGuard<'static, ()> {
    HARNESS_STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) use super::atomic_json::{is_plain_id, write_json_atomic};

/// Beside a move's bundle: what the first bytes of each agent file a history-later prepare had
/// copied hash to, `{"native/<label>/<path>": {length, sha256}}` (`export_grown`).
pub(super) const NATIVE_DIGESTS: &str = "native-digests.json";

/// [`Hub::import_into`]'s `(live, guarded, replace_durable, defer_finalize, staged)`.
pub(super) type ImportOptions<'a> = (
    Live,
    Option<super::transfer_guard::GuardedImport<'a>>,
    bool,
    bool,
    Option<&'a transfer_out::transfer_precopy::StagedPrefix>,
);

/// Whether the durable marker at `marker` stands for the chat `outer_id`.
fn marker_names(marker: &Path, outer_id: &str) -> bool {
    std::fs::read(marker)
        .ok()
        .and_then(|raw| serde_json::from_slice::<Value>(&raw).ok())
        .is_some_and(|v| v.get("outerId").and_then(Value::as_str) == Some(outer_id))
}

/// Releases an import's claim on its session id however the import ends.
struct ImportReservation<'a> {
    hub: &'a Hub,
    id: String,
}

impl Drop for ImportReservation<'_> {
    fn drop(&mut self) {
        self.hub.importing.lock().unwrap().remove(&self.id);
    }
}

impl Hub {
    // ------------------------------------------------------------- export

    pub fn export(&self, session: &Arc<Session>, dest: &Path) -> Result<PathBuf> {
        let dir = self.export_after(session, dest, None)?;
        bundle_cap::sweep_home();
        Ok(dir)
    }

    /// `export`; `after` a staged prefix's last seq, its log holds only the records past it
    /// (`transfer_precopy.rs`).
    pub(super) fn export_after(
        &self,
        session: &Arc<Session>,
        dest: &Path,
        after: Option<u64>,
    ) -> Result<PathBuf> {
        self.export_grown(session, dest, after, None)
    }

    /// [`Self::export_after`]; `grown` a history-later prepare's copies of the agent's files and
    /// what each holds (`transfer_precopy.rs` `PrefixFold`): each that the file now only grew
    /// past moves into the bundle with that growth appended, and `dest`'s
    /// [`NATIVE_DIGESTS`] says what its first bytes hash to, so neither the copy nor the
    /// digest a move asks of them (`transfer_digest`) reads the whole file under the freeze.
    pub(super) fn export_grown(
        &self,
        session: &Arc<Session>,
        dest: &Path,
        after: Option<u64>,
        grown: Option<(&Path, &Value)>,
    ) -> Result<PathBuf> {
        // What the log holds back goes in first (`store/deferred.rs`).
        anyhow::ensure!(
            self.store_deferred(session),
            "could not store the chat's newest tool output"
        );
        let mut meta = session.meta();
        // A fork by reference names a chat the other machine does not have: the log below
        // holds that history itself (`store/fork_view.rs` scans through it), under its seqs.
        if let Some(r) = meta.history_from.take() {
            meta.history_kept_through = Some(r.through_seq);
        }
        let dir = dest.join(&meta.id);
        crate::home_fs::create_dirs(dir.join("events"))?;
        // Move to Cloud strips all launch settings, including sessionEnv, from session.json.
        // Carry the validated choice separately so a receiver can check the move manifest
        // against the frozen bundle without carrying any process variables across that guard.
        let bytes = if let Some(mode) = crate::session_env::inference::stored(&meta.session_env) {
            crate::session_env::inference::for_transfer(&meta.session_env, &meta.harness)?;
            let mut carried = serde_json::to_value(&meta)?;
            carried.set(crate::session_env::inference::FIELD, json!(mode));
            serde_json::to_vec_pretty(&carried)?
        } else {
            serde_json::to_vec_pretty(&meta)?
        };
        crate::home_fs::write(dir.join("session.json"), bytes)?;
        use std::io::Write;
        // Stream the log into the bundle; a long session never sits in memory whole.
        let file = crate::home_fs::create_file(dir.join("events").join("000001.ndjson"))?;
        let mut out = std::io::BufWriter::new(file);
        let mut event_count = 0usize;
        let mut failed: Option<anyhow::Error> = None;
        let mut images = std::collections::BTreeSet::new();
        self.scan_off(&meta.id, after.unwrap_or(0), &mut |mut e: EventRecord| {
            // An ask carries the display line acpmux works out now, never a logged one.
            self.display_logged(Some(&**session), &mut e);
            images.extend(super::prompt_images::ids_named_by(&e.kind, &e.msg));
            let written = serde_json::to_string(&e).map_err(anyhow::Error::from).and_then(|line| {
                out.write_all(line.as_bytes())?;
                out.write_all(b"\n")?;
                Ok(())
            });
            match written {
                Ok(()) => {
                    event_count += 1;
                    true
                }
                Err(err) => {
                    failed = Some(err);
                    false
                }
            }
        })?;
        if let Some(e) = failed {
            return Err(e);
        }
        out.flush()?;
        // The draft's attachments go with its text (`draft_attachments.rs`).
        self.export_draft_attachments(session, &dir)?;
        // The images its prompts sent (`prompt_images.rs`), which the log names but does not hold,
        // the pre-copied prefix's prompts' too.
        if let Some(after) = after {
            super::prompt_images::prefix_ids(&*self.store, &meta.id, after, &mut images)?;
        }
        // Each surface's unsent draft and who sent the queued prompts (`composers.rs`), which
        // live in memory, not the log; the images the drafts hold go with the prompts' images.
        let composers = {
            let c = session.composers.lock().unwrap_or_else(|e| e.into_inner());
            images.extend(c.image_ids());
            c.bundled()
        };
        super::prompt_images::bundle_images(&images, &dir)?;
        // Its uploads, when this daemon bundles them (`transfer_uploads.rs`, behind its flag).
        if transfer_uploads::enabled() {
            transfer_uploads::bundle_uploads(&meta.id, &dir)?;
        }
        crate::home_fs::write(dir.join(super::composers::BUNDLE_FILE), composers.to_string())?;
        // The agent's own files (`transfer_agent_files.rs`), which an Auto snapshot carries too.
        let files = self.export_agent_files(&meta, &dir, dest, grown)?;
        let mut manifest = json!({
            "schema": "acpmux.bundle.v1",
            "id": meta.id,
            "eventCount": event_count,
            "lastSeq": meta.last_seq,
            "native": files.native,
            "harness": files.harness,
        });
        if let Some(after) = after {
            manifest.set("afterSeq", json!(after));
        }
        crate::home_fs::write(dir.join("manifest.json"), serde_json::to_string_pretty(&manifest)?)?;
        Ok(dir)
    }

    pub async fn import(
        self: &Arc<Self>,
        bundle: &Path,
        name: Option<String>,
    ) -> Result<Arc<Session>, RpcError> {
        let s = self.import_into(bundle, name, Live::No, None, false, false, None).await?;
        bundle_cap::sweep_home();
        Ok(s)
    }

    /// `import`; a `live` one (a chat moved here, `transfer_in.rs`) has its queue back before
    /// any client sees it, so no new prompt runs ahead of it. A `guard`ed one (`transfer_guard.rs`)
    /// queues under the guard's control and restores only its own agent file, without its mode.
    /// A `staged` prefix (`transfer_precopy.rs`) is the log's head; the bundle holds what follows.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn import_into(
        self: &Arc<Self>,
        bundle: &Path,
        name: Option<String>,
        live: Live,
        guarded: Option<super::transfer_guard::GuardedImport<'_>>,
        replace_durable: bool,
        defer_finalize: bool,
        staged: Option<&transfer_out::transfer_precopy::StagedPrefix>,
    ) -> Result<Arc<Session>, RpcError> {
        self.import_into_held(
            bundle,
            name,
            live,
            guarded,
            replace_durable,
            defer_finalize,
            staged,
            false,
        )
        .await
    }

    /// `import_into`; a `hold`ing one (Auto's, `auto_import.rs`) is published frozen by Auto and
    /// stays so with no gap: it does not end the freeze when it is done. Whoever asked frees it
    /// when the holder loop accepts the import (`auto_hold.rs` `auto_activate`).
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn import_into_held(
        self: &Arc<Self>,
        bundle: &Path,
        name: Option<String>,
        live: Live,
        guarded: Option<super::transfer_guard::GuardedImport<'_>>,
        replace_durable: bool,
        defer_finalize: bool,
        staged: Option<&transfer_out::transfer_precopy::StagedPrefix>,
        hold: bool,
    ) -> Result<Arc<Session>, RpcError> {
        let (the_chat, plain) = (false, (live, guarded, replace_durable, defer_finalize, staged));
        self.import_placing(bundle, name, plain, the_chat, hold).await
    }

    /// [`Self::import_into`] with its `(live, guarded, replace_durable, defer_finalize, staged)`.
    /// `the_chat`: the bundle is the chat itself (Auto mode's Cloud copy, `auto_import.rs`), so
    /// an agent file here that holds other bytes is replaced (`native::restore_replacing`).
    pub(super) async fn import_placing(
        self: &Arc<Self>,
        bundle: &Path,
        name: Option<String>,
        plain: ImportOptions<'_>,
        the_chat: bool,
        hold: bool,
    ) -> Result<Arc<Session>, RpcError> {
        let (live, guarded, replace_durable, defer_finalize, staged) = plain;
        let moved_in = matches!(live, Live::Moved(_));
        let mut steps = transfer_out::transfer_live::MoveSteps::new("import");
        let meta_text = std::fs::read_to_string(bundle.join("session.json"))
            .map_err(|e| RpcError::invalid_params(format!("read session.json: {e}")))?;
        let mut meta: SessionMeta = serde_json::from_str(&meta_text)
            .map_err(|e| RpcError::invalid_params(format!("parse session.json: {e}")))?;
        // A bundle does not carry the source daemon's transcript authorization. Never import
        // historical native ids or parent links that could collide with local sessions.
        meta.previous_agent_session_ids.clear();
        meta.agent_session_family = None;
        meta.parent_id = None;
        meta.fork_seq = None;
        meta.fork_before = None;
        // Nor a fork's reference to a chat of the machine it came from: its log holds that
        // history (`export`).
        meta.history_from = None;
        meta.fork_requests.clear();
        meta.fork_parent_verified = Some(false);
        // A store comes from this machine's chat index, never from a bundle.
        meta.chat_store = None;
        // Nor the VM boundary from a bundle: only this receive's own guard sets it
        // (`vm_boundary.rs`), which `guard_session` wrote into the `session.json` read here.
        meta.vm_boundary = kept_vm_boundary(meta.vm_boundary, guarded.map(|g| g.guard));
        // Nor a wait on its harness at every start (`SessionMeta::wait_start`): only a local
        // creator that is no agent's, lane's or remote connection gets that (`server/requests.rs`
        // `asks_to_wait_on_its_harness`); a bundle's own flag would hand it to any importer.
        meta.wait_start = false;
        // Nor is a mode cmux set here, which only this daemon records (`SessionMeta::mode_set_by_cmux`).
        meta.mode_set_by_cmux = None;
        // A mode it holds for its next agent stays, but not as cmux's (`hub/held_mode.rs`).
        if let Some(held) = meta.mode_held.as_mut() {
            held.set_by_cmux = false;
        }
        // Nor what an agent of another daemon said at `initialize`, or the launch it started from:
        // an `asksBeforeTools` claim is believed only from an agent this daemon started
        // (`policy_mode.rs` `claim_distrust`). Its next start here records both again.
        meta.agent_capabilities = None;
        meta.launch_digest = None;
        super::bookmarks::capped(&mut meta.bookmarks);
        // The id becomes a directory name under the sessions root.
        if !is_plain_id(&meta.id) {
            return Err(RpcError::invalid_params(format!(
                "bundle session id {:?} is not a plain id",
                meta.id
            )));
        }
        // A chat that comes back (`replace_durable`: `transfer_in.rs` replaces its moved-away
        // copy here) is that copy: its name is the chat's own, not another's to step around.
        // Another chat with the name still holds it.
        let holds = |s: &Arc<Session>, n: &str| {
            s.read_meta(|m| m.name == n)
                && !(replace_durable && s.id == meta.id && self.moved_away(s))
        };
        if let Some(n) = &name {
            crate::session_name::validate(n).map_err(RpcError::invalid_params)?;
            if self.sessions.lock().unwrap().values().any(|s| holds(s, n)) {
                return Err(RpcError::invalid_params(format!("session name {n:?} is taken")));
            }
        }
        // Claim the id so a concurrent import of the same bundle fails, never writing twice.
        let _reservation = {
            let sessions = self.sessions.lock().unwrap();
            let mut importing = self.importing.lock().unwrap();
            let existing_moved =
                sessions.get(&meta.id).is_some_and(|session| self.moved_away(session));
            if (sessions.contains_key(&meta.id) && !(replace_durable && existing_moved))
                || !importing.insert(meta.id.clone())
            {
                return Err(RpcError::invalid_params(format!(
                    "session {} already exists here",
                    meta.id
                )));
            }
            ImportReservation { hub: self, id: meta.id.clone() }
        };
        // A name the import or move gives is someone's (`acpmux ls` lists it); without one the
        // chat keeps its bundle's name and whether that name was given.
        if let Some(n) = name {
            meta.name = n;
            meta.name_given = true;
        } else if self.sessions.lock().unwrap().values().any(|s| holds(s, &meta.name)) {
            meta.name = self.unique_name(&meta.name);
        }
        if !self.config.read().await.harnesses.contains_key(&meta.harness) {
            return Err(RpcError::invalid_params(format!(
                "agent {:?} is not configured on this host",
                meta.harness
            )));
        }
        if !meta.cwd.is_dir() {
            // `reason` and `cwd` let a client say it in its own words (`cli/errors.rs` `detail`).
            let e = RpcError::invalid_params(format!(
                "cwd {} does not exist here; pass a new cwd via fork or edit session.json",
                meta.cwd.display()
            ));
            return Err(e.with_data(json!({"reason": "cwd_missing", "cwd": meta.cwd})));
        }
        meta.status = SessionStatus::Idle;
        // It lives here now, whatever the daemon it came from had recorded.
        meta.moved_to = None;
        // The linked-worktree record (`worktree_care/revive.rs`) is read again from the folder
        // here. A chat moved from another machine's linked worktree into a fresh clone brought
        // that machine's root and git dir: they never match here, and `revive_folder` refused
        // every turn as `session.folder_missing` while its folder was there. A chat imported
        // into the same linked worktree reads the same record back, so its folder can still be
        // recreated if it goes. A read that is inconclusive keeps the bundle's record only for
        // the folder it names.
        let read = tokio::task::spawn_blocking({
            let cwd = meta.cwd.clone();
            move || {
                super::worktree_care::revive::origin_of(
                    &cwd,
                    &crate::git_state::GitState::read(&cwd),
                )
            }
        });
        // timeout: a slow git read is inconclusive; the bundle's record is kept.
        meta.worktree = match tokio::time::timeout(std::time::Duration::from_secs(2), read).await {
            Ok(Ok(Some(found))) => found,
            _ => meta.worktree.take().filter(|w| w.cwd == meta.cwd),
        };
        steps.step("git_state");
        // An approve-all an older daemon or a vmHost machine gave asks here (`policy_source.rs`).
        super::policy_source::settle_imported_grant(&mut meta);
        meta.subsession = None;
        meta.lineage = None;
        meta.created_by = None;
        // Nor a race's authority or its resumption: its children stayed behind (`races.rs`).
        super::races::settle_imported(&mut meta.races);
        if let Live::Moved(credential) = &live {
            if let Some(binding) = credential.as_ref().and_then(|c| c.connection()) {
                if meta.credential_connection.as_deref().is_some_and(|old| old != binding) {
                    return Err(super::credentials::credential_needed());
                }
                meta.credential_connection = Some(binding.to_owned());
                meta.credential_model = None;
                meta.credential_withdrawn = false;
                meta.claude_token_recovery = None;
                meta.claude_login_restart_pending = None;
            } else if meta.credential_connection.is_some() || meta.credential_withdrawn {
                if credential.is_some() {
                    return Err(super::credentials::credential_needed());
                }
                self.prepare_claude_move_without_credential(&mut meta).await?;
                steps.step("claude_login");
            }
        }
        steps.step("meta");
        self.prepare_harness_state(&meta, replace_durable)
            .map_err(|e| RpcError::internal(e.to_string()))?;
        steps.step("harness_prepare");
        if let Err(e) = self.store.save(&meta) {
            let _ = self.abort_harness_state(&meta);
            return Err(RpcError::internal(e.to_string()));
        }
        // Copy events verbatim, preserving seq. A partial transcript is not
        // a valid import: any unreadable file or record rolls it back.
        let control = guarded.map(|g| g.guard.control);
        // A whole bundle's records are the chat's whole history: copied off the runtime's
        // workers, so the daemon's other chats answer meanwhile (`qos::off_worker`, cmux#54461).
        let copied =
            crate::qos::off_worker(|| self.copy_bundle_events(bundle, &meta.id, control, staged));
        let last = match copied {
            Ok(last) => last,
            Err(e) => {
                self.drop_failed_import(&meta);
                return Err(RpcError::invalid_params(format!("import events: {e}")));
            }
        };
        steps.step("events");
        if let Err(e) = self.restore_harness_state(bundle, &meta, replace_durable) {
            self.drop_failed_import(&meta);
            return Err(RpcError::invalid_params(format!("import durable journal: {e}")));
        }
        // The draft's attachments, with the draft's text in `session.json`.
        self.import_draft_attachments(bundle, &meta.id);
        let restored = match guarded {
            // A history-later move's receive bundle is read by nothing after its finish: its
            // transcript becomes the home folder's file by a link, not a copy under the freeze.
            // A move's receive bundle (`live`) is read by nothing after its finish either, which
            // removes it: its transcripts are linked too, not copied under the freeze (a Claude
            // chat's is 1.6 GB of a 7 GB chat; cmux#54461).
            None if staged.is_some_and(|s| s.history_later) => {
                crate::qos::off_worker(|| crate::native::restore_linked(bundle, &meta))
                    .unwrap_or_default()
            }
            // Auto mode's Cloud copy is the chat itself: its files replace the ones here.
            None if the_chat => {
                crate::qos::off_worker(|| crate::native::restore_replacing(bundle, &meta))
                    .unwrap_or_default()
            }
            None if matches!(live, Live::Moved(_)) => {
                crate::qos::off_worker(|| crate::native::restore_linked(bundle, &meta))
                    .unwrap_or_default()
            }
            None => {
                crate::qos::off_worker(|| crate::native::restore(bundle, &meta)).unwrap_or_default()
            }
            // A guarded chat keeps its agent session only with its file: a failed restore fails
            // the import, like its events.
            Some(g) => {
                let restored = crate::native::guarded_plan(bundle, &meta)
                    .map_err(anyhow::Error::msg)
                    .and_then(|plan| crate::native::restore_guarded(&plan, g.replace_native));
                match restored {
                    Ok(n) => n,
                    Err(e) => {
                        self.drop_failed_import(&meta);
                        return Err(RpcError::new(-32000, format!("transfer.native: {e:#}")));
                    }
                }
            }
        };
        steps.step("native");
        // Its images: a chat that shows none is no move (`prompt_images.rs`). An image the
        // source had pruned is not in the bundle, and the chat shows it as missing.
        let images = crate::qos::off_worker(|| super::prompt_images::restore_images(bundle));
        if let Err(e) = &images {
            tracing::warn!(session = %meta.id, "moved images not kept: {e:#}");
        }
        // Its uploads (`transfer_uploads.rs`): a queued prompt that names one resolves here.
        let uploads =
            crate::qos::off_worker(|| transfer_uploads::restore_uploads(bundle, &meta.id));
        if let Err(e) = &uploads {
            tracing::warn!(session = %meta.id, "moved uploads not kept: {e:#}");
        }
        // The bundle is the source's manifest of what the chat owns (its agent files, their
        // subagents' transcripts, its images): every entry is here now, or the move fails while
        // the source still holds the chat. A restore that placed some and skipped others read
        // as a move and lost the rest (`native::restore*` answered a count, and was unwrapped).
        let unacked =
            {
                let mut unacked = crate::qos::off_worker(|| crate::native::unacked(bundle, &meta));
                unacked.extend(super::prompt_images::unacked_images(bundle).into_iter().map(
                    |id| format!("{}/{id}: image not kept", super::prompt_images::BUNDLE_DIR),
                ));
                unacked.extend(
                    transfer_uploads::unacked_uploads(bundle, &meta.id)
                        .into_iter()
                        .map(|path| format!("{path}: upload not kept")),
                );
                unacked
            };
        if !unacked.is_empty() {
            self.drop_failed_import(&meta);
            let e = RpcError::new(
                -32000,
                format!("transfer.manifest: {} bundled file(s) not kept here", unacked.len()),
            );
            return Err(e.with_data(json!({"reason": "manifest_unacked", "unacked": unacked})));
        }
        // OpenCode's session is imported into its own database, in the chat's folder here. One
        // that fails leaves the chat to resume from its log, as a chat with no agent store does.
        if let Err(e) = crate::native::import_opencode(bundle, &meta) {
            tracing::warn!(session = %meta.id, "opencode session not imported: {e:#}");
        }
        steps.step("images");
        // Made once nothing can fail: a failed import leaves nothing in the child index.
        let session = self.make_session(meta.clone());
        steps.step("make_session");
        // Its copied log may hold the source's move: unknown until its own `imported` receipt
        // is logged (`transfer_authority.rs`), so a failed receipt never reads as local.
        *session.transfer_authority.lock().unwrap_or_else(|e| e.into_inner()) = None;
        session.seq.store(last, Ordering::SeqCst);
        {
            let mut meta = session.meta.lock().unwrap();
            meta.last_seq = last;
            // The copied log may end in transcript records: say it may have.
            meta.transcript_seq = last;
        }
        if let Live::Moved(credential) = live {
            // The login the move brought is the chat's before its queue runs (`end_move` below):
            // the turn it continues starts signed in. Held in memory only, as `session/new`'s.
            if let Some(credential) = credential {
                *session.credential.lock().unwrap_or_else(|e| e.into_inner()) = Some(credential);
                self.keep_held_credential(&session);
            }
            self.restore_queue(&session);
            // A bundle from a daemon that wrote none moves the chat without them.
            if let Some(v) = std::fs::read(bundle.join(super::composers::BUNDLE_FILE))
                .ok()
                .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            {
                session.composers.lock().unwrap_or_else(|e| e.into_inner()).restore(&v);
            }
            // The source's subagent retries stayed there: their prompts do not wait here.
            self.drop_unsent_subagent_retries(&session);
            steps.step("queue");
        }
        // Published frozen: it is not this daemon's chat until its own receipt is logged (a
        // failed one removes it), so no prompt starts before that. Its log's `transfer_out` is
        // the source's move, not one of this daemon's.
        *session.moving.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(if hold { super::AUTO_AWAY } else { transfer_out::IMPORTING }.to_owned());
        // The source's subagent retries stayed there (`subagent_retry.rs`).
        self.settle_subagent_retries(&session);
        steps.step("subagent_retries");
        self.sessions.lock().unwrap().insert(meta.id.clone(), session.clone());
        self.update_live_session_index(&session);
        steps.step("publish");
        // A session that came may be another row's parent: every closed row is built again.
        self.session_came(&session);
        steps.step("session_came");
        // Indexed again once published: a lookup before that found no session and dropped it.
        self.child_tags.note(&session);
        self.offers.forget(&meta.id);
        let (_, logged) = self.append_at(
            &session,
            "mux",
            "imported",
            json!({"from": bundle, "nativeRestored": restored}),
            None,
            None,
        );
        // Without its own receipt the copied records would decide its transfer state after a
        // restart (`transfer_authority.rs`): the import fails and leaves no chat.
        if !logged {
            self.recover_staged_replacements();
            let _ = self.kill(&session, true).await;
            return Err(RpcError::internal("import: could not durably record imported"));
        }
        steps.step("imported_receipt");
        // The background processes its copied log shows running ran under the source's harness,
        // and ended with it there (`move_interrupts.rs`): none runs here. Logged lost before its
        // queue runs, so a start here reads no port as its own (RFD 0181 B7 step 18: the port a
        // moved dev server held is checked, `session_manifest::check_ports`) and no row shows a
        // process this machine never ran.
        if moved_in {
            self.processes_lost(&session, super::processes::HARNESS_EXIT);
            steps.step("processes_lost");
        }
        // Its queued prompts run now (`end_move` follows its policy, then wakes the queue).
        if !hold {
            self.end_move(&session);
        }
        steps.step("end_move");
        self.save_meta(&session);
        steps.step("save_meta");
        if !defer_finalize && let Err(error) = self.finalize_harness_state(&session.meta()) {
            self.recover_staged_replacements();
            let _ = self.kill(&session, true).await;
            return Err(RpcError::internal(error.to_string()));
        }
        steps.step("finalize");
        if moved_in {
            transfer_out::transfer_live::keep_import_steps(&session.id, steps.split());
        }
        Ok(session)
    }
}

/// Whether an import is a chat moved here (`transfer_in.rs`), which keeps its queue, composers
/// and the owner's login its move brought (`agent_credentials.rs`), or a plain import.
pub(super) enum Live {
    No,
    Moved(Option<crate::agent_credentials::AgentCredential>),
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_reference_export_tests.rs"]
mod fork_reference_export_tests;
#[cfg(all(test, acpmux_tests_hub))]
#[path = "import_publish_tests.rs"]
mod import_publish_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_tests.rs"]
mod tests;

/// Whether an imported chat stays at the VM boundary: only when its receive's own guard asked for
/// it (`Guard::vm_boundary`, a `peer` guard that is not the person's hub move), which
/// `guard_session` then set in the bundle's `session.json` where this machine takes the boundary.
/// A bundle's own flag, or one an unguarded import brings, never counts. Clearing it on every
/// import undid #73972: the moved chat landed in bwrap, which refuses the projected folder
/// (`fuse.cmux`), and its first turn on Cloud failed (move probe, 2026-12-04 09:23Z).
pub(super) fn kept_vm_boundary(
    written: bool,
    guard: Option<&super::transfer_guard::Guard>,
) -> bool {
    written && guard.is_some_and(|g| g.vm_boundary && !g.owner)
}
