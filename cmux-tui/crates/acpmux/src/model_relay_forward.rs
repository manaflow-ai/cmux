//! The other machine's end of the home-machine model relay (`model_relay.rs`): a loopback HTTP
//! listener this daemon holds, which a harness's base URL points at
//! (`http://127.0.0.1:PORT/gemini`). Each connection is carried, bytes as they are, over one
//! stream of the carrier link this person's machines already keep, to the home machine's relay
//! (`hub_carrier_model_relay.rs`), which makes the real call with the sign-in that lives there.
//! This machine holds no provider sign-in for it and sends none: the key in the harness's env is
//! a placeholder.
//!
//! - **Only the person's own machine.** The home is found by name among the hub address book's
//!   rows of this person's machines, nowhere else, so a call never goes to another person's.
//! - **A sleeping home is woken.** A dial that fails for a reason a retry can cure wakes the
//!   home once ([`HomeDial::wake`]) and is tried again every [`Bounds::step`] for
//!   [`Bounds::wait`]. A refusal no retry cures (`relay.*`: not a home, not the same person)
//!   ends at once.
//! - **A home that cannot be reached says so.** The harness gets one HTTP 503 whose message
//!   names the home machine and what to do ([`unreachable`]), never a hang.
//! - **A key of the person's own always wins.** A launch that has its own Gemini key or sign-in
//!   never gets this forward's env (`hub/spawn.rs`), so API keys work as before, with or
//!   without a home.

use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::model_relay::{Failure, PLACEHOLDER_KEY, Provider};

/// A byte stream to the home machine's relay.
pub trait Io: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Io for T {}

/// Why a dial of the home machine failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DialFailure {
    /// Whether no retry cures it (the home refused, or is not this person's).
    pub last: bool,
    /// The reason code (`relay.off`, `machine.unreachable`, ...).
    pub reason: String,
}

/// How the forward reaches the person's home machine.
#[async_trait]
pub trait HomeDial: Send + Sync + 'static {
    /// The home machine's name, for messages.
    fn home(&self) -> String;
    /// One stream to the home machine's relay.
    async fn dial(&self) -> Result<Box<dyn Io>, DialFailure>;
    /// Wake the home machine, when it sleeps. Returns when asked, not when awake.
    async fn wake(&self);
}

/// How long a connection waits for its home machine.
#[derive(Debug, Clone, Copy)]
pub struct Bounds {
    /// The longest a call waits for a home machine that is waking.
    pub wait: Duration,
    /// The pause between two dials.
    pub step: Duration,
}

impl Default for Bounds {
    fn default() -> Self {
        // timeout: a relayed call waits this long for a sleeping home machine to wake, then gets a 503
        Self { wait: Duration::from_secs(60), step: Duration::from_millis(500) }
    }
}

/// The 503 a harness gets when its home machine cannot be reached: what happened and what to do.
pub fn unreachable(home: &str, reason: &str) -> Failure {
    let message = match reason {
        "relay.off" => format!(
            "{home} is not set as your home machine for Gemini. Choose it in Settings, or add a Gemini API key on this machine."
        ),
        "relay.not_same_person" => format!(
            "{home} is not one of your own machines, so it cannot make Gemini calls for this one."
        ),
        _ => format!(
            "Your home machine {home} could not be reached for Gemini ({reason}). Start it and try again, or add a Gemini API key on this machine."
        ),
    };
    Failure::new(503, "relay.home_unreachable", message)
}

/// Carry one harness connection `conn` to the home machine, waking it if it sleeps.
pub async fn carry<C>(mut conn: C, dial: &dyn HomeDial, bounds: Bounds)
where
    C: AsyncRead + AsyncWrite + Unpin + Send,
{
    let began = Instant::now();
    let mut woke = false;
    let failure = loop {
        match dial.dial().await {
            Ok(mut home) => {
                let _ = tokio::io::copy_bidirectional(&mut conn, &mut home).await;
                return;
            }
            Err(failure) if failure.last || began.elapsed() >= bounds.wait => break failure,
            Err(_) => {
                if !woke {
                    woke = true;
                    dial.wake().await;
                }
                tokio::time::sleep(bounds.step).await;
            }
        }
    };
    tracing::info!(reason = %failure.reason, "model relay forward: the home machine was not reached");
    // Take what the harness already sent, so closing does not reset the answer away.
    let mut sent = [0u8; 16 * 1024];
    // timeout: a short read of the request the harness already wrote, before the 503
    let _ = tokio::time::timeout(Duration::from_millis(200), conn.read(&mut sent)).await;
    let _ = conn.write_all(&unreachable(&dial.home(), &failure.reason).response()).await;
    let _ = conn.shutdown().await;
}

/// Serve `listener`: one [`carry`] per connection.
pub async fn serve(listener: tokio::net::TcpListener, dial: Arc<dyn HomeDial>, bounds: Bounds) {
    let tasks = cmux_scope::Scope::new("model relay forward connections");
    loop {
        let Ok((conn, _)) = listener.accept().await else {
            // timeout: not a wait; the pause after a failed accept (out of descriptors)
            tokio::time::sleep(Duration::from_millis(200)).await;
            continue;
        };
        let _ = conn.set_nodelay(true);
        let dial = dial.clone();
        tasks.spawn_named("model relay forward connection", async move {
            carry(conn, dial.as_ref(), bounds).await;
        });
    }
}

/// The forward this daemon holds: its loopback port and its home machine.
static HELD: OnceLock<(u16, String)> = OnceLock::new();

/// The env a launch of `provider` gets to use the held forward: its base URL and the placeholder
/// key. None while this daemon holds no forward.
pub fn launch_env(provider: Provider) -> Option<Vec<(String, String)>> {
    let (port, _) = HELD.get()?;
    Some(env_for(provider, *port))
}

/// [`launch_env`] for a forward on `port`.
pub fn env_for(provider: Provider, port: u16) -> Vec<(String, String)> {
    vec![
        (provider.base_env().to_owned(), format!("http://127.0.0.1:{port}/{}", provider.segment())),
        (provider.key_env().to_owned(), PLACEHOLDER_KEY.to_owned()),
    ]
}

/// The home machine the held forward reaches.
pub fn held_home() -> Option<String> {
    HELD.get().map(|(_, home)| home.clone())
}

/// The home machine over this daemon's hub carrier.
struct CarrierHome {
    hub: Weak<crate::hub::Hub>,
    home: String,
}

#[async_trait]
impl HomeDial for CarrierHome {
    fn home(&self) -> String {
        self.home.clone()
    }

    async fn dial(&self) -> Result<Box<dyn Io>, DialFailure> {
        let fail = |last: bool, reason: &str| DialFailure { last, reason: reason.to_owned() };
        let hub = self.hub.upgrade().ok_or_else(|| fail(true, "daemon.stopping"))?;
        let carrier = hub.hub_carrier.get().ok_or_else(|| fail(false, "carrier.off"))?;
        // Only a row of this person's own machines: never a peer, a route or a lent machine.
        let key = hub
            .mesh_book_machines()
            .into_iter()
            .find(|(_, host)| *host == self.home)
            .map(|(key, _)| key)
            .ok_or_else(|| fail(false, "machine.not_listed"))?;
        match carrier
            .dial_service_early(&key, crate::hub_carrier::CircuitService::ModelRelay, &[])
            .await
        {
            Ok((stream, _)) => Ok(Box::new(stream)),
            Err(e) => {
                let refusal = crate::machine_routes::refusal_of(&e);
                let reason = refusal
                    .get("reason")
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or("machine.unreachable")
                    .to_owned();
                Err(DialFailure { last: reason.starts_with("relay."), reason })
            }
        }
    }

    async fn wake(&self) {
        let Some(hub) = self.hub.upgrade() else { return };
        if let Err(e) = hub.wake_paused_machine(&self.home).await {
            tracing::info!("model relay forward: waking the home machine failed: {e}");
        }
    }
}

/// Start the forward to `home`, once per daemon. False when one is held already or loopback
/// cannot be bound (logged). The forward is one of the hub's tasks, so it ends with it.
pub fn hold(hub: &Arc<crate::hub::Hub>, home: &str) -> bool {
    if home.is_empty() || HELD.get().is_some() {
        return false;
    }
    let bound = std::net::TcpListener::bind(("127.0.0.1", 0)).and_then(|listener| {
        listener.set_nonblocking(true)?;
        let port = listener.local_addr()?.port();
        Ok((tokio::net::TcpListener::from_std(listener)?, port))
    });
    let (listener, port) = match bound {
        Ok(bound) => bound,
        Err(e) => {
            tracing::warn!("model relay forward off: {e}");
            return false;
        }
    };
    if HELD.set((port, home.to_owned())).is_err() {
        return false;
    }
    tracing::info!(port, home, "model relay forward: Gemini calls go through the home machine (modelRelayHome)");
    let dial: Arc<dyn HomeDial> =
        Arc::new(CarrierHome { hub: Arc::downgrade(hub), home: home.to_owned() });
    hub.scope.spawn_until_cancelled("model relay forward", serve(listener, dial, Bounds::default()));
    true
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "model_relay_forward_tests.rs"]
mod tests;
