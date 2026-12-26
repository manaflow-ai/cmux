//! The person's own browsers on this machine's hub carrier (RFD 0083 transport T2): a browser the
//! person enrolled reaches this machine's cmux session, and nothing else here.
//!
//! What lets one in, each on its own:
//! 1. The platform's Register answer names its key in `web_peers`, apart from the machines in
//!    `peers`; the Noise handshake proves the key. Over the relay only, never a direct path.
//! 2. The person allowed browsers on this machine ([`WebSessionGate`], `web_session_service.rs`),
//!    off by default.
//! 3. Its first record names [`CircuitService::CmuxTuiSession`]. Every other first record is
//!    refused: a kept circuit, any other service, and bytes that name none, which on a machine's
//!    circuit are the acpmux listener's.
//! 4. The session daemon took this connection as a remote device's ([`mark_remote`]) before a byte
//!    of the browser's reached it, so it has a paired phone's rights there and not the app's:
//!    private (incognito) workspaces are not shown, and it approves no pairing. The same line holds
//!    it to the hosted page's commands ([`WEB_LANE`], the daemon's `server/web_carrier.rs`): every
//!    other command is refused. Neither mark can be undone on the connection. It is not a sandbox:
//!    a browser that may type in a terminal may do what the person's shell may.
//!
//! The first circuit of each browser posts a notification here ([`notice`]): a browser is added by a
//! sign-in alone, so the person at this machine is told when one that is new to it opens it.
//!
//! What ends a live circuit ([`HubCarrier::browser_ended`]): the consent turned off or the account
//! left (within [`WebTimings::gate_check`]); the key gone from `web_peers`, asked again every
//! [`WebTimings::ask_every`]; no Register answer for [`WebTimings::lapse`]. What was started in the
//! session (a shell, an agent) goes on, as it does when a phone disconnects.

use super::*;

#[path = "hub_carrier_web_notice.rs"]
mod notice;

/// Whether this machine lets the person's browsers reach its cmux-tui session daemon.
#[async_trait]
pub trait WebSessionGate: Send + Sync + 'static {
    /// The session daemon's socket, or why a browser may not have it.
    async fn admit(&self) -> Result<std::path::PathBuf, ServiceRefusal>;
    /// Whether the person still allows it: asked again while a circuit lives.
    async fn allowed(&self) -> bool;
}

/// How closely a live browser circuit is held to what let it in.
#[derive(Debug, Clone, Copy)]
pub struct WebTimings {
    /// How often the person's consent here is read again.
    pub gate_check: Duration,
    /// How old the platform's answer may grow before it is asked again.
    pub ask_every: Duration,
    /// How old it may grow with every ask failing before the circuit ends.
    pub lapse: Duration,
}

impl Default for WebTimings {
    fn default() -> Self {
        Self {
            gate_check: Duration::from_secs(1),
            ask_every: Duration::from_secs(30),
            lapse: Duration::from_secs(300),
        }
    }
}

/// How long the session daemon has to take the remote mark.
// timeout: the daemon answers a local line at once; one that does not is refused rather than let an unmarked connection through.
const MARK_WAIT: Duration = Duration::from_secs(10);
/// The longest answer to it.
const MARK_REPLY_BYTES: usize = 64 * 1024;
const MARK_ID: &str = "web-device";
/// The session daemon's word for a connection held to a browser's own commands.
const WEB_LANE: &str = "web-browser-lane-v1";

impl HubCarrier {
    /// Let the person's browsers reach this machine's session as `gate` decides.
    pub fn set_web_session_gate(&self, gate: Arc<dyn WebSessionGate>, timings: WebTimings) {
        *self.web_session.write().unwrap_or_else(|e| e.into_inner()) = Some((gate, timings));
    }

    /// Answers, with why, once the browser `key` may no longer hold a live circuit.
    async fn browser_ended(
        &self,
        key: &[u8; 32],
        gate: &dyn WebSessionGate,
        timings: WebTimings,
    ) -> &'static str {
        let consent = async {
            loop {
                tokio::time::sleep(timings.gate_check).await;
                if !gate.allowed().await {
                    return "browsers are not allowed here any more";
                }
            }
        };
        let platform = async {
            let mut asked = Instant::now();
            loop {
                tokio::time::sleep(timings.gate_check).await;
                if self.listed(key) != Some(peers::Dialer::Browser) {
                    return "the platform lists this browser no more";
                }
                let answered = self.allowed.read().unwrap_or_else(|e| e.into_inner()).answered;
                let age = answered.map_or(Duration::MAX, |at| at.elapsed());
                if age >= timings.lapse {
                    return "the platform has not answered for this machine";
                }
                if age >= timings.ask_every && asked.elapsed() >= timings.ask_every {
                    asked = Instant::now();
                    self.refresh_peers().await;
                }
            }
        };
        tokio::select! {
            why = consent => why,
            why = platform => why,
        }
    }
}

impl Incoming {
    /// Serve a circuit whose handshake proved the browser `key`.
    pub(super) async fn serve_browser(&self, link: Box<dyn FrameLink>, key: [u8; 32]) {
        let id = public_key_fingerprint(&key);
        // timeout: a browser names its service at once; one that names none holds no circuit.
        let first = tokio::time::timeout(self.carrier.timings.handshake, link.receive()).await;
        let Ok(Ok(Some(first))) = first else {
            let _ = link.close().await;
            return;
        };
        let admitted = match named_service(&first) {
            Some(Ok(CircuitService::CmuxTuiSession)) => self.admit_browser().await,
            _ => Err(ServiceRefusal::new(
                "service.unknown",
                "a browser reaches this machine's cmux session only",
            )),
        };
        let (session, socket, gate, timings) = match admitted {
            Ok(admitted) => admitted,
            Err(refusal) => {
                tracing::info!(target: "audit", browser = %id, "browser circuit refused: {refusal}");
                let _ = link.send(service_answer(&Err(refusal))).await;
                let _ = link.close().await;
                return;
            }
        };
        if link.send(service_answer(&Ok(()))).await.is_err() {
            let _ = link.close().await;
            return;
        }
        tracing::info!(target: "audit", browser = %id, "browser circuit admitted to this machine's session");
        self.carrier.stats.accepted.fetch_add(1, Ordering::Relaxed);
        let ended = async {
            let why = self.carrier.browser_ended(&key, gate.as_ref(), timings).await;
            tracing::info!(target: "audit", browser = %id, "browser circuit ended: {why}");
        };
        // Beside the circuit, which does not wait for it: one request, bounded.
        let told = notice::tell(socket, id.clone());
        tokio::join!(pump_until(link, session, &self.carrier.stats, ended), told);
    }

    /// The session daemon's connection for a browser, already marked a remote device's.
    async fn admit_browser(
        &self,
    ) -> Result<
        (
            impl AsyncRead + AsyncWrite + Send + Unpin + use<>,
            std::path::PathBuf,
            Arc<dyn WebSessionGate>,
            WebTimings,
        ),
        ServiceRefusal,
    > {
        let (gate, timings) =
            self.carrier.web_session.read().unwrap_or_else(|e| e.into_inner()).clone().ok_or_else(
                || ServiceRefusal::new("service.off", "this machine serves no browsers"),
            )?;
        let socket = gate.admit().await?;
        let unreachable = |why: String| {
            ServiceRefusal::new(
                "service.unreachable",
                format!("this machine's cmux session cannot be used: {why}"),
            )
        };
        let mut session = connect_session(&socket).await.map_err(|e| unreachable(e.to_string()))?;
        tokio::time::timeout(MARK_WAIT, mark_remote(&mut session))
            .await
            .map_err(|_| unreachable("it did not answer".into()))?
            .map_err(unreachable)?;
        Ok((session, socket, gate, timings))
    }
}

/// Have the session daemon take this connection as a remote device's, before any byte of the
/// browser's, and hold it to a browser's commands: `set-client-info {remote: true, capabilities:
/// [web-browser-lane-v1]}`, which nothing sent later undoes. The answer is read a byte at a time,
/// so the daemon's next line is left whole for the browser. A daemon that refuses it, does not say
/// `web_lane` back (one from before the list), or answers as it answers the app (naming its
/// `acpmux_socket`, which it tells no remote device), is an error: the browser would have more.
async fn mark_remote<S: AsyncRead + AsyncWrite + Unpin>(session: &mut S) -> Result<(), String> {
    let line = serde_json::json!({
        "id": MARK_ID, "cmd": "set-client-info", "name": "Browser", "remote": true,
        "capabilities": [WEB_LANE],
    });
    session.write_all(format!("{line}\n").as_bytes()).await.map_err(|e| e.to_string())?;
    session.flush().await.map_err(|e| e.to_string())?;
    let mut reply = Vec::with_capacity(128);
    loop {
        match session.read_u8().await.map_err(|e| e.to_string())? {
            b'\n' => break,
            byte if reply.len() < MARK_REPLY_BYTES => reply.push(byte),
            _ => return Err("its answer is too long".into()),
        }
    }
    let reply: serde_json::Value = serde_json::from_slice(&reply).map_err(|e| e.to_string())?;
    let field = |name: &str| reply.get(name);
    let taken = field("id").and_then(serde_json::Value::as_str) == Some(MARK_ID)
        && field("ok").and_then(serde_json::Value::as_bool) == Some(true)
        && field("data").and_then(|data| data.get("web_lane")) == Some(&serde_json::json!(true))
        && field("data").and_then(|data| data.get("acpmux_socket")).is_none();
    if taken { Ok(()) } else { Err("it is older than this cmux and must start again".into()) }
}
