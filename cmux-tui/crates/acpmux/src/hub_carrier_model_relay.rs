//! The home-machine model relay as a carrier service (`model_relay.rs`): a person's other Cloud
//! machine reaches this machine's relay as a stream on the pair's kept carrier link
//! (hello `{"service":"model-relay"}`), and this machine makes the model call with the sign-in
//! that lives here.
//!
//! Who may: only a machine of the same person. The dialer's identity is its hub `daemonId`, the
//! key the Noise handshake proved, never anything the dialer says, and it is admitted only when
//! the hub's address book lists that key as one of this person's own machines
//! (`Hub::mesh_book_machines`, rows whose user is this daemon's user). A machine the carrier
//! reaches for any other reason (lent from another team, a teammate's) is refused
//! `relay.not_same_person` (Leo, 2026-12-01: "it's only them who are allowed to send requests").
//! Off unless this machine's owner made it a home (`modelRelayServe`), and a machine that itself
//! sends its calls to a home (`modelRelayHome`) relays for no one, so calls never chain.

use std::path::PathBuf;
use std::sync::{Arc, OnceLock, Weak};

use async_trait::async_trait;

use super::ServiceRefusal;

/// Bytes the in-process pipe between the carrier stream and the relay task buffers each way.
const PIPE_BYTES: usize = 64 * 1024;

/// How this machine makes an admitted machine's calls.
pub struct Serving {
    /// The home folder the sign-in is read from.
    pub home: PathBuf,
    /// This daemon's env, by name.
    pub var: Arc<dyn Fn(&str) -> Option<String> + Send + Sync>,
    pub client: reqwest::Client,
}

/// Whether this machine relays model calls for the person's other machines.
#[async_trait]
pub trait ModelRelayGate: Send + Sync + 'static {
    /// How to serve the machine whose hub `daemonId` is `from` (as the Noise handshake proved
    /// it), or why it may not be served.
    async fn admit(&self, from: &str) -> Result<Serving, ServiceRefusal>;
}

/// This machine's end of a relay stream from `from`.
pub(super) async fn open(
    gate: Option<Arc<dyn ModelRelayGate>>,
    from: Option<String>,
) -> Result<tokio::io::DuplexStream, ServiceRefusal> {
    let serving = match (gate, from) {
        (Some(gate), Some(from)) => gate.admit(&from).await?,
        (None, _) => return Err(off()),
        (Some(_), None) => return Err(not_same_person()),
    };
    let (client, server) = tokio::io::duplex(PIPE_BYTES);
    scope().spawn_named("model relay stream", async move {
        let outcome =
            crate::model_relay::serve(server, &serving.home, serving.var.as_ref(), &serving.client)
                .await;
        tracing::info!(
            provider = outcome.provider.map(crate::model_relay::Provider::segment),
            status = outcome.status,
            reason = outcome.reason,
            bytes = outcome.bytes,
            "model relay: a call from one of this person's machines"
        );
    });
    Ok(client)
}

/// The owner of every relay stream's task. Each ends on its own, with its call.
fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("model relay streams"))
}

fn off() -> ServiceRefusal {
    ServiceRefusal::new("relay.off", "this machine is not a home machine: it relays no model calls")
}

fn not_same_person() -> ServiceRefusal {
    ServiceRefusal::new(
        "relay.not_same_person",
        "a home machine relays model calls only for its own person's machines",
    )
}

/// Whether the machine whose `daemonId` is `from` may use this machine's relay: `serve` is this
/// machine's `modelRelayServe`, `forwards` whether it sends its own calls to a home, and
/// `machines` the hub address book's `(daemonId, host)` rows of this person's other machines.
pub fn admit(
    serve: bool,
    forwards: bool,
    machines: &[(String, String)],
    from: &str,
) -> Result<(), ServiceRefusal> {
    if !serve {
        return Err(off());
    }
    if forwards {
        return Err(ServiceRefusal::new(
            "relay.chained",
            "this machine sends its own model calls to a home machine, so it relays none",
        ));
    }
    if from.is_empty() || !machines.iter().any(|(key, _)| key == from) {
        return Err(not_same_person());
    }
    Ok(())
}

/// The serving gate of a daemon: its config and its hub address book.
pub struct ConfiguredRelayGate {
    hub: Weak<crate::hub::Hub>,
    client: OnceLock<reqwest::Client>,
}

impl ConfiguredRelayGate {
    pub fn new(hub: &Arc<crate::hub::Hub>) -> Self {
        Self { hub: Arc::downgrade(hub), client: OnceLock::new() }
    }
}

#[async_trait]
impl ModelRelayGate for ConfiguredRelayGate {
    async fn admit(&self, from: &str) -> Result<Serving, ServiceRefusal> {
        let hub = self.hub.upgrade().ok_or_else(|| ServiceRefusal::new("relay.off", "stopping"))?;
        let (serve, forwards) = {
            let config = hub.config.read().await;
            (config.model_relay_serve.unwrap_or(false), config.model_relay_home.is_some())
        };
        admit(serve, forwards, &hub.mesh_book_machines(), from)?;
        let client = match self.client.get() {
            Some(client) => client.clone(),
            None => {
                let _ = rustls::crypto::ring::default_provider().install_default();
                let built = crate::happy_dial::http_client()
                    // timeout: the home machine's connect to the model provider, per relayed call
                    .connect_timeout(std::time::Duration::from_secs(15))
                    .redirect(reqwest::redirect::Policy::none())
                    .build()
                    .map_err(|e| ServiceRefusal::new("relay.off", format!("no HTTP client: {e}")))?;
                self.client.get_or_init(|| built).clone()
            }
        };
        Ok(Serving {
            home: dirs::home_dir().unwrap_or_default(),
            var: Arc::new(|name| std::env::var(name).ok()),
            client,
        })
    }
}
