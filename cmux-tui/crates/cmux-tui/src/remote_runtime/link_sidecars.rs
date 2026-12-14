//! What a client link runs beside its local socket: the network watch that tells the link the
//! network changed, the link's own socket (`PATH.admin`: its state, a wait by a caller's
//! deadline and the link's port forwards), and the SSH route record.

use std::fs;
#[cfg(unix)]
use std::fs::OpenOptions;
use std::path::{Path, PathBuf};
use std::sync::Arc;

#[cfg(unix)]
use cmux_remote::admin::{AdminServer, link_admin_socket, serve_link_cell_admin_with_ports};
use cmux_remote::connection::ClientConnection;
use cmux_remote::first_dial::{LinkCell, LinkPhase};
use cmux_remote::link_ports::LinkPorts;
use cmux_remote::network_watch::{self, NetworkWatch};
use cmux_remote::service::ServiceMultiplexer;
use tokio::sync::watch;

/// Started before the link's first dial, so the link's socket answers while it dials (the first
/// dial is a recovery like any later one, cmuxterm-hq#7766), and a network change made while it
/// dials both wakes that dial and still reaches the link once it is up (the first connect and the
/// link are two phases, and a receiver taken in the second would mark that change as seen).
pub(super) struct PendingSidecars {
    watch: NetworkWatch,
    /// What wakes a dial or the link: every network change, and every time the SSH share's dial
    /// saw the host's path come back with no network event (`SshConnectionShare::reachability`).
    wakes: NetworkWatch,
    /// The task that merges the wakes; moved to [`LinkSidecars`] by [`PendingSidecars::attach`].
    merge: Option<cmux_scope::Scope>,
    changes: watch::Receiver<u64>,
    cell: Arc<LinkCell>,
    ports: Arc<LinkPorts>,
    #[cfg(unix)]
    admin: Option<AdminServer>,
}

impl PendingSidecars {
    /// Watch the kernel's network changes and serve the link's state beside `local_socket`. A
    /// link socket that cannot be bound (a path too long, a leased path) leaves the link working
    /// without it. `reachability`: the SSH share's count of paths that came back.
    pub(super) async fn start(
        local_socket: &Path,
        reachability: Option<watch::Receiver<u64>>,
    ) -> Self {
        Self::start_with(NetworkWatch::start(), local_socket, reachability).await
    }

    /// [`PendingSidecars::start`] on a given watch (a test signals a manual one).
    pub(super) async fn start_with(
        watch: NetworkWatch,
        local_socket: &Path,
        reachability: Option<watch::Receiver<u64>>,
    ) -> Self {
        let wakes = NetworkWatch::manual();
        let changes = wakes.subscribe();
        let merge = cmux_scope::Scope::new("remote link wakes");
        merge.spawn_until_cancelled(
            "merge",
            merge_wakes(watch.subscribe(), reachability, wakes.clone()),
        );
        let merge = Some(merge);
        let cell = LinkCell::new();
        let ports = LinkPorts::new();
        #[cfg(unix)]
        let admin =
            serve_link_cell_admin_with_ports(&cell, &ports, link_admin_socket(local_socket))
                .await
                .ok();
        #[cfg(not(unix))]
        let _ = local_socket;
        Self {
            watch,
            wakes,
            merge,
            changes,
            cell,
            ports,
            #[cfg(unix)]
            admin,
        }
    }

    /// The link's socket is bound and answers.
    pub(super) fn answers(&self) -> bool {
        #[cfg(unix)]
        return self.admin.is_some();
        #[cfg(not(unix))]
        false
    }

    /// The link's state, which the first dial publishes.
    pub(super) fn cell(&self) -> &Arc<LinkCell> {
        &self.cell
    }

    /// Every network change from now on, for the SSH share (a master opened before one is not
    /// fresh).
    pub(super) fn network(&self) -> watch::Receiver<u64> {
        self.watch.subscribe()
    }

    /// Every wake ([`PendingSidecars::wakes`]) from now on, for the first dial.
    pub(super) fn wakes(&self) -> watch::Receiver<u64> {
        self.wakes.subscribe()
    }

    /// The first connect succeeded: the link's socket answers for `connection` from now on, its
    /// port forwards go through `multiplexer`, and every network change since
    /// [`PendingSidecars::start`] goes to it.
    pub(super) fn attach(
        mut self,
        connection: &Arc<ClientConnection>,
        multiplexer: &Arc<ServiceMultiplexer>,
    ) -> LinkSidecars {
        self.cell.attach(connection);
        self.ports.attach(multiplexer);
        let changes = self.changes.clone();
        // The network changes' forward to the session: aborted at each relink and at the drop.
        let forwards = cmux_scope::Scope::new("remote link network forward");
        let forward = forwards.spawn_named(
            "network_watch::forward",
            network_watch::forward(changes, Arc::downgrade(connection)),
        );
        LinkSidecars {
            // Held so the kernel watch, which the merge reads, lives as long as the link.
            _watch: self.watch.clone(),
            wakes: self.wakes.clone(),
            merge: self.merge.take(),
            forwards,
            forward,
            ports_relinks: tokio::task::JoinSet::new(),
            cell: self.cell.clone(),
            ports: self.ports.clone(),
            #[cfg(unix)]
            _admin: self.admin.take(),
        }
    }
}

impl Drop for PendingSidecars {
    fn drop(&mut self) {
        // The merge ends with its scope, aborted here (a drop cannot wait for it).
        if let Some(merge) = self.merge.take() {
            let _aborted = merge.abort();
        }
        // A first dial cancelled midway: every waiter returns. A failed one keeps its reason, and
        // after `attach` [`LinkSidecars`] owns the close.
        if matches!(
            self.cell.phase(),
            LinkPhase::Connecting { .. } | LinkPhase::Disconnected { .. }
        ) {
            self.cell.close();
        }
    }
}

/// Ends the forwarding, closes the link's port forwards and unlinks the link socket when
/// dropped.
pub(super) struct LinkSidecars {
    _watch: NetworkWatch,
    wakes: NetworkWatch,
    merge: Option<cmux_scope::Scope>,
    /// The owner of `forward` (and of each one a relink starts in its place).
    forwards: cmux_scope::Scope,
    forward: tokio::task::JoinHandle<()>,
    /// The port forwards' moves to the newest session (`LinkPorts::relink`), beside the
    /// session's serving: a terminal does not wait for the forwards' routes. They run one after
    /// another; one that a newer session overtakes leaves its forwards to the newer one.
    ports_relinks: tokio::task::JoinSet<()>,
    cell: Arc<LinkCell>,
    ports: Arc<LinkPorts>,
    #[cfg(unix)]
    _admin: Option<AdminServer>,
}

impl LinkSidecars {
    /// The link's state, which a relink's dial publishes as the first dial did.
    pub(super) fn cell(&self) -> &Arc<LinkCell> {
        &self.cell
    }

    /// Wakes (network changes, paths that came back) from now on, for a relink's dial.
    pub(super) fn wakes(&self) -> watch::Receiver<u64> {
        self.wakes.subscribe()
    }

    /// A relink connected a new session: the link's socket answers for `connection`, its port
    /// forwards move to `multiplexer` (each opened again on the new session, on the same local
    /// port, beside the session's serving), and network changes go to the new connection.
    pub(super) async fn relink(
        &mut self,
        connection: &Arc<ClientConnection>,
        multiplexer: &Arc<ServiceMultiplexer>,
    ) {
        self.cell.attach(connection);
        // Attached now, so a `port-forward` from here on opens on the new session.
        self.ports.attach(multiplexer);
        while self.ports_relinks.try_join_next().is_some() {}
        let ports = self.ports.clone();
        let multiplexer = multiplexer.clone();
        self.ports_relinks.spawn(async move {
            for (host, port) in ports.relink(&multiplexer).await {
                eprintln!(
                    "remote connect: the forward of {host}:{port} did not open on the new session; forward it again"
                );
            }
        });
        self.forward.abort();
        self.forward = self.forwards.spawn_named(
            "network_watch::forward",
            network_watch::forward(self.wakes.subscribe(), Arc::downgrade(connection)),
        );
    }
}

impl Drop for LinkSidecars {
    fn drop(&mut self) {
        self.forward.abort();
        let _aborted = self.forwards.abort();
        // The merge ends with its scope, aborted here (a drop cannot wait for it).
        if let Some(merge) = self.merge.take() {
            let _aborted = merge.abort();
        }
        self.ports_relinks.abort_all();
        self.cell.close();
    }
}

/// `<socket>.route`: the SSH route a client runtime's local socket tunnels
/// to. Only SSH routes are recorded (no credential is in them); the CLI only
/// prints it, never runs it.
pub(crate) fn tunnel_route_record(socket: &Path) -> PathBuf {
    let mut path = socket.as_os_str().to_owned();
    path.push(".route");
    PathBuf::from(path)
}

pub(super) fn write_tunnel_route(socket: &Path, route: &str) -> Option<PathBuf> {
    if !route.starts_with("ssh://") {
        return None;
    }
    let record = tunnel_route_record(socket);
    let _ = fs::remove_file(&record);
    #[cfg(unix)]
    {
        use std::io::Write as _;
        use std::os::unix::fs::OpenOptionsExt;
        let mut file =
            OpenOptions::new().write(true).create_new(true).mode(0o600).open(&record).ok()?;
        file.write_all(route.as_bytes()).ok()?;
    }
    #[cfg(not(unix))]
    fs::write(&record, route).ok()?;
    Some(record)
}

/// Signals `wakes` for every change of `network` and of `reachability`, until both end.
async fn merge_wakes(
    mut network: watch::Receiver<u64>,
    mut reachability: Option<watch::Receiver<u64>>,
    wakes: NetworkWatch,
) {
    loop {
        tokio::select! {
            changed = network.changed() => {
                if changed.is_err() {
                    break;
                }
            }
            changed = async {
                match reachability.as_mut() {
                    Some(reachability) => reachability.changed().await,
                    None => std::future::pending().await,
                }
            } => {
                if changed.is_err() {
                    reachability = None;
                    continue;
                }
            }
        }
        wakes.signal();
    }
}
