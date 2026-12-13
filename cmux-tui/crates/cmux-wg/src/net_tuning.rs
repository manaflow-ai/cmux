//! [`WgNet`]'s setters that tune a running tunnel: its air floor and the ranks between its
//! TCP connections.

use super::*;

impl WgNet {
    /// The longest the tunnel stays silent while it has a session: with
    /// `Some(floor)`, an empty keepalive goes once `floor` passed with
    /// nothing sent, sooner than the persistent keepalive would. A phone's
    /// radio that hears nothing for its inactivity timer (5 to 12 s on LTE
    /// carriers) sleeps, and the next key then waits for its promotion and
    /// paging slot; the link sets a floor below that timer while the person
    /// looks at the app. `None` (the default): only the persistent
    /// keepalive. Not while held.
    pub async fn set_air_floor(&self, floor: Option<Duration>) -> Result<(), WgError> {
        let (reply_tx, reply_rx) = oneshot::channel();
        self.commands
            .send(Command::AirFloor { floor, reply: reply_tx })
            .await
            .map_err(|_| WgError::Shutdown)?;
        reply_rx.await.map_err(|_| WgError::Shutdown)
    }

    /// Rank this tunnel's TCP connections with `port` at either end (lower goes first, a
    /// port not named is [`crate::UNRANKED`]). While a connection of a better rank has a
    /// backlog to send, one of a worse rank sends no fresh data, but for one packet each
    /// 250 ms so it is never starved forever. For a caller with several streams to one peer
    /// that must not share a slow path evenly. With no port named (the default) nothing is
    /// ranked. Does not wait: `Shutdown` when the tunnel is gone or its command queue is full.
    pub fn set_port_rank(&self, port: u16, rank: u8) -> Result<(), WgError> {
        self.commands.try_send(Command::PortRank { port, rank }).map_err(|_| WgError::Shutdown)
    }
}
