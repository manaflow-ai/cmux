//! The broker fallback of [`super`] (`acpmux machine broker-forward`), in its own file to keep
//! the forward under the file budget.

use super::*;

// Broker fallback: a lane machine whose carrier answers but whose inbound ssh does not has no
// way left for the broker's `ssh -R` forward, and every client there dials
// `~/.cache/lane-gh/broker.sock`. The daemon watches that socket and, once it has had no listener
// for two reads in a row, serves it itself over the carrier the machine dials out on, the same
// way the held forward does. It never takes a socket that accepts, flips no route default
// (`ssh -R` stays first: its prepare step's `rm -f` of the socket makes the daemon yield), and
// gates nothing on the progress ping: a dead socket is worse than an unchecked one (a ping can
// time out while calls through the same socket answer in about 0.2 s).

/// How often the fallback reads the broker socket.
pub const FALLBACK_EVERY: Duration = Duration::from_secs(30);
/// Reads in a row with no listener before the fallback takes the socket.
pub const FALLBACK_DEAD_READS: u32 = 2;
/// How often a served socket's path is read for the `ssh -R` forward taking it back.
pub const FALLBACK_YIELD_EVERY: Duration = Duration::from_secs(2);

/// `~/.cache/lane-gh/broker.sock`, the `ssh -R` socket every broker client on a lane machine dials.
pub fn broker_socket_path() -> PathBuf {
    held_socket_path().with_file_name("broker.sock")
}

/// What one read of a broker socket found.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SocketRead {
    /// Something accepts there: never touched.
    Listening,
    /// No file, or a socket no one listens on (ENOENT, ECONNREFUSED).
    Dead,
    /// Anything else (not a socket, no permission): left alone, and the count starts over.
    Other,
}

pub fn read_socket(socket: &Path) -> SocketRead {
    use std::os::unix::fs::FileTypeExt;
    match std::fs::symlink_metadata(socket) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => SocketRead::Dead,
        Err(_) => SocketRead::Other,
        Ok(meta) if !meta.file_type().is_socket() => SocketRead::Other,
        // bounded: this local AF_UNIX probe only checks whether the broker forward accepts.
        Ok(_) => match std::os::unix::net::UnixStream::connect(socket) {
            Ok(_) => SocketRead::Listening,
            Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused => SocketRead::Dead,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => SocketRead::Dead,
            Err(_) => SocketRead::Other,
        },
    }
}

/// Whether this machine is a lane-gh broker client (`lane-vm-bootstrap` made
/// `~/.cache/lane-gh/`): a person's Mac or a Cloud machine never runs the fallback.
pub fn is_broker_client(socket: &Path) -> bool {
    socket.parent().is_some_and(Path::is_dir)
}

/// The fallback's owners: `laneGhCarrier` when set, else what `advertised` returns (the peers
/// whose Register ticket names the `lane-gh-broker` service, freshest link first).
pub fn fallback_owners(
    configured: Option<&[String]>,
    advertised: &dyn Fn() -> Vec<String>,
) -> Vec<String> {
    match configured {
        Some(owners) if !owners.is_empty() => owners.to_vec(),
        _ => advertised(),
    }
}

/// Watch `socket` and serve it over the carrier while no one else does (module note above),
/// until `scope` ends. `owners` is read each time the socket is taken.
pub async fn fallback(
    socket: PathBuf,
    owners: Arc<dyn Fn() -> Vec<String> + Send + Sync>,
    daemon: PathBuf,
    records: Option<PathBuf>,
    every: Duration,
    yield_every: Duration,
) {
    let mut dead = 0u32;
    loop {
        match read_socket(&socket) {
            SocketRead::Dead => dead += 1,
            SocketRead::Listening | SocketRead::Other => dead = 0,
        }
        if dead >= FALLBACK_DEAD_READS {
            let names = owners();
            if names.is_empty() {
                tracing::debug!(
                    "lane-gh fallback: {} is dead and no owner is known",
                    socket.display()
                );
            } else if let Err(e) =
                serve_until_yield(&socket, &names, &daemon, records.clone(), yield_every).await
            {
                tracing::warn!("lane-gh fallback: {e:#}");
            } else {
                dead = 0;
            }
        }
        tokio::time::sleep(every).await;
    }
}

/// Bind `socket` and carry its connections to `owners` until the path no longer names the
/// socket bound here (the `ssh -R` forward's `rm -f` and rebind).
async fn serve_until_yield(
    socket: &Path,
    owners: &[String],
    daemon: &Path,
    records: Option<PathBuf>,
    yield_every: Duration,
) -> Result<()> {
    let listener = bind(socket)?;
    let ours = socket_id(socket).context("read the socket just bound")?;
    let owners = Arc::new(Owners::new(owners, records));
    tracing::info!(
        "lane-gh fallback: {} had no listener; serving it over the carrier to {}",
        socket.display(),
        owners.order().join(", then ")
    );
    let gone = async {
        loop {
            tokio::time::sleep(yield_every).await;
            if socket_id(socket) != Some(ours) {
                return;
            }
        }
    };
    tokio::select! {
        r = serve(listener, owners, daemon.to_path_buf()) => r?,
        () = gone => {}
    }
    tracing::info!("lane-gh fallback: {} was taken back; watching it again", socket.display());
    Ok(())
}

/// Start the fallback on a lane-gh broker client, once per daemon, unless `laneGhFallback` is
/// `false`. False when it does not run.
pub fn start_fallback(
    scope: &cmux_scope::Scope,
    enabled: Option<bool>,
    owners: Arc<dyn Fn() -> Vec<String> + Send + Sync>,
) -> bool {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let socket = broker_socket_path();
    if enabled == Some(false) || !is_broker_client(&socket) {
        return false;
    }
    if STARTED.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return false;
    }
    let daemon = crate::config::socket_path();
    let records = Some(records_file(&socket));
    scope.spawn_until_cancelled("lane-gh broker fallback", async move {
        fallback(socket, owners, daemon, records, FALLBACK_EVERY, FALLBACK_YIELD_EVERY).await;
    });
    true
}
