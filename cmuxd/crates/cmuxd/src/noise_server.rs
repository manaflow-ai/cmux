//! Noise XX encrypted remote RPC & `EventSeq` resume listener for `cmuxd`.

use crate::runtime::DaemonRuntime;
use cmuxd_net::{FrameTransport, NoiseTransport, PeerAuthStore, PeerIdentity, StaticKeypair};
use cmuxd_proto::{ClientId, EventSeq, StreamFrame};
use cmuxd_rpc::{RpcContext, RpcRouter};
use std::io;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::net::TcpListener;
use tokio::sync::watch;

/// Configuration for the optional Noise XX remote TCP listener on `cmuxd`.
#[derive(Clone)]
pub struct NoiseServerConfig {
    pub listen_addr: String,
    pub keypair: StaticKeypair,
    pub auth: PeerAuthStore,
}

impl std::fmt::Debug for NoiseServerConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NoiseServerConfig")
            .field("listen_addr", &self.listen_addr)
            .field("fingerprint", &self.keypair.fingerprint())
            .field("trusted_peers", &self.auth.len())
            .finish()
    }
}

/// Bound Noise XX TCP listener serving encrypted remote `cmuxd` RPCs and `EventSeq` streams.
pub struct BoundNoiseListener {
    listener: TcpListener,
    local_addr: SocketAddr,
    keypair: Arc<StaticKeypair>,
    auth: Arc<PeerAuthStore>,
}

impl BoundNoiseListener {
    pub async fn bind(cfg: NoiseServerConfig) -> io::Result<Self> {
        let listener = TcpListener::bind(&cfg.listen_addr).await?;
        let local_addr = listener.local_addr()?;
        Ok(Self {
            listener,
            local_addr,
            keypair: Arc::new(cfg.keypair),
            auth: Arc::new(cfg.auth),
        })
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    pub async fn run_until_shutdown(
        self,
        rt: Arc<DaemonRuntime>,
        router: Arc<RpcRouter>,
        mut shutdown: watch::Receiver<bool>,
    ) {
        let next_client = AtomicU64::new(10_000);
        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
                accepted = self.listener.accept() => {
                    let Ok((stream, _peer_addr)) = accepted else {
                        break;
                    };
                    let kp = Arc::clone(&self.keypair);
                    let auth = Arc::clone(&self.auth);
                    let rt_c = Arc::clone(&rt);
                    let router_c = Arc::clone(&router);
                    let cid = ClientId::from_counter(next_client.fetch_add(1, Ordering::Relaxed));
                    tokio::spawn(async move {
                        let Ok(mut transport) = NoiseTransport::accept_responder(stream, &kp, &auth).await else {
                            return;
                        };
                        let peer = match transport.peer_identity() {
                            PeerIdentity::NoisePeer { fingerprint, .. } => {
                                format!("noise:{fingerprint}")
                            }
                            PeerIdentity::LocalUnix { socket_path } => socket_path,
                            PeerIdentity::LocalPipe { pipe_name } => pipe_name,
                        };
                        let ctx = RpcContext::new(cid, peer);
                        serve_noise_frames(&mut transport, &rt_c, &router_c, ctx).await;
                    });
                }
            }
        }
    }
}

async fn serve_noise_frames<T: FrameTransport>(
    transport: &mut T,
    rt: &Arc<DaemonRuntime>,
    router: &Arc<RpcRouter>,
    ctx: RpcContext,
) {
    while let Ok(Some(frame)) = transport.recv_frame().await {
        match frame {
            StreamFrame::Request(req) if req.method == "events.subscribe" => {
                let after = EventSeq(
                    req.params
                        .get("after_seq")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0),
                );
                let (events, head_seq) = {
                    let store = rt.lock_kernel();
                    (store.log.events_after(after).events, store.state.head_seq)
                };
                if transport
                    .send_frame(&StreamFrame::SubscribeAck {
                        from_seq: after,
                        head_seq,
                    })
                    .await
                    .is_err()
                {
                    break;
                }
                for ev in events {
                    if transport.send_frame(&StreamFrame::Event(ev)).await.is_err() {
                        return;
                    }
                }
            }
            StreamFrame::Request(req) => {
                let resp = router.dispatch(ctx.clone(), req).await;
                if transport
                    .send_frame(&StreamFrame::Response(resp))
                    .await
                    .is_err()
                {
                    break;
                }
            }
            StreamFrame::Heartbeat { ts_ms, .. } => {
                let head_seq = EventSeq(rt.workspace_revision());
                if transport
                    .send_frame(&StreamFrame::Heartbeat { ts_ms, head_seq })
                    .await
                    .is_err()
                {
                    break;
                }
            }
            _ => {}
        }
    }
}
