//! Spare held pipes (goal weft-first-byte, RFD 0060): a pipe to a held machine's sshd opened
//! ahead of the dial that wants it, so that dial costs no round trip at all.
//!
//! A `remote.pipe` to a port on a held circuit (`hub_carrier_hold.rs`) still paid two round
//! trips before its first byte: the stream's OPEN and ANSWER, then the resume handshake
//! (`cmux_remote::resume_hold`), and only then the far sshd's banner. Over an iroh relay that
//! is about 80 ms each (NOW's weft pass at 07:06Z on 2026-12-01: open p50 80 ms, banner p50
//! 80 ms, first byte p95 0.90 s with the prober loaded), so no tuning of either step gets a
//! kept dial under the goal's 0.07 s. A spare removes both: this daemon keeps, per machine and
//! port it was asked for recently, one held pipe already past both steps, the far sshd's banner
//! read into memory. The next dial to that machine takes it, answers at once and hands the
//! client the banner, and a new spare is opened behind it.
//!
//! What a spare costs: one unauthenticated sshd connection per pair, replaced every
//! [`SPARE_LIFE`] (inside sshd's default `LoginGraceTime` of 120 s), only for a pair dialed in
//! the last [`SPARE_WANTED`] and only while this carrier holds the circuit to that machine (held
//! circuits are opt-in: `ACPMUX_HUB_HOLD_CIRCUITS`). A retired spare ends cleanly (its local
//! side half-closes, sshd closes, both ends drop the pipe) instead of breaking, so the far
//! machine does not park it for [`RESUME_GRACE`]. A spare the far side closed (sshd's grace, the
//! far daemon gone) is seen as it closes and never handed out. A refusal stops the pair's spares
//! until the next real dial: a spare never asks the far machine anything a dial did not just ask.
//! Off unless `ACPMUX_PIPE_SPARES=1` (the fleet sets it beside `ACPMUX_HUB_HOLD_CIRCUITS`).

use std::collections::HashMap;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use cmux_remote::resume_hold::{Held, RESUME_GRACE};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream};
use tokio::sync::{mpsc, oneshot};

/// The port spares are kept for: sshd, which speaks first and is built to hold connections
/// that have not logged in yet.
pub const SPARE_PORT: u16 = 22;

/// How long a spare is offered before it is replaced, well inside sshd's default
/// `LoginGraceTime` (120 s) so sshd never closes one as a dial takes it.
pub const SPARE_LIFE: Duration = Duration::from_secs(60);

/// How long after a pair's last dial its spares are kept: past NOW's weft cadence (15 min).
pub const SPARE_WANTED: Duration = Duration::from_secs(20 * 60);

/// How often a pair's filler looks at its spare.
const SPARE_CHECK: Duration = Duration::from_secs(1);

/// The most bytes a waiting spare reads ahead (an sshd banner is one line).
const FIRST_MAX: usize = 16 * 1024;

/// How long a retired spare waits for the far side to finish it.
const RETIRE_WAIT: Duration = Duration::from_secs(10);

const DUPLEX_BYTES: usize = 64 * 1024;

/// Off with `0`, `false` or `off`.
pub const SPARES_ENV: &str = "ACPMUX_PIPE_SPARES";

/// Whether this daemon keeps spares for pipes to `port`.
pub fn serves(port: u16) -> bool {
    port == SPARE_PORT && enabled(std::env::var(SPARES_ENV).ok().as_deref())
}

/// Off unless turned on (`ACPMUX_PIPE_SPARES=1`), like held circuits themselves.
fn enabled(value: Option<&str>) -> bool {
    matches!(value.map(str::trim), Some("1" | "true" | "on"))
}

fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("remote.pipe spares"))
}

/// A spare a dial took: the pipe's local end, the bytes the far side already sent, and the path
/// the spare's circuit rode.
pub struct Claimed {
    pub io: DuplexStream,
    pub first: Vec<u8>,
    pub via: String,
}

type Ask = oneshot::Sender<(DuplexStream, Vec<u8>)>;

/// One open spare: its watcher holds the pipe's local end until a dial asks for it.
pub struct Spare {
    claim: mpsc::Sender<Ask>,
    dead: Arc<AtomicBool>,
    made: Instant,
    via: String,
}

impl Spare {
    /// Hold a pipe on `first` (already past the carrier's service answer), opened again on a
    /// break by `redial` as any held pipe is (`super::carry_held`), its local end watched here.
    pub fn start<T, D, Fut>(first: T, redial: D, via: String) -> Self
    where
        T: AsyncRead + AsyncWrite + Send + Unpin + 'static,
        D: FnMut() -> Fut + Send + 'static,
        Fut: Future<Output = Result<T, String>> + Send + 'static,
    {
        let (ours, theirs) = tokio::io::duplex(DUPLEX_BYTES);
        scope().spawn_named("remote.pipe spare", async move {
            if let Held::Failed(why) = super::carry_held(theirs, first, redial, RESUME_GRACE).await
            {
                tracing::debug!("remote.pipe: a spare pipe ended: {why}");
            }
        });
        let dead = Arc::new(AtomicBool::new(false));
        let (claim, asks) = mpsc::channel(1);
        scope().spawn_named("remote.pipe spare watch", watch(ours, asks, dead.clone()));
        Self { claim, dead, made: Instant::now(), via }
    }

    fn usable(&self, life: Duration) -> bool {
        !self.dead.load(Ordering::Relaxed) && self.made.elapsed() < life
    }

    async fn take(self) -> Option<Claimed> {
        let (ask, answer) = oneshot::channel();
        self.claim.send(ask).await.ok()?;
        let (io, first) = answer.await.ok()?;
        Some(Claimed { io, first, via: self.via })
    }
}

enum Woke {
    Asked(Option<Ask>),
    Read(std::io::Result<usize>),
}

/// Read what the far side sends ahead into `first` until a dial asks for the pipe, the spare is
/// dropped (retire it), or the far side ends it (dead: never handed out).
async fn watch(mut ours: DuplexStream, mut asks: mpsc::Receiver<Ask>, dead: Arc<AtomicBool>) {
    let mut first = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        let woke = tokio::select! {
            asked = asks.recv() => Woke::Asked(asked),
            read = ours.read(&mut buf) => Woke::Read(read),
        };
        match woke {
            Woke::Asked(Some(ask)) => {
                if dead.load(Ordering::Relaxed) {
                    return;
                }
                if let Err((io, _)) = ask.send((ours, first)) {
                    retire(io).await;
                }
                return;
            }
            Woke::Asked(None) => {
                dead.store(true, Ordering::Relaxed);
                retire(ours).await;
                return;
            }
            Woke::Read(Ok(0) | Err(_)) => {
                dead.store(true, Ordering::Relaxed);
                return;
            }
            Woke::Read(Ok(n)) => {
                first.extend_from_slice(&buf[..n]);
                if first.len() > FIRST_MAX {
                    dead.store(true, Ordering::Relaxed);
                    retire(ours).await;
                    return;
                }
            }
        }
    }
}

/// End a spare nobody took: half-close its local side so the far service sees EOF and closes,
/// and read to the far side's end, so the pipe finishes on both ends instead of breaking.
async fn retire(mut io: DuplexStream) {
    let _ = io.shutdown().await;
    let mut sink = [0u8; 4096];
    let _ = tokio::time::timeout(RETIRE_WAIT, async {
        while matches!(io.read(&mut sink).await, Ok(n) if n > 0) {}
    })
    .await;
}

#[derive(Default)]
struct Pair {
    spare: Option<Spare>,
    wanted_until: Option<Instant>,
    filling: bool,
}

/// This daemon's spares, by (machine, port).
pub struct Spares {
    pairs: Mutex<HashMap<(String, u16), Pair>>,
    life: Duration,
    wanted: Duration,
    check: Duration,
}

impl Spares {
    pub fn new(life: Duration, wanted: Duration, check: Duration) -> Arc<Self> {
        Arc::new(Self { pairs: Mutex::new(HashMap::new()), life, wanted, check })
    }

    fn pairs(&self) -> std::sync::MutexGuard<'_, HashMap<(String, u16), Pair>> {
        self.pairs.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The pair's spare, if one is open and still fresh; it is the caller's from here.
    pub async fn take(&self, daemon: &str, port: u16) -> Option<Claimed> {
        let spare = self.pairs().get_mut(&(daemon.to_owned(), port))?.spare.take()?;
        if !spare.usable(self.life) {
            return None;
        }
        spare.take().await
    }

    /// Whether the pair has a fresh spare now.
    pub fn ready(&self, daemon: &str, port: u16) -> bool {
        self.pairs()
            .get(&(daemon.to_owned(), port))
            .and_then(|pair| pair.spare.as_ref())
            .is_some_and(|spare| spare.usable(self.life))
    }

    /// A dial to the pair just happened: keep a spare open for it for the next [`SPARE_WANTED`],
    /// opened by `make`, while `held` says the machine's circuit is held.
    pub fn want<M, Fut, H>(self: &Arc<Self>, daemon: &str, port: u16, make: M, held: H)
    where
        M: Fn() -> Fut + Send + 'static,
        Fut: Future<Output = Result<Spare, String>> + Send + 'static,
        H: Fn() -> bool + Send + 'static,
    {
        let key = (daemon.to_owned(), port);
        {
            let mut pairs = self.pairs();
            let pair = pairs.entry(key.clone()).or_default();
            pair.wanted_until = Some(Instant::now() + self.wanted);
            if pair.filling {
                return;
            }
            pair.filling = true;
        }
        let spares = self.clone();
        scope().spawn_named("remote.pipe spare fill", async move {
            spares.fill(key, make, held).await;
        });
    }

    async fn fill<M, Fut, H>(self: Arc<Self>, key: (String, u16), make: M, held: H)
    where
        M: Fn() -> Fut,
        Fut: Future<Output = Result<Spare, String>>,
        H: Fn() -> bool,
    {
        loop {
            let holds = held();
            let need = {
                let mut pairs = self.pairs();
                let pair = pairs.entry(key.clone()).or_default();
                let wanted = pair.wanted_until.is_some_and(|until| Instant::now() < until);
                if !wanted || !holds {
                    pair.filling = false;
                    pair.wanted_until = None;
                    drop(pair.spare.take());
                    return;
                }
                !pair.spare.as_ref().is_some_and(|spare| spare.usable(self.life))
            };
            if need {
                match make().await {
                    // The old one, past its life or closed, is dropped here: retired.
                    Ok(spare) => {
                        drop(self.pairs().entry(key.clone()).or_default().spare.replace(spare))
                    }
                    Err(why) => {
                        tracing::debug!(machine = %key.0, port = key.1, "remote.pipe: no spare: {why}");
                        let mut pairs = self.pairs();
                        let pair = pairs.entry(key.clone()).or_default();
                        pair.filling = false;
                        pair.wanted_until = None;
                        drop(pair.spare.take());
                        return;
                    }
                }
            }
            tokio::time::sleep(self.check).await;
        }
    }
}

/// This daemon's spares.
pub fn spares() -> &'static Arc<Spares> {
    static SPARES: OnceLock<Arc<Spares>> = OnceLock::new();
    SPARES.get_or_init(|| Spares::new(SPARE_LIFE, SPARE_WANTED, SPARE_CHECK))
}

/// The `dial` a spare's `remote.pipe` reply carries: a kept stream that cost no round trip.
pub fn dial_json(via: &str) -> serde_json::Value {
    serde_json::json!({"circuit": "kept", "spare": true, "ms": {"stream": 0.0}, "path": via})
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "cmux_tui_service_spare_tests.rs"]
mod tests;
