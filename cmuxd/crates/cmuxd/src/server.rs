use crate::compat_v12::projections::flush_launch_snapshot_now;
use crate::compat_v12::serve_unified_connection;
use crate::compat_v12::tree::V12Meta;
use crate::handlers::build_router;
use crate::noise_server::{BoundNoiseListener, NoiseServerConfig};
use crate::runtime::DaemonRuntime;
use cmuxd_conversations::FrontendKey;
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
    pub install_key: Option<FrontendKey>,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        Self {
            socket_path: default_socket_path(),
            state_dir: None,
            session_name: "cmux-app".to_string(),
            exit_with_pid: None,
            noise: None,
            install_key: None,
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
        if let Some(key) = config.install_key {
            runtime.frontend_auth.set_install_key(key);
        }
        let router = build_router(Arc::clone(&runtime));
        let v12_meta = Arc::new(Mutex::new(V12Meta::new(config.state_dir)));
        let _ = flush_launch_snapshot_now(&runtime, &v12_meta);
        Ok(Self {
            server,
            runtime,
            router,
            v12_meta,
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
        let checkpoint_task = if self.runtime.state_dir.is_some() {
            let rt_c = Arc::clone(&self.runtime);
            let meta_c = Arc::clone(&self.v12_meta);
            let mut rx_c = local_rx.clone();
            Some(tokio::spawn(async move {
                let mut tick = tokio::time::interval(std::time::Duration::from_secs(15));
                tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                tick.tick().await;
                loop {
                    tokio::select! {
                        _ = rx_c.changed() => {
                            if *rx_c.borrow() {
                                break;
                            }
                        }
                        _ = tick.tick() => {
                            let rt_b = Arc::clone(&rt_c);
                            let meta_b = Arc::clone(&meta_c);
                            let _ = tokio::task::spawn_blocking(move || {
                                rt_b.checkpoint_terminals(true);
                                let _ = flush_launch_snapshot_now(&rt_b, &meta_b);
                            }).await;
                        }
                    }
                }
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
        let _ = local_tx.send(true);
        if let Some(handle) = checkpoint_task {
            let _ = handle.await;
        }
        if let Some(handle) = noise_task {
            let _ = handle.await;
        }
        // Snapshot live terminal screens/CWDs/titles + v12 metadata + launch snapshot
        // and compact kernel/agent state BEFORE releasing the socket or reaping PTYs,
        // so a rapid relaunch (`server ensure`) immediately restores the exact state.
        self.runtime.checkpoint_terminals(false);
        let active_tid = {
            let store = self.runtime.lock_kernel();
            store.state.active_pane_id().and_then(|pid| {
                let pane = store.state.panes.get(&pid)?;
                let tab_id = pane.active_tab.as_ref()?;
                store.state.tabs.get(tab_id)?.terminal_id.clone()
            })
        };
        if let Some(tid) = active_tid
            && let Some(active_cwd) = self.runtime.terminals.live_cwd(&tid)
        {
            self.v12_meta
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .note_working_dir(&active_cwd);
        }
        self.v12_meta
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .flush_all();
        let _ = flush_launch_snapshot_now(&self.runtime, &self.v12_meta);
        self.runtime.compact_all();
        drop(self.server);
        self.runtime.agents.shutdown_all();
        self.runtime.terminals.close_all();
        Ok(())
    }
}
