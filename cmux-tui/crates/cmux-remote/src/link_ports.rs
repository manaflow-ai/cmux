//! A link's port forwards: a port of the machine's localhost on 127.0.0.1 and a port this
//! computer picks, through the link's own connection. The app's Forward Port… action for an SSH
//! machine asks the link's socket (`PATH.admin`, [`crate::admin::serve_link_cell_admin`]) with
//! `port-forward`, `port-list` and `port-close`; the bytes go the way `cmux remote forward`'s do
//! ([`LocalPortForward`] over a [`RoutePolicy::LoopbackOnly`] route).
//!
//! One forward per remote (host, port): a second `port-forward` answers the same local port. A
//! forward lives as long as the link process (the app's link for the machine) or until
//! `port-close`; the link's own redials carry it across drops. A new session (the daemon lost the
//! last one: a daemon restart, an update, [`LinkPorts::relink`]) opens each forward again on the
//! new session, on the same local port, so its URL keeps working; only the TCP connections that
//! were open through it end, as the old session's routes did. Nothing is persisted.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::{Arc, PoisonError, RwLock, Weak};
use std::time::Duration;

use cmux_remote_protocol::{RouteId, RoutePolicy, WorkspaceRequest, WorkspaceResponse};
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;

use crate::bridge::LocalPortForward;
use crate::client::WorkspaceClient;
use crate::service::ServiceMultiplexer;

/// Forwards one link keeps at most.
pub const MAX_LINK_FORWARDS: usize = 64;
/// The remote host a forward reaches when the caller names none.
pub const DEFAULT_FORWARD_HOST: &str = "127.0.0.1";
/// The remote directory a forward's route is scoped to when the caller names none (as
/// `cmux remote dial-tcp`'s default): the daemon scopes every route to an open workspace.
pub const DEFAULT_FORWARD_WORKSPACE_ROOT: &str = "/";
/// The longest a route's open or close may take before the forward gives up on it.
const ROUTE_TIMEOUT: Duration = Duration::from_secs(20);
const CLOSE_ROUTE_TIMEOUT: Duration = Duration::from_secs(2);

/// One forward as `port-forward` and `port-list` answer it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinkForward {
    /// The machine's port.
    pub port: u16,
    /// The machine's loopback host the port is on.
    pub host: String,
    /// The port on this computer's 127.0.0.1.
    pub local_port: u16,
    /// `http://127.0.0.1:<local_port>/`.
    pub url: String,
}

/// `port-list`'s answer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinkForwards {
    pub forwards: Vec<LinkForward>,
}

/// `port-close`'s answer: `closed` is false when no forward had that port.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinkForwardClosed {
    pub port: u16,
    pub host: String,
    pub closed: bool,
}

struct Held {
    forward: LocalPortForward,
    client: Arc<WorkspaceClient>,
    route: RouteId,
    /// The remote directory the route is scoped to, to open it again after a relink.
    root: String,
    /// The session it was opened on: a relink moves only the forwards of an older one.
    session: Weak<ServiceMultiplexer>,
}

impl Held {
    fn record(&self, host: &str, port: u16) -> LinkForward {
        let local_port = self.forward.local_addr().port();
        LinkForward {
            port,
            host: host.to_owned(),
            local_port,
            url: format!("http://127.0.0.1:{local_port}/"),
        }
    }

    async fn close(self) {
        self.forward.shutdown().await;
        let _ = tokio::time::timeout(
            CLOSE_ROUTE_TIMEOUT,
            self.client.request(WorkspaceRequest::CloseRoute { route: self.route }),
        )
        .await;
    }
}

/// A forward between two sessions: its listener ended with the lost session, and the newest
/// relink opens it again on the same local port. It stays listed (and closable) until it is open
/// again: a close while the relink opens it ends the reopened forward.
struct Moving {
    root: String,
    local: SocketAddr,
}

impl Moving {
    fn record(&self, host: &str, port: u16) -> LinkForward {
        let local_port = self.local.port();
        LinkForward {
            port,
            host: host.to_owned(),
            local_port,
            url: format!("http://127.0.0.1:{local_port}/"),
        }
    }
}

/// A link's forwards. Answers before the link is up (each forward is refused with why until
/// [`LinkPorts::attach`]); held weakly by the link's socket like the link itself.
#[derive(Default)]
pub struct LinkPorts {
    multiplexer: RwLock<Weak<ServiceMultiplexer>>,
    forwards: Mutex<BTreeMap<(String, u16), Held>>,
    /// Forwards a relink has yet to open on the newest session. A relink that a newer one
    /// overtakes leaves the rest here for it: no forward is lost between two quick relinks.
    moving: Mutex<BTreeMap<(String, u16), Moving>>,
    /// Relinks run one after another.
    relinking: Mutex<()>,
}

impl LinkPorts {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// The link's connection is up: forwards go through `multiplexer` from now on.
    pub fn attach(&self, multiplexer: &Arc<ServiceMultiplexer>) {
        *self.multiplexer.write().unwrap_or_else(PoisonError::into_inner) =
            Arc::downgrade(multiplexer);
    }

    /// Whether `multiplexer` is the newest session's and has not ended.
    fn serves(&self, multiplexer: &Arc<ServiceMultiplexer>) -> bool {
        std::ptr::eq(
            self.multiplexer.read().unwrap_or_else(PoisonError::into_inner).as_ptr(),
            Arc::as_ptr(multiplexer),
        ) && multiplexer.subscribe_fatal().borrow().is_none()
    }

    /// The link opened a new session (the daemon lost the last one) and attached its
    /// `multiplexer` ([`Self::attach`]). Each forward of the lost session is opened again on the
    /// new one, on the same local port, so a URL a person copied keeps working. A forward the new
    /// session refuses (the port's host is gone, the local port was taken meanwhile) is dropped;
    /// the next `port-forward` for it opens a new one. A session that ends meanwhile (or a newer
    /// one attached) stops this relink: the forwards it has not opened wait for the next
    /// relink, none is dropped. Returns the forwards that did not come back.
    pub async fn relink(&self, multiplexer: &Arc<ServiceMultiplexer>) -> Vec<(String, u16)> {
        let _one = self.relinking.lock().await;
        if !self.serves(multiplexer) {
            return Vec::new();
        }
        // Every forward of an older session moves at once, so it stays listed throughout. A
        // forward opened on this session already (after `attach`) stays as it is.
        let ending = {
            let mut forwards = self.forwards.lock().await;
            let mut moving = self.moving.lock().await;
            let older = forwards
                .iter()
                .filter(|(_, held)| !std::ptr::eq(held.session.as_ptr(), Arc::as_ptr(multiplexer)))
                .map(|(key, _)| key.clone())
                .collect::<Vec<_>>();
            let mut ending = Vec::new();
            for key in older {
                if let Some(held) = forwards.remove(&key) {
                    moving
                        .insert(key, Moving { root: held.root, local: held.forward.local_addr() });
                    ending.push(held.forward);
                }
            }
            ending
        };
        // The old routes were the lost session's: only their listeners need to end, and they
        // must end first, so the new ones can take their ports.
        for listener in ending {
            listener.shutdown().await;
        }
        let mut lost = Vec::new();
        let mut tried = std::collections::BTreeSet::new();
        while self.serves(multiplexer) {
            let next = self.moving.lock().await.iter().find_map(|(key, moving)| {
                (!tried.contains(key)).then(|| (key.clone(), moving.root.clone(), moving.local))
            });
            let Some(((host, port), root, local)) = next else { break };
            tried.insert((host.clone(), port));
            let opened = open_forward(multiplexer.clone(), root, &host, port, local).await;
            let mut forwards = self.forwards.lock().await;
            let mut moving = self.moving.lock().await;
            // Closed while it opened: it ends again. A session that ended meanwhile leaves it
            // for the next relink.
            let still_moving = moving.contains_key(&(host.clone(), port));
            match opened {
                Ok(again) if still_moving => {
                    moving.remove(&(host.clone(), port));
                    forwards.insert((host, port), again);
                }
                Ok(again) => {
                    drop((forwards, moving));
                    again.close().await;
                }
                Err(_) if still_moving && self.serves(multiplexer) => {
                    moving.remove(&(host.clone(), port));
                    lost.push((host, port));
                }
                Err(_) => {}
            }
        }
        lost
    }

    /// Forward the machine's `host:port` (host default [`DEFAULT_FORWARD_HOST`], a loopback
    /// address the daemon checks) to 127.0.0.1 and a port this computer picks. A second call for
    /// the same host and port answers the forward it already has.
    pub async fn forward(
        &self,
        port: u16,
        host: Option<String>,
        workspace_root: Option<String>,
    ) -> Result<LinkForward, String> {
        if port == 0 {
            return Err("port-forward needs a port from 1 to 65535".into());
        }
        let host = host.filter(|h| !h.is_empty()).unwrap_or_else(|| DEFAULT_FORWARD_HOST.into());
        let mut forwards = self.forwards.lock().await;
        if let Some(held) = forwards.get(&(host.clone(), port)) {
            return Ok(held.record(&host, port));
        }
        let moving = self.moving.lock().await;
        // A relink is opening it again on the same local port.
        if let Some(moving) = moving.get(&(host.clone(), port)) {
            return Ok(moving.record(&host, port));
        }
        let count = forwards.len() + moving.len();
        drop(moving);
        if count >= MAX_LINK_FORWARDS {
            return Err(format!(
                "this machine already has {MAX_LINK_FORWARDS} forwarded ports; close one with port-close first"
            ));
        }
        let multiplexer = self
            .multiplexer
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .upgrade()
            .ok_or_else(|| "the machine's link is not connected yet".to_owned())?;
        let root = workspace_root
            .filter(|r| !r.is_empty())
            .unwrap_or_else(|| DEFAULT_FORWARD_WORKSPACE_ROOT.into());
        let listen = SocketAddr::from(([127, 0, 0, 1], 0));
        let held = open_forward(multiplexer, root, &host, port, listen).await?;
        let record = held.record(&host, port);
        forwards.insert((host, port), held);
        Ok(record)
    }

    /// Every forward, in (host, port) order.
    pub async fn list(&self) -> LinkForwards {
        let forwards = self.forwards.lock().await;
        let moving = self.moving.lock().await;
        let mut records = forwards
            .iter()
            .map(|((host, port), held)| held.record(host, *port))
            .chain(moving.iter().map(|((host, port), moving)| moving.record(host, *port)))
            .collect::<Vec<_>>();
        records.sort_by(|a, b| (&a.host, a.port).cmp(&(&b.host, b.port)));
        LinkForwards { forwards: records }
    }

    /// Stop forwarding the machine's `host:port`: its listener and connections close.
    pub async fn close(&self, port: u16, host: Option<String>) -> LinkForwardClosed {
        let host = host.filter(|h| !h.is_empty()).unwrap_or_else(|| DEFAULT_FORWARD_HOST.into());
        let held = self.forwards.lock().await.remove(&(host.clone(), port));
        let moving = self.moving.lock().await.remove(&(host.clone(), port));
        let closed = held.is_some() || moving.is_some();
        if let Some(held) = held {
            held.close().await;
        }
        LinkForwardClosed { port, host, closed }
    }
}

/// Opens a route to the machine's `host:port` in `root` and listens for it on `listen`.
async fn open_forward(
    multiplexer: Arc<ServiceMultiplexer>,
    root: String,
    host: &str,
    port: u16,
    listen: SocketAddr,
) -> Result<Held, String> {
    let (client, route) = tokio::time::timeout(
        ROUTE_TIMEOUT,
        open_route(multiplexer.clone(), root.clone(), host, port),
    )
    .await
    .map_err(|_| {
        format!(
            "the machine did not open a route to {host}:{port} within {}s",
            ROUTE_TIMEOUT.as_secs()
        )
    })??;
    let session = Arc::downgrade(&multiplexer);
    match LocalPortForward::bind(multiplexer, route, listen).await {
        Ok(forward) => Ok(Held { forward, client, route, root, session }),
        Err(error) => {
            let _ = tokio::time::timeout(
                CLOSE_ROUTE_TIMEOUT,
                client.request(WorkspaceRequest::CloseRoute { route }),
            )
            .await;
            Err(format!("could not listen on {listen}: {error}"))
        }
    }
}

/// `cmux remote forward`'s route: open `root` and a loopback-only route to `host:port` in it.
/// The client holds the workspace open, so it lives as long as the forward.
async fn open_route(
    multiplexer: Arc<ServiceMultiplexer>,
    root: String,
    host: &str,
    port: u16,
) -> Result<(Arc<WorkspaceClient>, RouteId), String> {
    let client = WorkspaceClient::connect(multiplexer)
        .await
        .map_err(|error| format!("could not reach the machine's daemon: {error}"))?;
    let workspace = match client
        .request(WorkspaceRequest::OpenWorkspace { root: root.clone() })
        .await
        .map_err(|error| format!("the machine refused to open {root}: {error}"))?
    {
        WorkspaceResponse::Workspace { id, .. } => id,
        other => return Err(format!("unexpected open-workspace response: {other:?}")),
    };
    match client
        .request(WorkspaceRequest::CreateRoute {
            workspace,
            host: host.to_owned(),
            port,
            policy: RoutePolicy::LoopbackOnly,
        })
        .await
        .map_err(|error| format!("the machine refused a route to {host}:{port}: {error}"))?
    {
        WorkspaceResponse::RouteCreated { route, .. } => Ok((client, route)),
        other => Err(format!("unexpected create-route response: {other:?}")),
    }
}
