//! Signing in enrolls this machine (`cli/cloud_join/enroll.rs`), asked by the local app on its
//! acpmux line: `_acpmux/machine_enroll` on sign-in, `_acpmux/machine_leave_if_auto` on sign-out.
//! The daemon runs the enroll itself so the mesh relay starts live when the machine joins, with
//! no restart (a never-joined daemon started none). The access token arrives in the request's
//! params on the local socket only, and goes only into the hub requests: never a log line.
//!
//! Every change of the join on this daemon (the start's leave and relay, an enroll, a leave,
//! shutdown) holds `Hub::join_transition` throughout, and reads config.json's relay once it
//! holds it: none starts or stops a relay on what it read before another changed the join.

use std::future::Future;
use std::sync::Arc;

use futures::future::BoxFuture;
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::{Conn, Origin};
use crate::cli::cloud_join::{EnrollOutcome, EnrollRequest, LeaveOutcome};
use crate::hub::Hub;
use crate::mesh_http::MeshRelayConfig;
use crate::no_panic::LockExt;
use crate::rpc::RpcError;

/// The local app's socket only: never a peer, a phone or a web page. And only the person
/// (`hub/person.rs`): a local shell or agent may neither leave this machine's join nor enroll it
/// with a token and user id it chose, so a connection that did not prove the person is refused
/// with the declared `permission.person_required`.
pub(super) fn local(conn: &Conn, method: &str) -> Result<(), RpcError> {
    if conn.origin != Origin::Local || conn.origin.web_class() {
        return Err(RpcError::method_not_found(&format!("{method} (local socket only)")));
    }
    if !conn.is_person() {
        return Err(crate::hub::person::person_required(match method {
            crate::rpc::method::MUX_MACHINE_ENROLL | crate::rpc::method::MUX_MACHINE_SIGNED_IN => {
                "enrolling this machine in cmux Cloud"
            }
            _ => "removing this machine from cmux Cloud",
        }));
    }
    Ok(())
}

/// `_acpmux/machine_enroll {accessToken, hub?, userId?, buildTag?}` -> `{outcome, relay?}`.
pub(super) async fn enroll(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    local(conn, crate::rpc::method::MUX_MACHINE_ENROLL)?;
    let access = params
        .get("accessToken")
        .and_then(Value::as_str)
        .filter(|token| !token.trim().is_empty())
        .map(|token| Zeroizing::new(token.trim().to_owned()))
        .ok_or_else(|| RpcError::invalid_params("accessToken is required"))?;
    let text = |key: &str| {
        params.get(key).and_then(Value::as_str).filter(|v| !v.trim().is_empty()).map(str::to_owned)
    };
    let request =
        EnrollRequest { hub: text("hub"), user_id: text("userId"), build_tag: text("buildTag") };
    let (outcome, relay) =
        enroll_transition(hub, crate::cli::cloud_join::enroll_self(request, access), || {
            relay_on_disk(hub)
        })
        .await;
    Ok(json!({"outcome": outcome, "relay": relay}))
}

/// `_acpmux/machine_join_apply {}` -> `{applied, relay, carrier, vault, syncs}`: the join
/// `acpmux host join` wrote to config.json while this daemon ran, taken live (`acpmux host join
/// --apply`). The Cloud's mesh enroll (cmux-platform `MeshEnroll.ts`) joins a machine seconds
/// after its claim, while a person's chat starts there; it restarted the daemon for the join,
/// which cut that start's link and agent ("didn't connect", cmuxterm-hq 2026-12-03). Now it asks
/// this first.
///
/// It does what a restart's start does with the join: the relay and the hub carrier
/// (`at_start`), the vault pull before the next agent spawns (`hub/startup.rs`
/// `prepare_spawns`), and the fleet memory and artifacts syncs (`run_after_startup`), each of
/// which read the join once at start. `applied` is true only when the relay runs and, in a build
/// with the hub carrier, the carrier serves: anything less and the caller restarts as before.
///
/// The local socket only, any local client: it starts nothing config.json's join does not
/// already name, which the daemon's next start would start the same way. It never stops a join:
/// with no join on disk, or a sign-out's leave pending, it answers `applied: false`.
pub(super) async fn join_apply(hub: &Arc<Hub>, conn: &Conn) -> Result<Value, RpcError> {
    if conn.origin != Origin::Local || conn.origin.web_class() {
        return Err(RpcError::method_not_found(&format!(
            "{} (local socket only)",
            crate::rpc::method::MUX_MACHINE_JOIN_APPLY
        )));
    }
    let (relay_runs, relay) =
        apply_join_on_disk(hub, crate::cli::cloud_join::leave_pending, || relay_on_disk(hub)).await;
    let carrier = carrier_serving(hub);
    let applied = join_applied(relay_runs, carrier);
    let (vault, syncs) =
        if applied { after_join_applied(hub).await } else { ("not_applied", false) };
    tracing::info!(applied, relay, carrier, vault, syncs, "join taken live, with no restart");
    Ok(
        json!({"applied": applied, "relay": relay, "carrier": carrier, "vault": vault, "syncs": syncs}),
    )
}

/// Whether a live join stands in for a restart: the relay runs, and so does the hub carrier in a
/// build that has one. A relay with no carrier leaves the machine unreachable over the hub, which
/// the restart would have fixed, so the caller must restart.
fn join_applied(relay_runs: bool, carrier: bool) -> bool {
    relay_runs && (carrier || !cfg!(feature = "hub-carrier"))
}

/// Whether the hub carrier serves now.
#[cfg(feature = "hub-carrier")]
fn carrier_serving(hub: &Hub) -> bool {
    hub.hub_carrier_serve.lock_or_recover().is_some()
}

#[cfg(not(feature = "hub-carrier"))]
fn carrier_serving(_hub: &Hub) -> bool {
    false
}

/// How long the apply's answer waits on the vault pull; a slower pull goes on behind it and
/// loads its values for the spawns after it (the start's own wait is `vault::INITIAL_WAIT`, 5 s).
/// Under the Cloud's apply deadline (`MeshEnroll.ts` `MESH_APPLY_TIMEOUT_S`).
const APPLY_VAULT_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

/// What a restart's start does for a join beyond the relay and carrier, done live: the vault's
/// pull (a daemon that started unjoined found `not_joined` and next asks in `vault::EVERY`,
/// 15 minutes), and the memory and artifacts syncs (each returned at start, unjoined). Answers
/// the pull's state (`pulled`, `failed` or `pending`) and whether the syncs started here.
async fn after_join_applied(hub: &Arc<Hub>) -> (&'static str, bool) {
    let syncs = hub.start_join_syncs();
    // task-owner: the pull; it ends with its pull, after the answer when it is slow.
    let pull = tokio::spawn(crate::vault::pull_now());
    let vault = match tokio::time::timeout(APPLY_VAULT_WAIT, pull).await {
        Ok(Ok((_, Ok(_)))) => "pulled",
        Ok(Ok((_, Err(failure)))) => {
            tracing::warn!(code = %failure.code, "vault pull after a live join failed");
            "failed"
        }
        Ok(Err(_)) => "failed",
        Err(_) => "pending",
    };
    (vault, syncs)
}

/// [`join_apply`]'s change, with the join transition held: unless a sign-out's leave is
/// `pending`, the relay config.json names now (`on_disk`), started or replaced when it is not the
/// one running, then the hub carrier on it. Answers whether the relay runs now, and its state.
async fn apply_join_on_disk<D: Future<Output = Option<MeshRelayConfig>>>(
    hub: &Arc<Hub>,
    pending: impl FnOnce() -> bool,
    on_disk: impl FnOnce() -> D,
) -> (bool, &'static str) {
    let _join = hub.join_transition.lock().await;
    if pending() {
        return (false, "leave_pending");
    }
    let Some(relay) = on_disk().await else { return (false, "off") };
    // A same-hub rejoin with an unchanged meshRelay reads as no change and keeps the running
    // carrier; a join to another hub or credential replaces both.
    let replaced = hub.config.read().await.mesh_relay.as_ref() != Some(&relay);
    // A new join's carrier never keeps the last join's registration (`enroll_transition_with`).
    if replaced {
        stop_carrier(hub);
    }
    let state = reconcile_relay(hub, Some(relay), replaced).await;
    start_carrier(hub, carrier_websocket(hub)).await;
    (state != "off", state)
}

/// A sign-in's enroll (`enroll`) with the join transition held, then the relay as config.json
/// says once it is done (`on_disk`), and the hub carrier on that join. A sign-in that joins or
/// keeps the join (`machine_enroll`, `machine_signed_in`: person steps from the app here) opens
/// the consent enrollment window, which pins this Mac's own app key with no ask and turns its
/// peers' reported keys into asks (`consent_grant_service::enrolled`). A machine joined before
/// this shipped pins its own key at the app's next sign-in.
pub(super) async fn enroll_transition<D: Future<Output = Option<MeshRelayConfig>>>(
    hub: &Arc<Hub>,
    enroll: impl Future<Output = EnrollOutcome>,
    on_disk: impl FnOnce() -> D,
) -> (EnrollOutcome, Option<&'static str>) {
    let done =
        enroll_transition_with(hub, enroll, on_disk, |hub: Arc<Hub>| -> BoxFuture<'static, ()> {
            Box::pin(async move { start_carrier(&hub, carrier_websocket(&hub)).await })
        })
        .await;
    // Unit tests' hubs share the OS account's consent store; they never open its window.
    #[cfg(all(feature = "hub-carrier", not(test)))]
    if matches!(done.0, EnrollOutcome::Joined | EnrollOutcome::AlreadyJoined) {
        crate::consent_grant_service::enrolled(hub);
    }
    done
}

/// [`enroll_transition`] with the carrier's start (`carrier`; tests put their own).
async fn enroll_transition_with<D: Future<Output = Option<MeshRelayConfig>>>(
    hub: &Arc<Hub>,
    enroll: impl Future<Output = EnrollOutcome>,
    on_disk: impl FnOnce() -> D,
    carrier: impl FnOnce(Arc<Hub>) -> BoxFuture<'static, ()>,
) -> (EnrollOutcome, Option<&'static str>) {
    let _join = hub.join_transition.lock().await;
    let outcome = enroll.await;
    tracing::info!(?outcome, "sign-in enroll");
    let relay = match outcome {
        EnrollOutcome::Joined | EnrollOutcome::AlreadyJoined => {
            // A new join (this enroll may have finished another account's leave first, with no
            // stop of the relay between) never keeps the relay the last join's config started.
            let replaced = outcome == EnrollOutcome::Joined;
            // So does the carrier: one the last join started stops first, with the relay's hub
            // client, so no ticket goes out on the last join's config meanwhile.
            if replaced {
                stop_carrier(hub);
            }
            let relay = reconcile_relay(hub, on_disk().await, replaced).await;
            // Then it runs on this join's, whether or not one ran before: a first join, or one
            // after a sign-out's leave stopped the last, has none yet (#38440 review F1). One
            // that still runs on this same join is kept.
            carrier(Arc::clone(hub)).await;
            Some(relay)
        }
        _ => None,
    };
    (outcome, relay)
}

/// config.json's `meshRelay` now; the one this daemon loaded when config.json cannot be read.
pub(super) async fn relay_on_disk(hub: &Arc<Hub>) -> Option<MeshRelayConfig> {
    match tokio::task::spawn_blocking(crate::config::Config::load).await {
        Ok(Ok(config)) => config.mesh_relay,
        _ => hub.config.read().await.mesh_relay.clone(),
    }
}

/// Makes the running relay what config.json says (`on_disk`), with the join transition held:
/// started when it names one and none runs, stopped (with its hub client) when it names none.
/// A running relay is kept only when it runs on that same config and the join is the same
/// (`replaced` false): otherwise it is stopped and started again, so the control grants, hub and
/// credential it holds are never the last join's.
async fn reconcile_relay(
    hub: &Arc<Hub>,
    on_disk: Option<MeshRelayConfig>,
    replaced: bool,
) -> &'static str {
    let Some(relay) = on_disk else {
        stop_joined(hub).await;
        return "off";
    };
    let mut slot = hub.mesh_relay.lock().await;
    if slot.as_ref().is_some_and(|running| !running.is_finished()) {
        let same = hub.config.read().await.mesh_relay.as_ref() == Some(&relay);
        if same && !replaced {
            return "running";
        }
        if let Some(old) = slot.take() {
            // Its hub client goes first: no send goes out with the last join's credential while
            // the old relay stops, or after, when the new one does not start.
            hub.mesh.clear();
            // timeout: a relay that will not stop is dropped; the new one starts regardless.
            let _ = tokio::time::timeout(std::time::Duration::from_secs(6), old.stop()).await;
        }
    }
    start_relay_with(hub, &mut slot, relay).await
}

/// Starts the mesh relay on `relay`, the join's config, into `slot` (`Hub::mesh_relay`); its
/// client becomes the one sends go through (`Hub::mesh`), replacing a leave's cleared one. One
/// that does not start leaves no client: sends are refused, never sent through an earlier one.
async fn start_relay_with(
    hub: &Arc<Hub>,
    slot: &mut Option<crate::server::mesh_relay::MeshRelay>,
    relay: crate::mesh_http::MeshRelayConfig,
) -> &'static str {
    hub.config.write().await.mesh_relay = Some(relay);
    match crate::server::mesh_relay::start_configured(hub).await {
        Some(relay) => {
            *slot = Some(relay);
            "started"
        }
        None => {
            hub.mesh.clear();
            "off"
        }
    }
}

/// `_acpmux/machine_leave_if_auto {userId?}` -> `{left, kept?, hub?}`: leaves only a join signing
/// in made for `userId`, the account signing out. With no account named, or a join recorded under
/// another or no account, the join stays.
pub(super) async fn leave_if_auto(
    hub: &Arc<Hub>,
    conn: &Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    local(conn, crate::rpc::method::MUX_MACHINE_LEAVE_IF_AUTO)?;
    let account = params.get("userId").and_then(Value::as_str).filter(|v| !v.trim().is_empty());
    let outcome = leave_transition(hub, crate::cli::cloud_join::leave_if_auto(account)).await;
    serde_json::to_value(outcome).map_err(|e| RpcError::internal(e.to_string()))
}

/// A sign-out's leave (`leave`) with the join transition held, then what it stops here.
pub(super) async fn leave_transition(
    hub: &Arc<Hub>,
    leave: impl Future<Output = LeaveOutcome>,
) -> LeaveOutcome {
    let _join = hub.join_transition.lock().await;
    let outcome = leave.await;
    tracing::info!(left = outcome.left, kept = ?outcome.kept, "sign-out leave");
    after_leave(hub, &outcome).await;
    outcome
}

/// What a sign-out's leave stops on this daemon: the hub carrier whenever the join went, and the
/// relay only when the leave removed the join's from config.json. A relay the person set up, or
/// another hub's, which the leave keeps on disk, keeps running here too, and sends keep its hub
/// client. The caller holds the join transition.
async fn after_leave(hub: &Arc<Hub>, outcome: &LeaveOutcome) {
    if !outcome.left {
        return;
    }
    if outcome.relay_removed {
        stop_joined(hub).await;
    } else if stop_carrier(hub) {
        tracing::info!("hub carrier: stopped by the sign-out's leave; the person's relay runs on");
    }
}

/// Stops everything the join started on this daemon: the mesh relay, the hub client sends went
/// through (`Hub::mesh`, so a later enroll's relay sets its own hub's), and the hub carrier's
/// registration on the relay.
async fn stop_joined(hub: &Arc<Hub>) {
    hub.config.write().await.mesh_relay = None;
    let relay = hub.mesh_relay.lock().await.take();
    // Before the stop: no send or carrier ticket goes out with the left join's credential while
    // it stops.
    hub.mesh.clear();
    if stop_carrier(hub) {
        tracing::info!("hub carrier: stopped by the sign-out's leave");
    }
    if let Some(relay) = relay {
        // timeout: a relay that will not stop is dropped; the leave goes on regardless.
        let _ = tokio::time::timeout(std::time::Duration::from_secs(6), relay.stop()).await;
    }
}

/// Stops the hub carrier the daemon's start ran, if it runs; true when one ran.
#[cfg(feature = "hub-carrier")]
pub(crate) fn stop_carrier(hub: &Hub) -> bool {
    crate::hub_carrier::stop_kept(hub)
}

#[cfg(not(feature = "hub-carrier"))]
pub(crate) fn stop_carrier(_hub: &Hub) -> bool {
    false
}

/// A take-over begins: the carrier serves on until the next daemon's replaces it
/// (`hub_carrier_handover.rs`). True when a carrier serves.
#[cfg(feature = "hub-carrier")]
pub(crate) fn begin_carrier_handover(hub: &Hub) -> bool {
    crate::hub_carrier::begin_handover(hub)
}

#[cfg(not(feature = "hub-carrier"))]
pub(crate) fn begin_carrier_handover(_hub: &Hub) -> bool {
    false
}

/// The shutdown a take-over start asks for, once it was handed the listeners (`handed`): the
/// carrier's hand-over ([`begin_carrier_handover`], RFD 0082 path 5) begins before the answer
/// reaches that start. It frees the key lock for that start's carrier and from then never takes
/// the relay slot back; it serves on until that carrier's registration replaces its own. Begun
/// later, at this daemon's stop, the next carrier could find the key lock still held.
pub(crate) fn begin_carrier_handover_if(hub: &Hub, handed: bool) {
    if handed {
        begin_carrier_handover(hub);
    }
}

/// Whether the carrier hands over to the next daemon's ([`begin_carrier_handover`]).
#[cfg(feature = "hub-carrier")]
pub(crate) fn carrier_handing_over(hub: &Hub) -> bool {
    crate::hub_carrier::handing_over(hub)
}

#[cfg(not(feature = "hub-carrier"))]
pub(crate) fn carrier_handing_over(_hub: &Hub) -> bool {
    false
}

/// Ends a hand-over: the carrier stops once the next daemon's registration replaced it, or
/// at its bound. Nothing when none runs.
#[cfg(feature = "hub-carrier")]
pub(crate) async fn end_carrier_handover(hub: &Hub) {
    crate::hub_carrier::end_handover(hub).await;
}

#[cfg(not(feature = "hub-carrier"))]
pub(crate) async fn end_carrier_handover(_hub: &Hub) {}

/// The loopback address the start gave the carrier, if it gave one.
#[cfg(feature = "hub-carrier")]
fn carrier_websocket(hub: &Hub) -> Option<std::net::SocketAddr> {
    hub.hub_carrier_websocket.get().copied()
}

#[cfg(not(feature = "hub-carrier"))]
fn carrier_websocket(_hub: &Hub) -> Option<std::net::SocketAddr> {
    None
}

/// Starts the hub carrier on the relay config.json names, with `carrier` (the daemon's loopback
/// WebSocket address; None for a copied home), unless one runs. The caller holds the join
/// transition.
async fn start_carrier(hub: &Arc<Hub>, carrier: Option<std::net::SocketAddr>) {
    #[cfg(feature = "hub-carrier")]
    if let Some(websocket) = carrier {
        let _ = hub.hub_carrier_websocket.set(websocket);
    }
    #[cfg(feature = "hub-carrier")]
    {
        // Every way through says what the carrier does, so a log always holds its state.
        let running = hub.hub_carrier_serve.lock_or_recover().is_some();
        if running {
            tracing::info!("hub carrier: already serving; this join keeps it");
        } else if carrier.is_some() {
            crate::hub_carrier::start_kept(hub, carrier).await;
            // A join line that just ran opened the consent enrollment window: collect now.
            #[cfg(not(test))]
            crate::consent_grant_service::collect_if_open(hub);
        } else if joined(hub).await {
            tracing::warn!("hub carrier off: this home is a copy, or the daemon has no listener");
        } else {
            tracing::info!("hub carrier off: this machine is not joined");
        }
        // RFD 0060 Weft move 3, off unless `laneGhCarrier` names owners: lane-gh's socket over the
        // carrier this join keeps (`cli/host_broker_forward.rs`, `hold`), once per daemon.
        #[cfg(unix)]
        if hub.hub_carrier_serve.lock_or_recover().is_some()
            && let Some(owners) = hub.config.read().await.lane_gh_carrier.clone()
        {
            crate::cli::host_broker_forward::hold(
                &hub.scope,
                &owners,
                crate::cli::host_broker_forward::held_socket_path(),
            );
        }
    }
    // A joined machine whose build left the carrier out says so: the app's and the packages'
    // acpmux once shipped without it and logged nothing (scripts/ci/acpmux-build-features.sh).
    #[cfg(not(feature = "hub-carrier"))]
    {
        if joined(hub).await {
            tracing::warn!(
                "hub carrier off: this acpmux build has no hub carrier (feature hub-carrier)"
            );
        }
        let _ = carrier;
    }
}

/// Whether config.json joins this machine with its machine credential, which turns the carrier on.
async fn joined(hub: &Hub) -> bool {
    hub.config
        .read()
        .await
        .mesh_relay
        .as_ref()
        .is_some_and(|relay| relay.credential.as_deref() == Some("join"))
}

/// The daemon start's mesh relay and hub carrier. A sign-out's leave the last run did not finish
/// (its mark, or its cleanup's `removing` mark) is finished first, off the start's path; then the
/// relay is what config.json says, and the carrier starts only if the machine stayed joined: a
/// revoked machine never registers its carrier again. The join transition is taken before this
/// returns and held until both are settled, so an enroll or leave asked meanwhile waits for it,
/// then acts on what it left; its task is kept on the hub (`Hub::join_start`).
pub(crate) async fn start_joined_at_start(hub: &Arc<Hub>, carrier: Option<std::net::SocketAddr>) {
    // The carrier's address, for a sign-in's enroll that starts it later, even when this start
    // starts none (not joined yet, or a leave pending).
    #[cfg(feature = "hub-carrier")]
    if let Some(websocket) = carrier {
        let _ = hub.hub_carrier_websocket.set(websocket);
    }
    let join = Arc::clone(&hub.join_transition).lock_owned().await;
    let pending = crate::cli::cloud_join::leave_pending();
    let hub_for_disk = Arc::clone(hub);
    let task = at_start(
        hub,
        join,
        pending,
        crate::cli::cloud_join::finish_leave_at_start(),
        move || async move { relay_on_disk(&hub_for_disk).await },
        move |hub: Arc<Hub>| -> BoxFuture<'static, ()> {
            Box::pin(async move { start_carrier(&hub, carrier).await })
        },
    )
    .await;
    *hub.join_start.lock_or_recover() = task;
}

/// [`start_joined_at_start`]'s order, holding `join` throughout: with no leave `pending`, the
/// relay config.json names (`on_disk`) and the `carrier` now; with one, `finish` it in a task
/// first, then the relay as config.json says then and the carrier only if the machine stayed
/// joined, or nothing while the leave is not finished.
async fn at_start<D: Future<Output = Option<MeshRelayConfig>> + Send + 'static>(
    hub: &Arc<Hub>,
    join: tokio::sync::OwnedMutexGuard<()>,
    pending: bool,
    finish: impl Future<Output = Option<LeaveOutcome>> + Send + 'static,
    on_disk: impl FnOnce() -> D + Send + 'static,
    carrier: impl FnOnce(Arc<Hub>) -> BoxFuture<'static, ()> + Send + 'static,
) -> Option<tokio::task::JoinHandle<()>> {
    if !pending {
        reconcile_relay(hub, on_disk().await, false).await;
        carrier(Arc::clone(hub)).await;
        drop(join);
        return None;
    }
    let owner = Arc::clone(hub);
    let hub = Arc::clone(hub);
    // task-owner: one leave and maybe the relay and carrier start, holding the join transition.
    // Owned by the hub's scope; its handle is also kept on `Hub::join_start`, which shutdown
    // aborts and joins first. The leave waits at most for the join lock and the hub's bounded
    // answer.
    Some(owner.scope.spawn_named("join-at-start", async move {
        let _join = join;
        // The leave can wait on its lock and the hub's answers; until it ends, the carrier's
        // state is this line.
        tracing::info!(
            "hub carrier: waits for the sign-out's leave the last run left unfinished, then starts if still joined"
        );
        match finish.await {
            Some(outcome) if !crate::cli::cloud_join::relay_may_start(&outcome) => {
                tracing::info!(left = outcome.left, kept = ?outcome.kept, "sign-out leave at start");
                // Left with the join's relay: stopped. Not finished: nothing changes now.
                if outcome.left {
                    stop_joined(&hub).await;
                    tracing::info!("hub carrier off: this machine left the team at this start");
                } else {
                    tracing::info!(
                        kept = ?outcome.kept,
                        "hub carrier off for this run: a sign-out's leave is not finished; the next start finishes it"
                    );
                }
            }
            outcome => {
                let joined = outcome.as_ref().is_none_or(|outcome| !outcome.left);
                if let Some(outcome) = outcome {
                    tracing::info!(left = outcome.left, kept = ?outcome.kept, "sign-out leave at start");
                }
                reconcile_relay(&hub, on_disk().await, false).await;
                if joined {
                    carrier(hub).await;
                    // The start's capability statement waited for this leave: it goes now.
                    crate::cli::cloud_join::state_capabilities_after_leave();
                } else {
                    tracing::info!("hub carrier off: this machine left the team at this start");
                }
            }
        }
    }))
}

/// Shutdown's end of the join: the start's task, if it still runs, is ended, and the relay is
/// stopped with the join transition held, so nothing starts one after. An enroll or leave in
/// flight is waited for a bounded time.
pub(crate) async fn stop_at_shutdown(hub: &Arc<Hub>) {
    let start = hub.join_start.lock_or_recover().take();
    if let Some(start) = start {
        start.abort();
        let _ = start.await;
    }
    // timeout: an enroll's hub calls are bounded, but shutdown does not wait on them for long.
    let _join = tokio::time::timeout(
        // timeout: shutdown waits at most this long for an enroll in progress.
        std::time::Duration::from_secs(10),
        Arc::clone(&hub.join_transition).lock_owned(),
    )
    .await;
    let relay = hub.mesh_relay.lock().await.take();
    hub.mesh.clear();
    // A take-over's hand-over (RFD 0082 path 5) keeps the carrier's relay slot until the next
    // daemon's carrier replaces it: the stop's end stops it then (`end_carrier_handover`).
    if !carrier_handing_over(hub) {
        stop_carrier(hub);
    }
    if let Some(relay) = relay {
        // timeout: shutdown does not wait on a relay that will not stop.
        let _ = tokio::time::timeout(std::time::Duration::from_secs(6), relay.stop()).await;
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "machine_enroll_tests.rs"]
mod tests;
