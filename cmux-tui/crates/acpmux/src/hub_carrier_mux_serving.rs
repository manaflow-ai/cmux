//! The serving side of a kept circuit: its streams' places, and their end with the circuit or,
//! for a session stream, with the consent it was admitted on (`hub_carrier_live.rs`).

use super::*;
use crate::hub_carrier::live::{Seat, SeatedLink};

/// What the serving side of a kept circuit answers each OPEN with: this machine's services, the
/// dialer's key as the handshake proved it, and the circuit's place.
pub(super) struct Serving {
    incoming: Arc<Incoming>,
    from: Option<String>,
    seat: Arc<Seat>,
}

/// Serve a kept circuit whose `mux` hello this machine answered, until it ends.
pub(crate) async fn serve(
    link: SeatedLink,
    incoming: Arc<Incoming>,
    from: Option<String>,
    stats: Arc<Stats>,
) {
    let seat = link.seat().clone();
    let mux = Mux::new(Box::new(link), Role::Server, stats);
    debug_assert!(mux.role == Role::Server);
    serving(&mux);
    // The caller drops this future to end the circuit; its streams end with it.
    let _closed = CloseOnDrop(mux.clone());
    mux.read(Some(Serving { incoming, from, seat })).await;
}

struct CloseOnDrop(Arc<Mux>);

impl Drop for CloseOnDrop {
    fn drop(&mut self) {
        if !self.0.is_closed() {
            let mux = self.0.clone();
            scope().spawn_named("hub carrier kept circuit end", async move { mux.close().await });
        }
    }
}

impl Serving {
    /// Serve the stream an OPEN asks for, or refuse it when the machine holds as many as it may.
    /// False: the circuit is broken and ends.
    pub(super) async fn open(&self, mux: &Arc<Mux>, id: u32, hello: Bytes) -> bool {
        let Some(place) = self.incoming.carrier.stream_place(&self.seat) else {
            let refusal = ServiceRefusal::new(
                "service.busy",
                "this machine holds as many streams from the asking machine as it takes",
            );
            return mux.send(ANSWER, id, &service_answer(&Err(refusal))).await.is_ok();
        };
        let Some((events, credit)) = mux.register(id, None) else { return false };
        let mux = mux.clone();
        let (incoming, from, seat) = (self.incoming.clone(), self.from.clone(), self.seat.clone());
        scope().spawn_named("hub carrier kept stream (serving)", async move {
            let _place = place;
            // An ended circuit ends its streams where they stand: one that waits to write to a
            // service here would not hear the circuit close.
            tokio::select! {
                biased;
                _ = seat.ended() => {}
                () = mux.serve_open(incoming, from, id, hello, events, credit) => {}
            }
        });
        true
    }
}

impl Mux {
    /// Carry a session stream until it ends or its consent goes off, or why it may not open.
    pub(super) async fn carry_session(
        self: &Arc<Self>,
        incoming: &Incoming,
        from: Option<String>,
        id: u32,
        events: mpsc::UnboundedReceiver<Event>,
        credit: Arc<Semaphore>,
    ) -> Result<(), ServiceRefusal> {
        let (local, place) = incoming.open_session(from).await?;
        tokio::select! {
            biased;
            () = place.withdrawn() => {
                tracing::info!(
                    target: "audit",
                    "hub carrier: a session stream was ended: its consent is off"
                );
                let _ = self.send(RESET, id, &[]).await;
                self.remove(id);
            }
            () = self.clone().carry_admitted(id, local, events, credit) => {}
        }
        Ok(())
    }
}
