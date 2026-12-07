use crate::compat_v12::serve_unified_connection;
use crate::compat_v12::tree::V12Meta;
use crate::handlers::build_router;
use crate::noise_server::{BoundNoiseListener, NoiseServerConfig};
use crate::runtime::DaemonRuntime;
use cmuxd_net::{LocalServer, NetError, default_local_endpoint};
use cmuxd_proto::ClientId;
use cmuxd_rpc::{RpcContext, RpcRouter};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::watch;

/// Configuration for running a cross-platform `cmuxd` daemon instance.
#[derive(Debug, Clone)]
pub struct DaemonConfig {
    pub socket_path: PathBuf,
    pub state_dir: Option<PathBuf>,
    pub session_name: String,
    pub exit_with_pid: Option<u32>,
    pub noise: Option<NoiseServerConfig>,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        Self {
            socket_path: default_socket_path(),
            state_dir: None,
            session_name: "cmux-app".to_string(),
            exit_with_pid: None,
            noise: None,
        }
    }
}

pub fn default_socket_path() -> PathBuf {
    default_local_endpoint()
}

/// Running `cmuxd` daemon owning cross-platform local IPC listener, microkernel runtime, and RPC router.
pub struct DaemonServer {
    server: LocalServer,
    runtime: Arc<DaemonRuntime>,
    router: Arc<RpcRouter>,
    v12_meta: Arc<Mutex<V12Meta>>,
    noise_cfg: Option<NoiseServerConfig>,
    next_client: AtomicU64,
}

impl DaemonServer {
    pub fn bind(config: DaemonConfig) -> Result<Self, NetError> {
        let server = LocalServer::bind(&config.socket_path)?;
        let runtime = Arc::new(DaemonRuntime::with_session(
            server.path().to_path_buf(),
            config.state_dir.as_deref(),
            config.session_name,
        )?);
        let router = build_router(Arc::clone(&runtime));
        Ok(Self {
            server,
            runtime,
            router,
            v12_meta: Arc::new(Mutex::new(V12Meta::new(config.state_dir))),
            noise_cfg: config.noise,
            next_client: AtomicU64::new(1),
        })
    }

    pub fn router(&self) -> &Arc<RpcRouter> {
        &self.router
    }

    pub fn socket_path(&self) -> &std::path::Path {
        self.server.path()
    }

    pub fn runtime(&self) -> &Arc<DaemonRuntime> {
        &self.runtime
    }

    /// Accept and dispatch local IPC connections until `shutdown` transitions to `true`.
    pub async fn run_until_shutdown(self, shutdown: watch::Receiver<bool>) -> std::io::Result<()> {
        self.run_until_shutdown_with_noise_notify(shutdown, None)
            .await
    }

    /// Same as `run_until_shutdown`, optionally reporting the bound Noise XX TCP address once ready.
    pub async fn run_until_shutdown_with_noise_notify(
        self,
        mut shutdown: watch::Receiver<bool>,
        noise_addr_tx: Option<tokio::sync::oneshot::Sender<std::net::SocketAddr>>,
    ) -> std::io::Result<()> {
        let (local_tx, mut local_rx) = watch::channel(false);
        let noise_task = if let Some(ncfg) = self.noise_cfg {
            let bound = BoundNoiseListener::bind(ncfg).await?;
            let addr = bound.local_addr();
            eprintln!("cmuxd noise-xx listening on {addr}");
            if let Some(tx) = noise_addr_tx {
                let _ = tx.send(addr);
            }
            let rt_n = Arc::clone(&self.runtime);
            let router_n = Arc::clone(&self.router);
            let rx_n = local_rx.clone();
            Some(tokio::spawn(async move {
                bound.run_until_shutdown(rt_n, router_n, rx_n).await;
            }))
        } else {
            None
        };
        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        let _ = local_tx.send(true);
                        break;
                    }
                }
                _ = local_rx.changed() => {
                    if *local_rx.borrow() {
                        break;
                    }
                }
                accepted = self.server.accept_raw() => {
                    let stream = accepted?;
                    let cid = ClientId::from_counter(self.next_client.fetch_add(1, Ordering::Relaxed));
                    let rt = Arc::clone(&self.runtime);
                    let router = Arc::clone(&self.router);
                    let meta = Arc::clone(&self.v12_meta);
                    let ctx = RpcContext::local(cid);
                    let tx = local_tx.clone();
                    tokio::spawn(async move {
                        let _ = serve_unified_connection(stream, rt, router, meta, ctx, tx).await;
                    });
                }
            }
        }
        if let Some(handle) = noise_task {
            let _ = handle.await;
        }
        // Compact kernel/agent state while still owning the socket, then release the
        // listener immediately so a rapid relaunch (`server ensure`) can bind cleanly
        // while child PTYs finish reaping in parallel.
        self.runtime.compact_all();
        drop(self.server);
        self.runtime.agents.shutdown_all();
        self.runtime.terminals.close_all();
        Ok(())
    }
}
