//! `_acpmux/ssh_listings {waitMs?}`: the down `ssh://` peers' sessions, read over ssh by this
//! daemon and kept per destination (`cli/ls_ssh.rs` reads one; `cli/ls_far.rs` asks for them).
//!
//! Before, every `acpmux ls` with no machine named forked one ssh login per down peer itself, on
//! every call: a script polling `ls` on a machine with many peers ran 26-50 ssh at once, 46 s wall
//! and 5.3 CPU-s a pass, and the Mac it ran on reached load 32 with 184 ssh processes (Leo,
//! 2026-11-29: "the bigger things is cmux itself right"). Now `ls` makes one socket request and
//! forks nothing; this daemon owns the reads, so their cost follows the peers and the clock, never
//! the callers:
//!
//! - a destination is read at most once per [`FRESH_MS`], however many callers ask, and only
//!   while someone asks (no background polling of a peer nobody lists);
//! - a read that fails is not tried again for [`FAIL_MIN_MS`], doubling per failure in a row up
//!   to [`FAIL_MAX_MS`]: an unreachable peer costs one bounded ssh per backoff, not one per call;
//! - at most [`MAX_READS`] ssh run at once across all peers, each bounded by
//!   [`ls_ssh::LS_DEADLINE`](crate::cli::ls_ssh::LS_DEADLINE), and each rides the peer's ssh
//!   master (`peer_ssh_master.rs`) when its link left one: no login at all;
//! - a caller waits for the reads it is owed by `waitMs` at most, and is answered from what is
//!   kept: a peer whose read is still running, or failed, answers its last rows, marked with
//!   their `asOfMs` (and `stale` when the last read failed), without holding up the rest.
//!
//! Only this machine's own clients may ask (never a Web client or a peer): it starts ssh logins.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use futures::future::{BoxFuture, FutureExt, Shared};
use serde_json::{Value, json};
use tokio::sync::Semaphore;
use tokio::time::Instant;

/// The method name.
pub(crate) const METHOD: &str = "_acpmux/ssh_listings";

/// A destination read this recently is not read again.
pub(crate) const FRESH_MS: u64 = 10_000;
/// The first backoff after a failed read; it doubles per failure in a row.
pub(crate) const FAIL_MIN_MS: u64 = 5_000;
/// The longest backoff.
pub(crate) const FAIL_MAX_MS: u64 = 300_000;
/// Kept rows older than this are not answered: the link's own rows stand instead.
pub(crate) const KEEP_MS: u64 = 15 * 60_000;
/// How many ssh listings run at once on this daemon, across every peer.
pub(crate) const MAX_READS: usize = 4;
/// The longest a caller may ask to wait.
const WAIT_MAX: Duration = Duration::from_secs(10);

type Listing = Result<Vec<Value>, String>;
/// Reads one destination's listing by a deadline (`ls_ssh::read`; tests pass their own).
pub(crate) type Reader = Arc<dyn Fn(&str, Instant) -> Listing + Send + Sync>;
type Flight = Shared<BoxFuture<'static, ()>>;

#[derive(Default)]
struct Entry {
    /// The last good listing and when it was read (ms).
    rows: Option<(u64, Vec<Value>)>,
    /// Why the last read failed, when it did.
    error: Option<String>,
    failures: u32,
    /// No read starts before this (ms).
    next_ms: u64,
    flight: Option<Flight>,
}

/// The kept listings of one daemon.
pub(crate) struct SshListings {
    entries: Mutex<HashMap<String, Entry>>,
    reads: Arc<Semaphore>,
    reader: Reader,
    /// How many reads have started (tests, `daemon stats`).
    started: std::sync::atomic::AtomicU64,
}

fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("acpmux ssh listings"))
}

/// This daemon's.
pub(crate) fn shared() -> &'static Arc<SshListings> {
    static ONE: OnceLock<Arc<SshListings>> = OnceLock::new();
    ONE.get_or_init(|| {
        SshListings::new(Arc::new(|destination, deadline| {
            crate::cli::ls_ssh::read(destination, deadline)
        }))
    })
}

impl SshListings {
    pub(crate) fn new(reader: Reader) -> Arc<Self> {
        Arc::new(Self {
            entries: Mutex::default(),
            reads: Arc::new(Semaphore::new(MAX_READS)),
            reader,
            started: Default::default(),
        })
    }

    /// How many reads have started.
    pub(crate) fn started(&self) -> u64 {
        self.started.load(std::sync::atomic::Ordering::Relaxed)
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Entry>> {
        self.entries.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The listings of `peers`' down ssh ones (`_acpmux/peers` rows), after waiting `wait` at
    /// most for the reads they are owed: `{"peers": [{name, rows, asOfMs?, stale?, error?}]}`.
    pub(crate) async fn answer(self: &Arc<Self>, peers: &[Value], wait: Duration) -> Value {
        let groups = destinations(peers);
        let now = crate::store::now_ms();
        let mut owed = Vec::new();
        {
            let mut entries = self.lock();
            // A destination no longer down drops its entry once no read of it runs.
            entries.retain(|d, e| groups.contains_key(d) || e.flight.is_some());
            for destination in groups.keys() {
                let entry = entries.entry(destination.clone()).or_default();
                if entry.flight.is_none() && now >= entry.next_ms {
                    entry.flight = Some(self.start(destination.clone()));
                }
                if let Some(flight) = &entry.flight {
                    owed.push(flight.clone());
                }
            }
        }
        if !owed.is_empty() && !wait.is_zero() {
            let _ = tokio::time::timeout(
                wait.min(WAIT_MAX),
                futures::future::join_all(owed),
            )
            .await;
        }
        let now = crate::store::now_ms();
        let entries = self.lock();
        let mut out = Vec::new();
        for (destination, names) in &groups {
            let Some(entry) = entries.get(destination) else { continue };
            let kept = entry.rows.as_ref().filter(|(at, _)| now.saturating_sub(*at) <= KEEP_MS);
            // Rows kept from before a read that failed are the peer's last-known copy.
            let stale = entry.error.is_some();
            let error = match (&entry.error, kept, &entry.flight) {
                (Some(e), _, _) => Some(e.clone()),
                (None, None, Some(_)) => Some("its ssh listing is still running".to_owned()),
                (None, None, None) => Some("not read yet".to_owned()),
                (None, Some(_), _) => None,
            };
            for name in names {
                let mut peer = json!({"name": name});
                let fields = peer.as_object_mut().expect("an object");
                if let Some((at, rows)) = kept {
                    let rows: Vec<Value> =
                        rows.iter().cloned().map(|row| mark(name, row, *at, stale)).collect();
                    fields.insert("rows".into(), json!(rows));
                    fields.insert("asOfMs".into(), json!(at));
                    if stale {
                        fields.insert("stale".into(), json!(true));
                    }
                }
                if let Some(e) = &error {
                    fields.insert("error".into(), json!(e));
                }
                out.push(peer);
            }
        }
        json!({"peers": out})
    }

    /// One read of `destination`, detached: it lands in the entry whether or not anyone still
    /// waits for it.
    fn start(self: &Arc<Self>, destination: String) -> Flight {
        self.started.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let this = self.clone();
        let task = scope().spawn_named("acpmux ssh listing", async move {
            let listing = match this.reads.clone().acquire_owned().await {
                Ok(permit) => {
                    let reader = this.reader.clone();
                    let d = destination.clone();
                    let deadline = Instant::now() + crate::cli::ls_ssh::LS_DEADLINE;
                    tokio::task::spawn_blocking(move || {
                        let _permit = permit;
                        reader(&d, deadline)
                    })
                    .await
                    .unwrap_or_else(|e| Err(e.to_string()))
                }
                Err(e) => Err(e.to_string()),
            };
            this.record(&destination, listing);
        });
        async move {
            let _ = task.await;
        }
        .boxed()
        .shared()
    }

    fn record(&self, destination: &str, listing: Listing) {
        let now = crate::store::now_ms();
        let mut entries = self.lock();
        let entry = entries.entry(destination.to_owned()).or_default();
        entry.flight = None;
        match listing {
            Ok(rows) => {
                entry.rows = Some((now, rows));
                entry.error = None;
                entry.failures = 0;
                entry.next_ms = now + FRESH_MS;
            }
            Err(why) => {
                entry.error = Some(why);
                entry.failures = entry.failures.saturating_add(1);
                entry.next_ms = now + backoff_ms(entry.failures);
            }
        }
    }
}

/// A far row as this machine names it (`HOST/NAME`, `via: "ssh"`), with when it was read.
fn mark(host: &str, row: Value, at: u64, stale: bool) -> Value {
    let mut row = crate::cli::ls_ssh::tag(host, row);
    if let Some(fields) = row.as_object_mut() {
        fields.insert("asOfMs".into(), json!(at));
        if stale {
            fields.insert("stale".into(), json!(true));
        }
    }
    row
}

/// The wait after `failures` failed reads in a row.
pub(crate) fn backoff_ms(failures: u32) -> u64 {
    let doublings = failures.saturating_sub(1).min(16);
    FAIL_MIN_MS.saturating_mul(1 << doublings).min(FAIL_MAX_MS)
}

/// The down ssh peers by ssh destination: two peer names on one login are read once.
pub(crate) fn destinations(peers: &[Value]) -> BTreeMap<String, BTreeSet<String>> {
    let mut destinations = BTreeMap::<_, BTreeSet<_>>::new();
    for (name, destination) in crate::cli::ls_ssh::down_ssh_peers(peers) {
        destinations.entry(destination).or_default().insert(name);
    }
    destinations
}

/// The request: refused to a Web client or a peer, answered from this daemon's kept listings.
pub(super) async fn handle(
    hub: &Arc<crate::hub::Hub>,
    conn: &super::Conn,
    params: &Value,
) -> Result<Value, crate::rpc::RpcError> {
    if conn.origin.web_class() {
        return Err(crate::rpc::RpcError::invalid_params(format!(
            "{METHOD} answers this machine's app and unix socket only"
        )));
    }
    let wait = Duration::from_millis(params.get("waitMs").and_then(Value::as_u64).unwrap_or(0));
    Ok(shared().answer(&hub.peers(), wait).await)
}

#[cfg(test)]
#[path = "ssh_listings_tests.rs"]
mod tests;
