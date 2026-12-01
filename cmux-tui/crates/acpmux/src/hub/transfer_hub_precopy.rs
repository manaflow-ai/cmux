//! Part of `Hub`; see `hub/mod.rs`. Pre-copy (`transfer_precopy.rs`) for a chat moved through the
//! team hub (`transfer_pull.rs`), so the freeze moves only the log's tail over the circuit.
//!
//! 1. The client asks its source daemon `_acpmux/transfer_hub {sessionId, stage: {daemon}}`
//!    ([`Hub::transfer_hub_stage`]): the source runs `transfer_prepare`, notes the target in the
//!    prepare's `to-hub` (so only that machine may read its pages) and sends mesh control op
//!    `move` with body `{version: 1, sessionId, stage: {manifest}}`, `manifest` the prepare's
//!    answer. It answers `{prepareId, afterSeq, stageId}`; with `prepare` in place of `stage`,
//!    only the prepare, noted, is made (no message goes out).
//! 2. On the target the control hook admits it as it admits a `move`, and
//!    [`Hub::transfer_pull_op`] runs [`Hub::transfer_pull_stage`] as a local actor: the stage
//!    (`transfer_stage`), the prepare's pages read from the source through the same circuit as a
//!    move's, `transfer_stage_finish`. Its answer is the `stageId`. The circuit stays open,
//!    parked for the move's control (`transfer_park.rs`).
//! 3. The client begins with `prepareId`/`afterSeq` and sends `move` with the `stageId`; the
//!    target imports on top of the stage. A `transfer.unstaged` refusal is for the client to
//!    redo in full.
//!
//! A prefix whose manifest is past one hub message goes as version 2 with
//! `stage: {manifestPull}` in place of `stage: {manifest}`, the manifest written into the
//! prepare's folder for the target to read over the circuit, as a move's
//! (`transfer_pull.rs`, [`super::transfer_pull::pull_manifest`]).
//!
//! A target that is too old to stage refuses the body (it has no `manifest`): no pre-copy, and
//! the move is whole. A hub move is guarded (`peer` control, this daemon's roots), so the staged
//! prefix goes through the guard's per-record rewrite as it is staged (`control` file of the
//! stage, `guarded_record`), and only a receive under that same control takes it.
//! TODO: a chat coming back does not send only the delta (`transfer_base`) over the hub: a
//! guarded stage rewrites every line, so the target's own copy cannot stand in for a base.

use super::transfer_out::transfer_precopy::PREFIX_SCHEMA;
use super::transfer_out::{inside, transfers_dir};
use super::transfer_pull::{
    MANIFEST_PULL_WIRE_VERSION, MAX_BODY, plain_daemon, pull_error, pull_manifest,
    write_pulled_manifest,
};
use super::*;

/// How long the source waits for the target to stage a prefix.
pub(super) const STAGE_WAIT: std::time::Duration = std::time::Duration::from_secs(120);

/// The file in a stage's folder naming the control its records were rewritten for.
pub(super) const CONTROL_FILE: &str = "control";

impl Hub {
    /// `_acpmux/transfer_hub` with `stage` or `prepare` ([module docs](self)).
    pub(super) async fn transfer_hub_stage(
        self: &Arc<Self>,
        params: &Value,
    ) -> Result<Value, RpcError> {
        let staging = params.get("stage").filter(|s| s.is_object());
        let named = staging.or_else(|| params.get("prepare")).filter(|s| s.is_object());
        let daemon = named.and_then(|s| s["daemon"].as_str()).unwrap_or("");
        if !plain_daemon(daemon) {
            return Err(RpcError::invalid_params("transfer: a stage names a hub `daemon`"));
        }
        let session =
            self.resolve(params.get("sessionId").and_then(Value::as_str).unwrap_or(""))?;
        let mut steps = super::transfer_out::transfer_live::MoveSteps::new("stage_send");
        let prepared = self.transfer_prepare(&session, None, None)?;
        steps.step("prepare");
        let prepare_id = field(&prepared, "prepareId").as_str().unwrap_or_default().to_owned();
        let root = inside(&transfers_dir(), &prepare_id)?;
        let noted = crate::home_fs::write(root.join(super::transfer_pull::TO_HUB), daemon);
        if let Err(e) = noted {
            let _ = crate::home_fs::remove_dir_all(&root);
            return Err(RpcError::internal(format!("transfer: prepare: {e}")));
        }
        if staging.is_none() {
            return Ok(prepared);
        }
        let staged = self.send_stage(daemon, &session.id, &prepared).await;
        if staged.is_err() {
            let _ = crate::home_fs::remove_dir_all(&root);
        }
        let (stage_id, target) = staged?;
        steps.step("control");
        let mut split = steps.split();
        if let (Some(out), Some(target)) = (split.as_object_mut(), target) {
            out.insert("target".to_owned(), target);
        }
        Ok(json!({"prepareId": prepare_id, "afterSeq": field(&prepared, "afterSeq"),
                  "stageId": stage_id, "steps": split}))
    }

    /// Op `move` with a `stage` to `daemon`: the `stageId` it answers, and the target's own
    /// `pullSteps` when it sends them.
    async fn send_stage(
        &self,
        daemon: &str,
        session_id: &str,
        prepared: &Value,
    ) -> Result<(String, Option<Value>), RpcError> {
        let prepare_id = prepared["prepareId"].as_str().unwrap_or_default();
        let mut body =
            json!({"version": 1, "sessionId": session_id, "stage": {"manifest": prepared}});
        if body.to_string().len() > MAX_BODY {
            // Past one hub message: the target pulls the manifest from the prepare's folder.
            let dir = inside(&transfers_dir(), prepare_id)?;
            let reference = write_pulled_manifest(&dir, prepare_id, prepared)?;
            body = json!({"version": MANIFEST_PULL_WIRE_VERSION, "sessionId": session_id,
                          "stage": {"manifestPull": reference}});
        }
        let op = crate::mesh_relay_config::MOVE_OP;
        let key = format!("stage-{prepare_id}");
        // The target tells the stage over its circuit too (`transfer_park.rs`
        // `staged_over_circuit`) as the control hook answers the hub: whichever comes first.
        let asked = tokio::select! {
            biased;
            told = super::transfer_park::staged_over_circuit(prepare_id, daemon) => {
                let stage_id = field(&told, "stageId").as_str().unwrap_or_default().to_owned();
                let mut target = told.get("pullSteps").filter(|s| s.is_object()).cloned();
                if let Some(out) = target.as_mut().and_then(Value::as_object_mut) {
                    out.insert("via".to_owned(), json!("circuit"));
                }
                return Ok((stage_id, target));
            }
            asked = self.hub_control(daemon, op, body, key, STAGE_WAIT) => asked,
        };
        match asked? {
            Ok(result) => {
                let answer = result.and_then(|r| serde_json::from_str::<Value>(&r).ok());
                let answer = answer.unwrap_or(Value::Null);
                let stage_id = field(&answer, "stageId").as_str().map(str::to_owned);
                let stage_id = stage_id
                    .ok_or_else(|| pull_error("stage", "the target answered no stageId"))?;
                Ok((stage_id, answer.get("pullSteps").filter(|s| s.is_object()).cloned()))
            }
            Err(why) => Err(pull_error("stage_refused", why)),
        }
    }

    /// Op `move`, as the control hook runs it: a move, or a `stage` of one's prefix.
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
        self.transfer_pull(source, source_host, body).await
    }

    /// A prefix staged here from `source`'s prepare: staged under a guard this daemon builds,
    /// its pages read over the circuit. Answers `{stageId, afterSeq, records}`.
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
                && session_id == body["sessionId"].as_str().unwrap_or("")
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
        let staged = self.transfer_stage(&json!({"manifest": manifest}))?;
        steps.step("stage");
        let stage_id = field(&staged, "stageId").as_str().unwrap_or_default().to_owned();
        let dir = inside(&transfers_dir(), &format!("in-{stage_id}"))?;
        let filled = async {
            crate::home_fs::write(dir.join(CONTROL_FILE), guard.control.as_str())
                .map_err(|e| RpcError::internal(format!("transfer: stage: {e}")))?;
            self.pull_files(&mut *pages, &manifest, prepare_id, &json!(stage_id), None).await?;
            steps.step("pages");
            let mut finished = self.transfer_stage_finish(&json!({"stageId": stage_id}))?;
            steps.step("finish");
            // The target's own split, carried back in the answer to the source's `steps`, so a
            // move's `precopySteps` names where a slow pre-copy went on either machine.
            if let Some(out) = finished.as_object_mut() {
                out.insert("pullSteps".to_owned(), steps.split());
            }
            Ok(finished)
        }
        .await;
        if filled.is_err() {
            let _ = crate::home_fs::remove_dir_all(&dir);
            return filled;
        }
        // The circuit stays open, parked for the move's control (`transfer_park.rs`). Before it
        // parks, it tells the source the stage (`staged`), which then needs no hub legs: the
        // same answer as the hub's, sent beside it, so neither waits on the other.
        let session_id = body["sessionId"].as_str().unwrap_or_default().to_owned();
        let pull_steps = filled.as_ref().ok().and_then(|f| f.get("pullSteps")).cloned();
        let told = json!({"transferId": prepare_id, "stageId": stage_id,
                          "pullSteps": pull_steps.unwrap_or(Value::Null)});
        let hub = Arc::clone(self);
        let (source, source_host) = (source.to_owned(), source_host.map(str::to_owned));
        let prepare_id = prepare_id.to_owned();
        let park = async move {
            tell_staged(&mut *pages, told).await;
            hub.park_for_move(pages, source, source_host, prepare_id, stage_id, session_id).await
        };
        self.scope.spawn_until_cancelled("transfer-park", park);
        filled
    }
}

/// The target's `staged {transferId, stageId, pullSteps}` over the stage's circuit, so the
/// source has the stage without the hub's legs (`transfer_park.rs` `note_staged`). A source
/// before it refuses the method, and takes the hub's answer as before.
pub(super) async fn tell_staged(pages: &mut dyn super::transfer_pull::PageSource, told: Value) {
    if let Err(e) = pages.call("staged", told).await {
        tracing::debug!("a stage told over its circuit: {}", e.message);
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
