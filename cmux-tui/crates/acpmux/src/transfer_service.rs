//! A hub move's pages over the hub carrier (`hub/transfer_pull.rs`): the target dials the
//! source naming [`CircuitService::TransferSource`] and asks for each page; the source answers
//! only for a move whose `to-hub` is the dialer's Noise-proven key, and only while its own hub
//! book lists that machine as one of the person's (as `session_service.rs` checks).
//!
//! Each record either way is a big-endian `u32` length and that many bytes of JSON: a request
//! `{id, method: "read" | "renew", params}`, an answer `{id, result}` or `{id, error: {code,
//! message}}`. Nothing else runs on the circuit: it never reaches the WebSocket listener, so it
//! carries no connection origin and no other method.

use std::sync::{Arc, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures::future::BoxFuture;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::hub::transfer_pull::{MAX_FRAME, PageSource, TransferDial};
use crate::hub::{Hub, transfer_park};
#[cfg(test)]
use crate::hub_carrier::{CAPACITY_WAITS, capacity_refusal, dial_past_capacity};
use crate::hub_carrier::{CircuitLane, CircuitService, HubStream, ServiceRefusal, TransferGate};
use crate::rpc::RpcError;

/// How long one page request waits for its answer.
const CALL_WAIT: Duration = Duration::from_secs(60);

/// One record: its length, then its JSON.
pub async fn write_frame<W: AsyncWrite + Unpin>(io: &mut W, value: &Value) -> std::io::Result<()> {
    let bytes = serde_json::to_vec(value)?;
    let len = u32::try_from(bytes.len())
        .ok()
        .filter(|n| (*n as usize) <= MAX_FRAME)
        .ok_or_else(|| std::io::Error::other("a transfer record over its size bound"))?;
    io.write_u32(len).await?;
    io.write_all(&bytes).await?;
    io.flush().await
}

/// The next record, or None when the circuit closed (or sent one past its bound).
pub async fn read_frame<R: AsyncRead + Unpin>(io: &mut R) -> Option<Value> {
    let len = io.read_u32().await.ok()? as usize;
    if len > MAX_FRAME {
        return None;
    }
    let mut bytes = vec![0u8; len];
    io.read_exact(&mut bytes).await.ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// Serves the requests of one circuit from `from` on `io`, by `hub`, until it closes. A
/// pre-copy's target parks it with `await_move` and answers the move it is handed with `moved`
/// (`hub/transfer_park.rs`); a circuit that closes before that answer leaves the move unknown.
pub async fn serve_pages<S: AsyncRead + AsyncWrite + Unpin>(hub: &Arc<Hub>, from: &str, mut io: S) {
    let mut answering: Option<(String, Answer)> = None;
    // The move this circuit answered (`moved`): its target tells its listing after.
    let mut moved_id: Option<String> = None;
    while let Some(request) = read_frame(&mut io).await {
        let id = request.get("id").cloned().unwrap_or(Value::Null);
        let method = request.get("method").and_then(Value::as_str).unwrap_or("");
        let params = request.get("params").cloned().unwrap_or(Value::Null);
        let answered = match method {
            "await_move" => match await_move(hub, from, &params, &mut io).await {
                Parked::Closed => return,
                Parked::Moving(handoff) => {
                    let transfer_id = handoff.body.get("transferId").and_then(Value::as_str);
                    answering = Some((transfer_id.unwrap_or("").to_owned(), handoff.answer));
                    Ok(json!({"body": handoff.body}))
                }
                Parked::Answered(answered) => answered,
            },
            "moved" => {
                let id = answering.as_ref().map(|(id, _)| id.clone());
                let took = transfer_park::take_moved(&mut answering, &params);
                if took.is_ok() {
                    moved_id = id;
                }
                took
            }
            "listed" => transfer_park::note_listed(from, moved_id.as_deref(), &params),
            "staged" => transfer_park::note_staged(from, &params),
            _ => hub.transfer_source_page(from, method, &params).await,
        };
        let answer = match answered {
            Ok(result) => json!({"id": id, "result": result}),
            Err(error) => {
                json!({"id": id, "error": {"code": error.code, "message": error.message}})
            }
        };
        if write_frame(&mut io, &answer).await.is_err() {
            return;
        }
    }
}

type Answer = tokio::sync::oneshot::Sender<Result<Value, transfer_park::Unmoved>>;

enum Parked {
    /// The circuit closed while parked.
    Closed,
    /// A move's body to hand over.
    Moving(transfer_park::Handoff),
    /// `{none}`, or a refusal of the wait.
    Answered(Result<Value, RpcError>),
}

/// One `await_move`: a move handed over within [`transfer_park::PARK_WAIT`], or `{none}`.
async fn await_move<S: AsyncRead + Unpin>(
    hub: &Arc<Hub>,
    from: &str,
    params: &Value,
    io: &mut S,
) -> Parked {
    let mut parking = match hub.park_move(from, params) {
        Ok(parking) => parking,
        Err(e) => return Parked::Answered(Err(e)),
    };
    // The target sends nothing while parked: a record or a close ends the circuit.
    let (mut handed, closed) = tokio::select! {
        got = tokio::time::timeout(transfer_park::PARK_WAIT, &mut parking.hand) => {
            (got.ok().and_then(Result::ok), false)
        }
        _ = read_frame(io) => (None, true),
    };
    hub.unpark_move(&parking.stage_id, parking.id);
    if handed.is_none() {
        // Closed to new hand-offs; one handed over before that is taken here.
        parking.hand.close();
        handed = parking.hand.try_recv().ok();
    }
    match (handed, closed) {
        (Some(handoff), true) => {
            let _ = handoff.answer.send(Err(transfer_park::Unmoved::NotSent));
            Parked::Closed
        }
        (None, true) => Parked::Closed,
        (Some(handoff), false) => Parked::Moving(handoff),
        (None, false) => Parked::Answered(Ok(json!({"none": true}))),
    }
}

/// The daemon's gate: its hub book must list the dialer as one of the person's machines.
pub struct ConfiguredTransferGate {
    hub: Weak<Hub>,
}

impl ConfiguredTransferGate {
    pub fn new(hub: &Arc<Hub>) -> Self {
        Self { hub: Arc::downgrade(hub) }
    }
}

#[async_trait]
impl TransferGate for ConfiguredTransferGate {
    async fn admit(&self, from: &str) -> Result<(), ServiceRefusal> {
        let hub =
            self.hub.upgrade().ok_or_else(|| ServiceRefusal::new("service.off", "stopping"))?;
        // Beside the carrier's handshake (the platform's list of this person's machines): this
        // machine's own read of the hub's book must list the dialer too.
        if hub.mesh_book_machine(from).is_none() {
            return Err(ServiceRefusal::new(
                "machine.unlisted",
                "this machine's hub book does not list the asking machine for its account",
            ));
        }
        Ok(())
    }

    async fn serve(&self, from: String, io: tokio::io::DuplexStream) {
        if let Some(hub) = self.hub.upgrade() {
            warm_return(&hub, &from);
            serve_pages(&hub, &from, io).await;
        }
    }
}

/// A machine that pulls a move's pages from this one may send the chat back: its return move
/// has this machine dial it on the same lane. Every circuit is opened by its dialer only
/// (`hub_carrier_mux.rs`), so that dial found no circuit and set one up inside the move, the
/// 2026-12-01 00:48Z probe's return pre-copy 1950 ms against the outbound one's 1296. Opened
/// now in the background (not held: it idles out as any), the return dial rides it.
fn warm_return(hub: &Arc<Hub>, from: &str) {
    let Some(carrier) = hub.hub_carrier.get() else { return };
    let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
    let lane = CircuitLane::of(CircuitService::TransferSource);
    let from = from.to_owned();
    runtime.spawn(async move {
        match carrier.warm_circuit(&from, lane).await {
            Ok(Some(_)) => tracing::debug!(daemon = from, "transfer: warmed the return circuit"),
            Ok(None) => {}
            Err(e) => tracing::debug!(daemon = from, "transfer: no return circuit: {e}"),
        }
    });
}

/// The page requests of one circuit, from the target's side.
pub struct CircuitPages<S> {
    io: S,
    next: u64,
}

impl<S> CircuitPages<S> {
    pub fn new(io: S) -> Self {
        Self { io, next: 0 }
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin + Send> PageSource for CircuitPages<S> {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        Box::pin(async move {
            self.next += 1;
            let id = self.next;
            let lost =
                || RpcError::new(-32000, "transfer.unreachable: the source's circuit closed");
            let request = json!({"id": id, "method": method, "params": params});
            write_frame(&mut self.io, &request).await.map_err(|_| lost())?;
            let answer = tokio::time::timeout(CALL_WAIT, read_frame(&mut self.io))
                .await
                .map_err(|_| {
                    RpcError::new(-32000, "transfer.unreachable: the source did not answer in time")
                })?
                .ok_or_else(lost)?;
            if answer.get("id") != Some(&json!(id)) {
                return Err(RpcError::new(
                    -32000,
                    "transfer.read: the source answered out of order",
                ));
            }
            if let Some(error) = answer.get("error") {
                let code = error.get("code").and_then(Value::as_i64).unwrap_or(-32000);
                let message = error.get("message").and_then(Value::as_str).unwrap_or("refused");
                return Err(RpcError::new(code, message));
            }
            Ok(answer.get("result").cloned().unwrap_or(Value::Null))
        })
    }
}

/// The daemon's way to a hub move's source: its hub carrier, naming the transfer service.
pub struct CarrierDial {
    hub: Weak<Hub>,
}

impl CarrierDial {
    pub fn new(hub: &Arc<Hub>) -> Self {
        Self { hub: Arc::downgrade(hub) }
    }
}

impl TransferDial for CarrierDial {
    fn open<'a>(&'a self, daemon: &'a str) -> BoxFuture<'a, Result<Box<dyn PageSource>, String>> {
        Box::pin(async move {
            let hub = self.hub.upgrade().ok_or("stopping")?;
            let carrier =
                hub.hub_carrier.get().ok_or("this daemon's hub carrier is not running")?;
            // A relay capacity refusal is waited out in the carrier's own dial, which first rides
            // the pair's open cheap kept circuit (`hub_carrier_capacity.rs`
            // `dial_service_report_early`).
            let stream: HubStream =
                carrier.dial_service(daemon, CircuitService::TransferSource).await?;
            Ok(Box::new(CircuitPages::new(stream)) as Box<dyn PageSource>)
        })
    }

    fn open_reported<'a>(
        &'a self,
        daemon: &'a str,
    ) -> BoxFuture<'a, Result<(Box<dyn PageSource>, Value), String>> {
        Box::pin(async move {
            let hub = self.hub.upgrade().ok_or("stopping")?;
            let carrier =
                hub.hub_carrier.get().ok_or("this daemon's hub carrier is not running")?;
            let (stream, report) =
                carrier.dial_service_reported(daemon, CircuitService::TransferSource).await?;
            let pages = Box::new(CircuitPages::new(stream)) as Box<dyn PageSource>;
            Ok((pages, report.to_json()))
        })
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "transfer_service_tests.rs"]
mod tests;
