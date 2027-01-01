//! Part of `Hub`; see `hub/mod.rs`. Pre-copy (`transfer_precopy.rs`) and tail-first history
//! follow-up (`transfer_history.rs`) for a chat moved through the team hub (`transfer_pull.rs`),
//! so the freeze moves only the log's tail over the circuit.
//!
//! 1. The client asks its source daemon `_acpmux/transfer_hub {sessionId, stage: {daemon},
//!    historyLater?: {keepTurns}}` ([`Hub::transfer_hub_stage`]): the source runs
//!    `transfer_prepare`, notes the target in the prepare's `to-hub` (so only that machine may
//!    read its pages) and sends mesh control op `move` with body `{version: 1, sessionId, stage:
//!    {manifest}}`, `manifest` the prepare's answer. It answers `{prepareId, afterSeq, stageId,
//!    historyLater?, steps}`; with `prepare` in place of `stage`, only the prepare, noted, is made
//!    (no message goes out).
//! 2. On the target the control hook admits it as it admits a `move`, and
//!    [`Hub::transfer_pull_op`] runs [`Hub::transfer_pull_stage`] as a local actor: the stage
//!    (`transfer_stage`), the prepare's pages read from the source through the same circuit as a
//!    move's, `transfer_stage_finish`. Its answer is the `stageId` (plus `hubHistoryFollow: true`
//!    when the target supports hub history follow-up). The circuit stays open, parked for the
//!    move's control (`transfer_park.rs`).
//! 3. The client begins with `prepareId`/`afterSeq` and sends `move` with the `stageId`; the
//!    target imports on top of the stage. A `transfer.unstaged` refusal is for the client to
//!    redo in full.
//! 4. When the stage used `historyLater`, the chat runs immediately on the target from its tail
//!    (with `transfer-history-pending.json` noted by `transfer_finish`). After `transfer_commit`,
//!    the client asks `_acpmux/transfer_hub {sessionId, historyFollow: {daemon, throughSeq,
//!    wait?}}`: the source asks the target what pack chunks it holds (`historyHave`), exports the
//!    session-pack delta (`transfer_history_export`), and sends `historyInstall` so the target
//!    pulls `events/history.cspb` over the circuit, unpacks under its move guard, and installs
//!    segment `000000` (`transfer_history`). By default (`wait: false`) this runs in a background
//!    daemon task so `session move` returns as soon as the live tail lands.
//!
//! A prefix or history export whose manifest is past one hub message goes as version 2 with
//! `{manifestPull}` in place of `{manifest}`, the manifest written into the prepare's folder for
//! the target to read over the circuit, as a move's (`transfer_pull.rs`,
//! [`super::transfer_pull::pull_manifest`]).
//!
//! Backwards compatibility:
//! - A source or target without `transfer-history-later-v1` (or an intermediate target that
//!   stages `historyLater` without returning `hubHistoryFollow: true`) automatically falls back
//!   to a full non-`historyLater` pre-copy so a moved chat is never stranded awaiting history.
//! - A target that is too old to stage refuses the body (it has no `manifest`): no pre-copy, and
//!   the move is whole.
//! - While pages are actively being pulled from the source, [`STAGE_WAIT`] acts as an inactivity
//!   wait (extended up to [`STAGE_MAX_WAIT`]) rather than a hard wall-clock guillotine.

use super::transfer_out::transfer_precopy::PREFIX_SCHEMA;
use super::transfer_out::{inside, transfers_dir};
use super::transfer_pull::{
    MANIFEST_PULL_WIRE_VERSION, MAX_BODY, plain_daemon, pull_error, pull_manifest,
    write_pulled_manifest,
};
use super::*;

/// How long the source waits without transfer activity for the target to stage a prefix (or
/// install packed history). Active page transfers extend this deadline up to [`STAGE_MAX_WAIT`].
pub(super) const STAGE_WAIT: std::time::Duration = std::time::Duration::from_secs(120);

/// Hard ceiling on a hub stage or history install even while pages keep arriving.
pub(super) const STAGE_MAX_WAIT: std::time::Duration = std::time::Duration::from_secs(30 * 60);

/// How long the source waits for the target's best-effort `historyHave` chunk list.
const HISTORY_HAVE_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// Extra background attempts for transient hub errors during hub history follow-up.
const HISTORY_FOLLOW_RETRIES: usize = 2;

/// Backoff pauses before each background history follow-up retry.
const HISTORY_FOLLOW_BACKOFFS: [std::time::Duration; HISTORY_FOLLOW_RETRIES] =
    [std::time::Duration::from_secs(2), std::time::Duration::from_secs(5)];

/// The file in a stage's folder naming the control its records were rewritten for.
pub(super) const CONTROL_FILE: &str = "control";

/// What [`Hub::send_stage`] learned from the target's `stage` answer.
struct StageAnswer {
    stage_id: String,
    target: Option<Value>,
    hub_history_follow: bool,
}

/// Whether this daemon advertises `transfer-history-later-v1` (honoring test capability hiding).
fn supports_history_later() -> bool {
    crate::capabilities::ids().contains(&crate::capabilities::TRANSFER_HISTORY_LATER)
}

/// Parses optional `historyLater: { keepTurns }` on `_acpmux/transfer_hub` `stage`/`prepare`.
/// Returns `None` when omitted, explicitly disabled (`keepTurns: 0`), or when this daemon does
/// not advertise `transfer-history-later-v1`.
fn parse_history_later(params: &Value, named: Option<&Value>) -> Option<u64> {
    if !supports_history_later() {
        return None;
    }
    let raw = params
        .get("historyLater")
        .or_else(|| named.and_then(|s| s.get("historyLater")))
        .filter(|v| !v.is_null())?;
    if let Some(enabled) = raw.as_bool() {
        return enabled.then_some(1);
    }
    let keep = match raw.get("keepTurns") {
        Some(v) => v.as_u64()?,
        None => 1,
    };
    (keep > 0).then_some(keep)
}

/// Whether a target's stage refusal indicates it cannot handle a `historyLater` stage (older
/// daemon before `transfer-history-later-v1`, or one with the capability hidden) so the source
/// should fall back to a full non-`historyLater` stage.
fn stage_refusal_is_history_later_unsupported(error: &RpcError) -> bool {
    error.message.contains("transfer.stage_refused")
        && (error.message.contains("transfer.unsupported")
            || error.message.contains("transfer.stage:"))
}

/// Whether a `historyInstall` failure is permanent (no point retrying in the background).
fn history_follow_error_is_terminal(error: &RpcError) -> bool {
    let m = &error.message;
    m.contains("transfer.diverged")
        || m.contains("awaits no history")
        || m.contains("moved away")
        || m.contains("transfer.unsupported")
}

/// Removes a target stage directory (`in-<stage_id>`) on drop unless explicitly disarmed after
/// the stage succeeds, so errors, panics, and dropped/timed-out futures never leave stranded
/// stage directories on disk.
struct StageDirGuard(Option<PathBuf>);

impl StageDirGuard {
    fn new(dir: PathBuf) -> Self {
        Self(Some(dir))
    }

    fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for StageDirGuard {
    fn drop(&mut self) {
        if let Some(dir) = self.0.take() {
            let _ = crate::home_fs::remove_dir_all(&dir);
        }
    }
}

type HistoryInstallLocks =
    StdMutex<HashMap<(usize, String), std::sync::Weak<tokio::sync::Mutex<()>>>>;

fn history_install_locks() -> &'static HistoryInstallLocks {
    static LOCKS: std::sync::OnceLock<HistoryInstallLocks> = std::sync::OnceLock::new();
    LOCKS.get_or_init(Default::default)
}

/// Per-`(hub, session_id)` async lock serializing concurrent `historyInstall` calls so duplicate
/// deliveries cannot race on staging, pack-store unpack, or `000000.ndjson` installation.
fn history_install_lock(hub: &Hub, session_id: &str) -> Arc<tokio::sync::Mutex<()>> {
    let key = (std::ptr::from_ref(hub) as usize, session_id.to_owned());
    let mut map = history_install_locks().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    map.retain(|_, v| v.strong_count() > 0);
    if let Some(existing) = map.get(&key).and_then(std::sync::Weak::upgrade) {
        return existing;
    }
    let lock = Arc::new(tokio::sync::Mutex::new(()));
    map.insert(key, Arc::downgrade(&lock));
    lock
}

impl Hub {
    /// Minimum relay delivery bound for `MOVE_OP` / `MOVE_OUT_OP` so active multi-GB hub stages
    /// and history installs are not aborted by the target relay at the generic 90 s delivery bound.
    pub(crate) const MOVE_DELIVERY_BOUND: std::time::Duration = STAGE_MAX_WAIT;

    /// `_acpmux/transfer_hub` with `stage` or `prepare` ([module docs](self)).
    pub(super) async fn transfer_hub_stage(
        self: &Arc<Self>,
        params: &Value,
    ) -> Result<Value, RpcError> {
        let staging = params.get("stage").filter(|s| s.is_object());
        let named = staging.or_else(|| params.get("prepare")).filter(|s| s.is_object());
        let daemon = named.and_then(|s| s.get("daemon")).and_then(Value::as_str).unwrap_or("");
        if !plain_daemon(daemon) {
            return Err(RpcError::invalid_params("transfer: a stage names a hub `daemon`"));
        }
        let session =
            self.resolve(params.get("sessionId").and_then(Value::as_str).unwrap_or(""))?;
        let keep_turns = parse_history_later(params, named);
        let mut steps = super::transfer_out::transfer_live::MoveSteps::new("stage_send");
        let (mut prepared, mut prepare_id, mut root) =
            self.prepare_hub_prefix(&session, daemon, keep_turns)?;
        steps.step("prepare");
        if staging.is_none() {
            return Ok(prepared);
        }
        let mut history_later = *field(&prepared, "historyLater") == true;
        let staged = self.send_stage(daemon, &session.id, &prepared, &root).await;
        let answer = match staged {
            Ok(ans) if !history_later || ans.hub_history_follow => ans,
            Ok(_) => {
                // Target accepted the stage but predates hub history follow-up: discard the
                // `historyLater` prepare so the chat is never stranded awaiting history, and fall
                // back to a full pre-copy stage.
                let _ = crate::home_fs::remove_dir_all(&root);
                history_later = false;
                let (full_prepared, full_id, full_root) =
                    self.prepare_hub_prefix(&session, daemon, None)?;
                prepared = full_prepared;
                prepare_id = full_id;
                root = full_root;
                steps.step("prepare_fallback");
                let retry = self.send_stage(daemon, &session.id, &prepared, &root).await;
                if retry.is_err() {
                    let _ = crate::home_fs::remove_dir_all(&root);
                }
                retry?
            }
            Err(error) if history_later && stage_refusal_is_history_later_unsupported(&error) => {
                // Target predates `transfer-history-later-v1` (or hides the capability): fall
                // back to a full non-`historyLater` pre-copy stage.
                let _ = crate::home_fs::remove_dir_all(&root);
                history_later = false;
                let (full_prepared, full_id, full_root) =
                    self.prepare_hub_prefix(&session, daemon, None)?;
                prepared = full_prepared;
                prepare_id = full_id;
                root = full_root;
                steps.step("prepare_fallback");
                let retry = self.send_stage(daemon, &session.id, &prepared, &root).await;
                if retry.is_err() {
                    let _ = crate::home_fs::remove_dir_all(&root);
                }
                retry?
            }
            Err(error) => {
                let _ = crate::home_fs::remove_dir_all(&root);
                return Err(error);
            }
        };
        steps.step("control");
        let mut split = steps.split();
        if let (Some(out), Some(target)) = (split.as_object_mut(), answer.target) {
            out.insert("target".to_owned(), target);
        }
        let mut out = json!({
            "prepareId": prepare_id,
            "afterSeq": field(&prepared, "afterSeq"),
            "stageId": answer.stage_id,
            "steps": split,
        });
        if history_later && let Some(obj) = out.as_object_mut() {
            obj.insert("historyLater".to_owned(), json!(true));
        }
        Ok(out)
    }

    /// Runs `transfer_prepare` off the runtime worker and stamps `to-hub` for `daemon`.
    fn prepare_hub_prefix(
        self: &Arc<Self>,
        session: &Arc<Session>,
        daemon: &str,
        keep_turns: Option<u64>,
    ) -> Result<(Value, String, PathBuf), RpcError> {
        let prepared = crate::qos::off_worker(|| self.transfer_prepare(session, None, keep_turns))?;
        let prepare_id = field(&prepared, "prepareId").as_str().unwrap_or_default().to_owned();
        let root = inside(&transfers_dir(), &prepare_id)?;
        let noted = crate::home_fs::write(root.join(super::transfer_pull::TO_HUB), daemon);
        if let Err(e) = noted {
            let _ = crate::home_fs::remove_dir_all(&root);
            return Err(RpcError::internal(format!("transfer: prepare: {e}")));
        }
        Ok((prepared, prepare_id, root))
    }

    /// Op `move` with a `stage` to `daemon`: the `stageId` it answers, the target's `pullSteps`
    /// when sent, and whether the target confirmed hub history follow-up support.
    async fn send_stage(
        &self,
        daemon: &str,
        session_id: &str,
        prepared: &Value,
        root: &Path,
    ) -> Result<StageAnswer, RpcError> {
        let prepare_id = field(prepared, "prepareId").as_str().unwrap_or_default();
        let mut body =
            json!({"version": 1, "sessionId": session_id, "stage": {"manifest": prepared}});
        if body.to_string().len() > MAX_BODY {
            // Past one hub message: the target pulls the manifest from the prepare's folder.
            let reference = write_pulled_manifest(root, prepare_id, prepared)?;
            body = json!({"version": MANIFEST_PULL_WIRE_VERSION, "sessionId": session_id,
                          "stage": {"manifestPull": reference}});
        }
        let op = crate::mesh_relay_config::MOVE_OP;
        let key = format!("stage-{prepare_id}");
        match self
            .hub_control_with_liveness(
                daemon,
                op,
                body,
                key,
                STAGE_WAIT,
                STAGE_MAX_WAIT,
                Some(root),
            )
            .await?
        {
            Ok(result) => {
                let answer = result
                    .and_then(|r| serde_json::from_str::<Value>(&r).ok())
                    .unwrap_or(Value::Null);
                let stage_id = field(&answer, "stageId").as_str().map(str::to_owned);
                let stage_id = stage_id
                    .ok_or_else(|| pull_error("stage", "the target answered no stageId"))?;
                Ok(StageAnswer {
                    stage_id,
                    target: answer.get("pullSteps").filter(|s| s.is_object()).cloned(),
                    hub_history_follow: *field(&answer, "hubHistoryFollow") == true,
                })
            }
            Err(why) => Err(pull_error("stage_refused", why)),
        }
    }

    /// `_acpmux/transfer_hub {sessionId, historyFollow: {daemon, throughSeq, wait?}}`: packs and
    /// delivers the moved chat's earlier history through `throughSeq` to `daemon` over the hub.
    /// Runs in a background daemon task by default (`wait: false`) so `session move` returns as
    /// soon as the live tail lands on the target.
    pub(super) async fn transfer_hub_history_follow(
        self: &Arc<Self>,
        params: &Value,
    ) -> Result<Value, RpcError> {
        let follow = params
            .get("historyFollow")
            .filter(|v| v.is_object())
            .ok_or_else(|| RpcError::invalid_params("transfer: historyFollow must be an object"))?;
        let daemon = field(follow, "daemon").as_str().unwrap_or("");
        if !plain_daemon(daemon) {
            return Err(RpcError::invalid_params("transfer: historyFollow names a hub `daemon`"));
        }
        let session_key = params
            .get("sessionId")
            .or_else(|| follow.get("sessionId"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let session = self.resolve(session_key)?;
        let through_seq =
            field(follow, "throughSeq").as_u64().filter(|s| *s > 0).ok_or_else(|| {
                RpcError::invalid_params("transfer: historyFollow needs a throughSeq")
            })?;
        let wait = field(follow, "wait").as_bool().unwrap_or(false);
        if wait {
            return self.run_hub_history_follow(daemon, &session, through_seq).await;
        }
        let hub = Arc::clone(self);
        let daemon = daemon.to_owned();
        let session_id = session.id.clone();
        self.scope.spawn_until_cancelled("transfer-hub-history", async move {
            hub.run_hub_history_follow_with_retries(&daemon, &session, through_seq).await;
        });
        Ok(json!({"started": true, "sessionId": session_id, "throughSeq": through_seq}))
    }

    async fn run_hub_history_follow_with_retries(
        self: &Arc<Self>,
        daemon: &str,
        session: &Arc<Session>,
        through_seq: u64,
    ) {
        for attempt in 0..=HISTORY_FOLLOW_RETRIES {
            match self.run_hub_history_follow(daemon, session, through_seq).await {
                Ok(done) => {
                    tracing::info!(
                        session = %session.id,
                        daemon,
                        through_seq,
                        records = field(&done, "records").as_u64().unwrap_or(0),
                        ms = field(&done, "ms").as_u64().unwrap_or(0),
                        "hub history follow arrived"
                    );
                    return;
                }
                Err(error) => {
                    if history_follow_error_is_terminal(&error) || attempt >= HISTORY_FOLLOW_RETRIES
                    {
                        tracing::warn!(
                            session = %session.id,
                            daemon,
                            through_seq,
                            attempt = attempt + 1,
                            "hub history follow failed: {}",
                            error.message
                        );
                        return;
                    }
                    if let Some(delay) = HISTORY_FOLLOW_BACKOFFS.get(attempt) {
                        tokio::time::sleep(*delay).await;
                    }
                }
            }
        }
    }

    /// Runs steps 4–6 of `transfer_history.rs` over the hub: asks `daemon` what pack chunks it
    /// holds (`historyHave`), exports the packed delta locally, and tells `daemon` to pull,
    /// unpack, and install it (`historyInstall`).
    async fn run_hub_history_follow(
        self: &Arc<Self>,
        daemon: &str,
        session: &Arc<Session>,
        through_seq: u64,
    ) -> Result<Value, RpcError> {
        let started = std::time::Instant::now();
        let have = self.ask_hub_history_have(daemon, &session.id).await;
        let export_ask = json!({"throughSeq": through_seq, "have": have});
        let export = crate::qos::off_worker(|| self.transfer_history_export(session, &export_ask))?;
        let export_id = field(&export, "prepareId").as_str().unwrap_or_default().to_owned();
        let root = inside(&transfers_dir(), &export_id)?;
        if let Err(e) = crate::home_fs::write(root.join(super::transfer_pull::TO_HUB), daemon) {
            let _ = crate::home_fs::remove_dir_all(&root);
            return Err(RpcError::internal(format!("transfer: history export: {e}")));
        }
        let installed = self.send_history_install(daemon, &session.id, &export, &root).await;
        let _ = crate::home_fs::remove_dir_all(&root);
        let mut arrived = installed?;
        if let Some(obj) = arrived.as_object_mut() {
            obj.insert("packed".to_owned(), field(&export, "packed").clone());
            obj.insert(
                "ms".to_owned(),
                json!(u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX)),
            );
        }
        Ok(arrived)
    }

    /// Best-effort `historyHave` ask to `daemon`: returns the chunk ids it holds, or an empty list
    /// on any error (the export then sends all chunks).
    async fn ask_hub_history_have(&self, daemon: &str, session_id: &str) -> Value {
        let body = json!({"version": 1, "sessionId": session_id, "historyHave": true});
        let key = format!("hist-have-{session_id}-{}", uuid::Uuid::now_v7());
        let op = crate::mesh_relay_config::MOVE_OP;
        let Ok(Ok(Some(raw))) = self.hub_control(daemon, op, body, key, HISTORY_HAVE_WAIT).await
        else {
            return json!([]);
        };
        serde_json::from_str::<Value>(&raw)
            .ok()
            .and_then(|v| v.get("have").filter(|h| h.is_array()).cloned())
            .unwrap_or_else(|| json!([]))
    }

    /// Sends `historyInstall` for `export` to `daemon`, using `manifestPull` when the manifest
    /// exceeds one hub message and extending `STAGE_WAIT` while pages are actively pulled.
    async fn send_history_install(
        &self,
        daemon: &str,
        session_id: &str,
        export: &Value,
        root: &Path,
    ) -> Result<Value, RpcError> {
        let export_id = field(export, "prepareId").as_str().unwrap_or_default();
        let mut body = json!({
            "version": 1,
            "sessionId": session_id,
            "historyInstall": {"manifest": export},
        });
        if body.to_string().len() > MAX_BODY {
            let reference = write_pulled_manifest(root, export_id, export)?;
            body = json!({
                "version": MANIFEST_PULL_WIRE_VERSION,
                "sessionId": session_id,
                "historyInstall": {"manifestPull": reference},
            });
        }
        let op = crate::mesh_relay_config::MOVE_OP;
        let key = format!("hist-install-{export_id}");
        match self
            .hub_control_with_liveness(
                daemon,
                op,
                body,
                key,
                STAGE_WAIT,
                STAGE_MAX_WAIT,
                Some(root),
            )
            .await?
        {
            Ok(result) => {
                let answer = result
                    .and_then(|r| serde_json::from_str::<Value>(&r).ok())
                    .unwrap_or(Value::Null);
                Ok(answer)
            }
            Err(why) => Err(pull_error("history_refused", why)),
        }
    }

    /// Op `move`, as the control hook runs it: a move, a `stage` of one's prefix, a `listed`
    /// wait, or a `historyHave` / `historyInstall` follow-up.
    pub async fn transfer_pull_op(
        self: &Arc<Self>,
        source: &str,
        source_host: Option<&str>,
        body: &Value,
    ) -> Result<Value, RpcError> {
        if body.get("stage").is_some() {
            return self.transfer_pull_stage(source, source_host, body).await;
        }
        if body.get("listed").is_some() {
            return self.transfer_pull_listed(body).await;
        }
        if body.get("historyHave").is_some() {
            return self.transfer_pull_history_have(body);
        }
        if body.get("historyInstall").is_some() {
            return self.transfer_pull_history_install(source, body).await;
        }
        self.transfer_pull(source, source_host, body).await
    }

    /// Target side of `historyHave`: pack chunks held locally for `body.sessionId`, bounded to fit
    /// safely inside a single hub control ack.
    fn transfer_pull_history_have(&self, body: &Value) -> Result<Value, RpcError> {
        let session_id = field(body, "sessionId").as_str().unwrap_or("");
        let mut answer = self.transfer_history_have(&json!({"sessionId": session_id}))?;
        let budget = MAX_BODY.saturating_sub(4096);
        if answer.to_string().len() > budget
            && let Some(arr) = answer.get_mut("have").and_then(Value::as_array_mut)
        {
            // Each 64-char hex chunk id plus quotes and comma is ~67 bytes.
            let max_items = budget / 72;
            arr.truncate(max_items);
        }
        Ok(answer)
    }

    /// Target side of `historyInstall`: pulls a packed history export from `source`, unpacks and
    /// rewrites it under this daemon's move guard, and installs it into the live chat via
    /// `transfer_history`. Serialized per session and cleans up `in-<stage_id>` on any error or
    /// cancellation via [`StageDirGuard`].
    async fn transfer_pull_history_install(
        self: &Arc<Self>,
        source: &str,
        body: &Value,
    ) -> Result<Value, RpcError> {
        if !supports_history_later() {
            return Err(pull_error(
                "unsupported",
                "this daemon does not support historyLater installs",
            ));
        }
        let install = field(body, "historyInstall");
        let pull = install.get("manifestPull").filter(|p| p.is_object());
        let session_id = field(body, "sessionId").as_str().unwrap_or("");
        let valid_manifest = |manifest: &Value| {
            let export_id = field(manifest, "prepareId").as_str().unwrap_or("");
            let chat_id = field(manifest, "sessionId").as_str().unwrap_or("");
            *field(manifest, "schema") == PREFIX_SCHEMA
                && super::transfer_out::transfer_history::is_packed(manifest)
                && *field(manifest, "historyLater") != true
                && manifest.get("base").is_none_or(|b| b.is_null())
                && export_id.starts_with("pre-")
                && super::transfer::is_plain_id(export_id)
                && super::transfer::is_plain_id(chat_id)
                && chat_id == session_id
        };
        let invalid = || RpcError::invalid_params("move: historyInstall names no packed history");
        let pulled_id = pull.map(|p| field(p, "transferId").as_str().unwrap_or(""));
        if !super::transfer::is_plain_id(session_id)
            || pulled_id.is_some_and(|id| !id.starts_with("pre-"))
            || (pull.is_none() && !valid_manifest(field(install, "manifest")))
        {
            return Err(invalid());
        }
        if !plain_daemon(source) {
            return Err(pull_error("source", "the message names no source daemon"));
        }
        let session = self.resolve(session_id)?;
        let install_lock = history_install_lock(self, &session.id);
        let _install_guard = install_lock.lock().await;
        if session.read_meta(|m| m.moved_to.is_some()) {
            return Err(pull_error("history", "the chat moved away from here"));
        }
        // Check awaited history before dialing or staging: idempotent retries after a lost ack
        // return cleanly, while unsolicited or mismatched installs fail without touching the pack
        // store or dialing the source.
        let inline_after = pull
            .is_none()
            .then(|| field(field(install, "manifest"), "afterSeq").as_u64())
            .flatten();
        let awaited_through = match self.history_following(&session.id) {
            None => {
                if let Some(arrived) = self.history_already_arrived(&session.id, inline_after) {
                    return Ok(arrived);
                }
                return Err(pull_error("history", "this chat awaits no history"));
            }
            Some(pending) => {
                let through = field(&pending, "throughSeq")
                    .as_u64()
                    .ok_or_else(|| pull_error("history", "this chat awaits no history"))?;
                if inline_after.is_some_and(|after| after != through) {
                    return Err(pull_error(
                        "diverged",
                        format!(
                            "the history manifest ends at {inline_after:?}, not awaited seq {through}"
                        ),
                    ));
                }
                through
            }
        };
        let dial = self.transfer_dial().ok_or_else(|| {
            pull_error("no_route", "this daemon has no hub carrier to the source")
        })?;
        let (guard, pages) = tokio::join!(self.hub_move_guard(), dial.open(source));
        let guard = guard?;
        let mut pages = pages.map_err(|e| pull_error("unreachable", e))?;
        let manifest = match pull {
            Some(pull) => pull_manifest(&mut *pages, pull).await?,
            None => field(install, "manifest").clone(),
        };
        let export_id = field(&manifest, "prepareId").as_str().unwrap_or("");
        if !valid_manifest(&manifest) || pulled_id.is_some_and(|id| id != export_id) {
            return Err(invalid());
        }
        let after_seq = field(&manifest, "afterSeq").as_u64();
        if session.read_meta(|m| m.moved_to.is_some()) {
            return Err(pull_error("history", "the chat moved away from here"));
        }
        if self.history_following(&session.id).is_none() {
            if let Some(arrived) = self.history_already_arrived(&session.id, after_seq) {
                return Ok(arrived);
            }
            return Err(pull_error("history", "this chat awaits no history"));
        }
        if after_seq != Some(awaited_through) {
            return Err(pull_error(
                "diverged",
                format!(
                    "the history manifest ends at {after_seq:?}, not awaited seq {awaited_through}"
                ),
            ));
        }
        let staged = self.transfer_stage(&json!({"manifest": manifest}))?;
        let stage_id = field(&staged, "stageId").as_str().unwrap_or_default().to_owned();
        let dir = inside(&transfers_dir(), &format!("in-{stage_id}"))?;
        let mut dir_guard = StageDirGuard::new(dir.clone());
        crate::home_fs::write(dir.join(CONTROL_FILE), guard.control.as_str())
            .map_err(|e| RpcError::internal(format!("transfer: history stage: {e}")))?;
        self.pull_files(&mut *pages, &manifest, export_id, &json!(stage_id), None).await?;
        let finish_ask = json!({"stageId": stage_id});
        crate::qos::off_worker(|| self.transfer_stage_finish(&finish_ask))?;
        let install_ask = json!({"sessionId": session.id, "stageId": stage_id});
        let installed = crate::qos::off_worker(|| self.transfer_history(&session, &install_ask))?;
        dir_guard.disarm();
        Ok(installed)
    }

    /// Checks whether `session_id` already recorded a daemon-authored `history_arrived` event
    /// matching `expected_through` (for idempotent retry after a lost ack).
    fn history_already_arrived(
        &self,
        session_id: &str,
        expected_through: Option<u64>,
    ) -> Option<Value> {
        let mut matched: Option<(u64, u64)> = None;
        let _ = self.store.scan_kinds(session_id, &["history_arrived"], &mut |rec| {
            if rec.dir == "mux" && rec.kind == "history_arrived" {
                let through = field(&rec.msg, "throughSeq").as_u64().unwrap_or(0);
                let records = field(&rec.msg, "records").as_u64().unwrap_or(0);
                if expected_through.is_none_or(|want| want == through) && through > 0 {
                    matched = Some((through, records));
                    return false;
                }
            }
            true
        });
        matched.map(|(through, records)| {
            json!({"sessionId": session_id, "throughSeq": through, "records": records,
                   "alreadyArrived": true})
        })
    }

    /// A prefix staged here from `source`'s prepare: staged under a guard this daemon builds,
    /// its pages read over the circuit. Answers `{stageId, afterSeq, records, pullSteps,
    /// hubHistoryFollow?, historyLater?}`.
    async fn transfer_pull_stage(
        self: &Arc<Self>,
        source: &str,
        source_host: Option<&str>,
        body: &Value,
    ) -> Result<Value, RpcError> {
        let stage = field(body, "stage");
        let pull = stage.get("manifestPull").filter(|p| p.is_object());
        let plain_prefix = |manifest: &Value| {
            let prepare_id = field(manifest, "prepareId").as_str().unwrap_or("");
            let session_id = field(manifest, "sessionId").as_str().unwrap_or("");
            *field(manifest, "schema") == PREFIX_SCHEMA
                && prepare_id.starts_with("pre-")
                && super::transfer::is_plain_id(prepare_id)
                && super::transfer::is_plain_id(session_id)
                && session_id == field(body, "sessionId").as_str().unwrap_or("")
                && manifest.get("base").is_none_or(|b| b.is_null())
        };
        let unplain = || RpcError::invalid_params("move: the stage names no plain prefix");
        let pulled_id = pull.map(|p| field(p, "transferId").as_str().unwrap_or(""));
        if pulled_id.is_some_and(|id| !id.starts_with("pre-"))
            || (pull.is_none() && !plain_prefix(field(stage, "manifest")))
        {
            return Err(unplain());
        }
        if !plain_daemon(source) {
            return Err(pull_error("source", "the message names no source daemon"));
        }
        if pull.is_none()
            && *field(field(stage, "manifest"), "historyLater") == true
            && !supports_history_later()
        {
            return Err(pull_error(
                "unsupported",
                "this daemon does not support historyLater stages",
            ));
        }
        let mut steps = super::transfer_out::transfer_live::MoveSteps::new("stage_pull");
        let dial = self.transfer_dial().ok_or_else(|| {
            pull_error("no_route", "this daemon has no hub carrier to the source")
        })?;
        // The guard (this daemon's roots) and the circuit to the source (hub round trips) need
        // nothing of each other: built at once, the stage waits for the slower only.
        let (guard, pages) = tokio::join!(self.hub_move_guard(), dial.open(source));
        let guard = guard?;
        let mut pages = pages.map_err(|e| pull_error("unreachable", e))?;
        steps.step("dial");
        let manifest = match pull {
            Some(pull) => pull_manifest(&mut *pages, pull).await?,
            None => field(stage, "manifest").clone(),
        };
        steps.step("manifest");
        let prepare_id = field(&manifest, "prepareId").as_str().unwrap_or("");
        if !plain_prefix(&manifest) || pulled_id.is_some_and(|id| id != prepare_id) {
            return Err(unplain());
        }
        let history_later = *field(&manifest, "historyLater") == true;
        if history_later && !supports_history_later() {
            return Err(pull_error(
                "unsupported",
                "this daemon does not support historyLater stages",
            ));
        }
        let staged = self.transfer_stage(&json!({"manifest": manifest}))?;
        steps.step("stage");
        let stage_id = field(&staged, "stageId").as_str().unwrap_or_default().to_owned();
        let dir = inside(&transfers_dir(), &format!("in-{stage_id}"))?;
        let mut dir_guard = StageDirGuard::new(dir.clone());
        crate::home_fs::write(dir.join(CONTROL_FILE), guard.control.as_str())
            .map_err(|e| RpcError::internal(format!("transfer: stage: {e}")))?;
        self.pull_files(&mut *pages, &manifest, prepare_id, &json!(stage_id), None).await?;
        steps.step("pages");
        let finish_ask = json!({"stageId": stage_id});
        let mut finished = crate::qos::off_worker(|| self.transfer_stage_finish(&finish_ask))?;
        steps.step("finish");
        // The target's own split, carried back in the answer to the source's `steps`, so a
        // move's `precopySteps` names where a slow pre-copy went on either machine.
        if let Some(out) = finished.as_object_mut() {
            out.insert("pullSteps".to_owned(), steps.split());
            if supports_history_later() {
                out.insert("hubHistoryFollow".to_owned(), json!(true));
            }
            if history_later {
                out.insert("historyLater".to_owned(), json!(true));
            }
        }
        // Only disarm once the stage is complete and ready to park for the move.
        dir_guard.disarm();
        // The circuit stays open, parked for the move's control (`transfer_park.rs`).
        let session_id = field(body, "sessionId").as_str().unwrap_or_default().to_owned();
        let park = Arc::clone(self).park_for_move(
            pages,
            source.to_owned(),
            source_host.map(str::to_owned),
            prepare_id.to_owned(),
            stage_id,
            session_id,
        );
        self.scope.spawn_until_cancelled("transfer-park", park);
        Ok(finished)
    }
}

/// The control a stage's records were rewritten for, as its folder notes it.
pub(super) fn stage_control(dir: &Path) -> Option<Control> {
    let text = std::fs::read_to_string(dir.join(CONTROL_FILE)).ok()?;
    [Control::Peer, Control::Web].into_iter().find(|c| c.as_str() == text.trim())
}

/// `v[k]` without the indexing lint: Null when absent.
fn field<'a>(v: &'a Value, k: &str) -> &'a Value {
    v.get(k).unwrap_or(&Value::Null)
}
