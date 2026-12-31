//! Control-plane hub messaging, `moveOut`, and machine resolution for [`super`] (`transfer_pull.rs`).

use super::*;

/// How long one hub receipt read waits.
// timeout: one hub receipt long-poll slice inside the outer deadline loop; not a total timeout.
pub(super) const ANSWER_WAIT: std::time::Duration = std::time::Duration::from_secs(25);
/// How long the source's watch waits for a `move_forget` answer.
const FORGET_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

impl Hub {
    /// One control message to the daemon `daemon` through the hub, and its answer: `Ok(Ok(result))`
    /// delivered, `Ok(Err(why))` refused, `Err` when it was not answered within `wait`.
    pub(in crate::hub) async fn hub_control(
        &self,
        daemon: &str,
        op: &str,
        body: Value,
        key: String,
        wait: std::time::Duration,
    ) -> Result<Result<Option<String>, String>, RpcError> {
        self.hub_control_with_liveness(daemon, op, body, key, wait, wait, None).await
    }

    /// [`Self::hub_control`], extending the inactivity deadline by `inactivity_wait` (up to
    /// `max_wait` overall) whenever `activity_dir` records fresh transfer activity (such as pages
    /// being pulled by the target over the circuit). Active large transfers are not guillotined by
    /// a fixed wall-clock cap, while genuinely stalled transfers still time out after
    /// `inactivity_wait`.
    #[allow(clippy::too_many_arguments)]
    pub(in crate::hub) async fn hub_control_with_liveness(
        &self,
        daemon: &str,
        op: &str,
        body: Value,
        key: String,
        inactivity_wait: std::time::Duration,
        max_wait: std::time::Duration,
        activity_dir: Option<&Path>,
    ) -> Result<Result<Option<String>, String>, RpcError> {
        use crate::mesh::{Kind, Mode, OutMessage, Sender, Target};
        let mesh = self
            .mesh
            .get()
            .ok_or_else(|| pull_error("no_hub", "this daemon is not joined to a team hub"))?;
        let message = OutMessage {
            to: Target { daemon_id: Some(daemon.to_owned()), ..Target::default() },
            from: Sender { host: Some(crate::pairing::machine_name()), ..Sender::default() },
            kind: Kind::Control,
            op: Some(op.to_owned()),
            body: body.to_string(),
            mode: Mode::Now,
            idempotency_key: key,
        };
        let hub_error = |e: crate::mesh::HubError| {
            pull_error("hub", e.message.clone()).with_data(json!({"code": e.code}))
        };
        // A hub outage inside `wait` is ridden out, not the move's failure: the send carries its
        // idempotency key, so a send the hub took before a lost answer is one message.
        let started = tokio::time::Instant::now();
        let hard_deadline = started + max_wait.max(inactivity_wait);
        let mut deadline = (started + inactivity_wait).min(hard_deadline);
        let mut last_seen = activity_dir.and_then(super::transfer_watch::last_activity);
        // So is a hub that briefly lists no `daemon` (a late heartbeat): it was resolved before
        // this. Still unlisted past that, and provably never queued, the control is refused here,
        // so the caller ends the move now instead of leaving the chat frozen for its lease.
        let mut receipt =
            match crate::mesh_retry::ride_out_listing(deadline, || mesh.send(&message)).await {
                Ok(receipt) => receipt,
                Err(u) if u.nothing_held && crate::mesh_retry::unlisted(&u.error) => {
                    return Err(unlisted_refusal(daemon, op, &u.error));
                }
                Err(u) => return Err(hub_error(u.error)),
            };
        loop {
            match receipt.state.as_str() {
                "delivered" => return Ok(Ok(receipt.result)),
                "refused" => {
                    return Ok(Err(receipt.detail.unwrap_or_else(|| "refused".into())));
                }
                "expired" => break,
                _ => {}
            }
            if let Some(dir) = activity_dir
                && let Some(seen) = super::transfer_watch::last_activity(dir)
                && last_seen.is_none_or(|prev| seen > prev)
            {
                last_seen = Some(seen);
                deadline = (tokio::time::Instant::now() + inactivity_wait).min(hard_deadline);
            }
            let left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if left.is_zero() {
                break;
            }
            let id = receipt.message_id.clone();
            receipt = crate::mesh_retry::ride_out(false, deadline, || {
                let left = deadline.saturating_duration_since(tokio::time::Instant::now());
                mesh.answer(&id, left.min(ANSWER_WAIT))
            })
            .await
            .map_err(hub_error)?;
        }
        Err(unanswered(daemon, op))
    }

    /// The source's watch asks the hub target `daemon` to give the move up: whether the chat
    /// landed there, or that the hub knows the machine is gone (its credential revoked, so it
    /// can never answer); `Unknown` when it cannot say.
    pub(in crate::hub) async fn ask_hub_forget(
        &self,
        daemon: &str,
        session_id: &str,
        transfer_id: &str,
    ) -> super::transfer_watch::TargetSays {
        use super::transfer_watch::TargetSays;
        let body = json!({"version": 1, "transferId": transfer_id, "sessionId": session_id});
        // A new key each ask: the hub answers a key it saw with that first message's receipt, so
        // one forget that expired (the target offline, the hub down) read "expired" at every
        // later lease and the chat stayed frozen for good (the 2026-11-29 ring: one move
        // undecided 2 h, every later move refused "being moved already", every send lost). The
        // target's forget is idempotent (a mark and a scan), so asking again is safe.
        let key = format!("forget-{transfer_id}-{}", uuid::Uuid::now_v7());
        let op = crate::mesh_relay_config::MOVE_FORGET_OP;
        match self.hub_control(daemon, op, body, key, FORGET_WAIT).await {
            Ok(Ok(Some(result))) => serde_json::from_str::<Value>(&result)
                .ok()
                .and_then(|v| v.get("landed").and_then(Value::as_bool))
                .map_or(TargetSays::Unknown, TargetSays::landed),
            Err(e) if target_deleted(&e) => TargetSays::Deleted,
            _ => TargetSays::Unknown,
        }
    }

    pub(super) async fn transfer_hub_move_out(&self, params: &Value) -> Result<Value, RpcError> {
        let source = params
            .get("moveOut")
            .and_then(Value::as_str)
            .filter(|id| plain_daemon(id))
            .ok_or_else(|| RpcError::invalid_params("move_out needs the holder's daemon id"))?;
        let args = crate::mesh_control::MoveOutParams::parse(params.clone(), "moveOut")
            .map_err(RpcError::invalid_params)?;
        let turn_wait = if args.after_turn { args.timeout_secs } else { 0 };
        let mut body = json!(args);
        body.set("version", json!(1));
        if body.to_string().len() > 64 * 1024 {
            return Err(pull_error("size", "the move_out control body is too large"));
        }
        let key = format!("move-out-{}", uuid::Uuid::now_v7());
        // `timeoutSecs` covers the optional after-turn wait. Leave the normal transfer budget in
        // addition to it, saturating so a malformed huge value cannot wrap.
        let wait = MOVE_WAIT
            .saturating_add(super::transfer_hub_precopy::STAGE_WAIT)
            .saturating_add(std::time::Duration::from_secs(turn_wait));
        if let Some(asked) = super::transfer_move_out::first(self, source, &body, wait).await {
            return asked; // over the pair's circuit: no hub legs, no relay inbox poll
        }
        match self
            .hub_control(source, crate::mesh_relay_config::MOVE_OUT_OP, body, key, wait)
            .await?
        {
            Ok(Some(result)) => serde_json::from_str(&result)
                .map_err(|e| pull_error("answer", format!("move_out returned invalid JSON: {e}"))),
            Ok(None) => Err(pull_error("unknown", "the source did not answer the move_out")),
            Err(why) => Err(pull_error("refused", format!("the source refused move_out: {why}"))
                .with_data(json!({"refused": true, "detail": why}))),
        }
    }

    #[cfg(feature = "hub-carrier")]
    pub(super) async fn resolve_hub_machine(&self, name: &str) -> Result<Value, RpcError> {
        // An unread list waits for its read while a mesh relay runs here, asking for a heartbeat
        // (a book read follows each one the hub takes), however long ago this daemon started: a
        // first read that took past 20 s after a restart (one read alone may take 20 s,
        // `BOOK_READ_BUDGET`) refused every later move at once until a read landed (a drain,
        // 2026-11-30 10:52Z: 33 moves "has not read the team hub's machine list"). With no
        // relay past its first seconds the list is never read, so a local PARENT/CHILD key
        // (`session_move_hub::holder`) is answered at once.
        let relay = self.mesh_beat.lock().unwrap_or_else(|e| e.into_inner()).upgrade();
        let machines = match relay {
            Some(beat) => {
                let read = self.mesh_book_machines_once_read(FIRST_BOOK_READ_WAIT);
                tokio::pin!(read);
                // The beat is a nudge; only the read answers.
                tokio::select! {
                    biased;
                    m = &mut read => m,
                    () = beat.now(FIRST_BOOK_READ_WAIT) => read.await,
                }
            }
            // A just-started daemon whose relay is not up yet still waits for it, the rest of
            // the window since it started.
            None => {
                let age =
                    std::time::Duration::from_millis(now_ms().saturating_sub(self.started_at));
                self.mesh_book_machines_once_read(FIRST_BOOK_READ_WAIT.saturating_sub(age)).await
            }
        };
        let Some(mut machines) = machines else {
            return Err(RpcError::not_found(format!(
                "{name}: this daemon has not read the team hub's machine list since it started \
                 (is the mesh relay on? a move waits up to {} s for the first read)",
                FIRST_BOOK_READ_WAIT.as_secs()
            )));
        };
        // A name the list lacks while the hub is failing (a 503 `mesh.unavailable`, no answer) is
        // not a name the hub does not list: the list is the last one read, and the machine may be
        // in the next. Look again a few times, within `HUB_RETRY_WAITS` in all (a move's round
        // trip is 5 s); the last-known list answers a hit at any try.
        let mut tries = HUB_RETRY_WAITS.iter();
        loop {
            let found = machines
                .into_iter()
                .find(|(key, host)| key == name || host.eq_ignore_ascii_case(name));
            if let Some((key, host)) = found {
                return Ok(json!({"daemonId": key, "host": host}));
            }
            let Some(why) = self.mesh_hub_failure() else {
                // A healthy hub's last read is still a past one: a target that restarted or
                // joined since is listed by the next, and one a read dropped a moment ago (a hub
                // stall past the row TTL, 2026-12-01 04:48Z) by a read after its heartbeat
                // backoff. Ask before the verdict (`mesh_book_find_settled`).
                let within = RELIST_WAIT.max(super::mesh_book::DROPPED_RELIST_WAIT);
                if let Some((key, host)) = self.mesh_book_find_settled(name, true, within).await {
                    return Ok(json!({"daemonId": key, "host": host}));
                }
                return Err(RpcError::not_found(format!(
                    "{name} is not one of your machines the team hub lists"
                )));
            };
            let Some(pause) = tries.next() else {
                return Err(RpcError::new(
                    -32000,
                    format!(
                        "{HUB_UNAVAILABLE}: {name} is not in the last machine list read, and the \
                         hub could not be asked again ({why}); this is not a verdict that {name} \
                         is unknown, run the move again"
                    ),
                )
                .with_data(json!({"reason": "hub_unavailable", "retryable": true})));
            };
            tokio::time::sleep(*pause).await;
            machines = self.mesh_book_machines();
        }
    }

    #[cfg(not(feature = "hub-carrier"))]
    pub(super) async fn resolve_hub_machine(&self, name: &str) -> Result<Value, RpcError> {
        Err(RpcError::not_found(format!("{name}: this build has no hub carrier")))
    }
}

/// How long `resolve` waits for the first read of the hub book while a mesh relay runs: a
/// heartbeat, then a read of at most 20 s (`server/mesh_relay.rs` `BOOK_READ_BUDGET`), with room.
#[cfg(feature = "hub-carrier")]
const FIRST_BOOK_READ_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// How long `resolve` waits, on a miss in a healthy hub's last read, for a fresh read that may
/// list the target: one heartbeat asked for, then a read of at most 20 s (`BOOK_READ_BUDGET`).
#[cfg(feature = "hub-carrier")]
// timeout: one re-read of the hub book before "not listed"; not a retry loop.
const RELIST_WAIT: std::time::Duration = std::time::Duration::from_secs(25);

/// What `resolve` says when the hub is failing and the machine is not in the last list read.
/// `session move` words its error from it, not as "the hub does not list it".
pub(crate) const HUB_UNAVAILABLE: &str = "the team hub is unavailable";

/// The waits between `resolve`'s looks at the list while the hub fails: 3 looks over 2 s.
#[cfg(feature = "hub-carrier")]
const HUB_RETRY_WAITS: [std::time::Duration; 2] =
    // timeout: pauses between list reads while the hub fails, not a deadline; after them `resolve` answers the hub is unavailable.
    [std::time::Duration::from_millis(500), std::time::Duration::from_millis(1500)];
