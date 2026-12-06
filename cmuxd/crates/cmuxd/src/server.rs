use crate::handlers::build_router;
use crate::runtime::DaemonRuntime;
use cmuxd_net::{LocalServer, NetError, default_local_endpoint};
use cmuxd_proto::ClientId;
use cmuxd_rpc::{RpcContext, RpcRouter, WireMode, serve_connection};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::sync::watch;

/// Configuration for running a cross-platform `cmuxd` daemon instance.
#[derive(Debug, Clone)]
pub struct DaemonConfig {
    pub socket_path: PathBuf,
    pub state_dir: Option<PathBuf>,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        Self {
            socket_path: default_socket_path(),
            state_dir: None,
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
    next_client: AtomicU64,
}

impl DaemonServer {
    pub fn bind(config: DaemonConfig) -> Result<Self, NetError> {
        let server = LocalServer::bind(&config.socket_path)?;
        let runtime = Arc::new(DaemonRuntime::new(
            server.path().to_path_buf(),
            config.state_dir.as_deref(),
        )?);
        let router = build_router(Arc::clone(&runtime));
        Ok(Self {
            server,
            runtime,
            router,
            next_client: AtomicU64::new(1),
        })
    }

    pub fn socket_path(&self) -> &std::path::Path {
        self.server.path()
    }

    pub fn runtime(&self) -> &Arc<DaemonRuntime> {
        &self.runtime
    }

    /// Accept and dispatch local IPC connections until `shutdown` transitions to `true`.
    pub async fn run_until_shutdown(
        self,
        mut shutdown: watch::Receiver<bool>,
    ) -> std::io::Result<()> {
        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
                accepted = self.server.accept_raw() => {
                    let stream = accepted?;
                    let cid = ClientId::from_counter(self.next_client.fetch_add(1, Ordering::Relaxed));
                    let router = Arc::clone(&self.router);
                    let ctx = RpcContext::local(cid);
                    tokio::spawn(async move {
                        let _ = serve_connection(stream, router, ctx, WireMode::JsonLine).await;
                    });
                }
            }
        }
        self.runtime.terminals.close_all();
        self.runtime.compact_all();
        Ok(())
    }
}
