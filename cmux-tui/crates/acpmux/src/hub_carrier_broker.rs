//! The lane-gh broker as a carrier service (RFD 0127 cut 2, decided move 3 of
//! fleet-dogfoods-remote): a lane machine's `lane-gh` reaches the broker on its owner machine as
//! a stream on the pair's held carrier link, where until now the broker host held one
//! `ssh -N -R` forward per machine, which flapped and took minutes to come back after a link loss.
//!
//! - Serving side (the broker host): a stream that names [`CircuitService::LaneGhBroker`] (hello
//!   `{"service":"lane-gh-broker"}`) reaches the broker's own unix socket for the dialing machine,
//!   `client-<machine>.sock` beside the broker's socket, the socket the broker made for that
//!   machine's `ssh -R` forward. The broker takes a call's scope from which socket it came in on
//!   (its `client_socket`), so the machine name must be the dialer's, never the dialer's say: it
//!   is the name the hub's address book lists for the key the Noise handshake proved, and only a
//!   key the book lists under exactly one name gets one. Off unless the owner names the broker's
//!   socket (`laneGhBroker`, `acpmux config --set lane_gh_broker=PATH`).
//! - Dialing side (the lane machine): `_acpmux/remote.pipe` `{machine, service: "lane-gh-broker"}`
//!   on this daemon's unix socket (`cmux_tui_service.rs`), the way `tools/carrier-pipe` opens an
//!   ssh pipe, and `acpmux machine broker-forward OWNER --socket PATH` listens on a unix socket
//!   and opens one such pipe per connection, so `LANE_GH_SOCKET=PATH lane-gh ...` uses it.
//!
//! Opt-in on both ends: the forward keeps working, and nothing here changes which one `lane-gh`
//! uses by default (RFD 0127: each route default flips per surface, after its numbers).
//!
//! [`CircuitService::LaneGhBroker`]: super::CircuitService::LaneGhBroker

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::Instant;

use async_trait::async_trait;

use super::ServiceRefusal;

/// Whether this machine serves its lane-gh broker to the person's other machines, and which
/// socket a machine reaches.
#[async_trait]
pub trait LaneGhBrokerGate: Send + Sync + 'static {
    /// The broker's socket for the machine whose hub `daemonId` is `from` (as the Noise
    /// handshake proved it), or why it may not reach one.
    async fn admit(&self, from: &str) -> Result<PathBuf, ServiceRefusal>;
}

/// This machine's end of a broker stream from `from`: a stream whose first request line is
/// budgeted (see [`Budget`]) and then relayed to the broker's socket.
#[cfg(unix)]
pub(super) async fn open(
    gate: Option<Arc<dyn LaneGhBrokerGate>>,
    from: Option<String>,
) -> Result<tokio::io::DuplexStream, ServiceRefusal> {
    let (socket, machine) = admit_from(gate, from).await?;
    Ok(relay(socket, machine))
}

/// The broker socket the machine `from` (Noise-proven) reaches, and its budget key, or why it
/// may not reach one.
pub(super) async fn admit_from(
    gate: Option<Arc<dyn LaneGhBrokerGate>>,
    from: Option<String>,
) -> Result<(PathBuf, String), ServiceRefusal> {
    match (gate, from) {
        (Some(gate), Some(from)) => Ok((gate.admit(&from).await?, from)),
        (None, _) => Err(off()),
        (Some(_), None) => Err(ServiceRefusal::new(
            "service.unknown_machine",
            "the circuit's machine key is not one this machine admitted",
        )),
    }
}

/// One broker call's stream for `machine` to the broker's `socket`: its first line budgeted
/// (see [`Budget`]), then relayed. A held broker pipe's far end is one of these, made in the
/// pipe host (`hub_carrier_pipe_host.rs`), so the call lives through this daemon's restart.
#[cfg(unix)]
pub(crate) fn relay(socket: PathBuf, machine: String) -> tokio::io::DuplexStream {
    let (client, server) = tokio::io::duplex(PIPE_BYTES);
    scope().spawn_named("lane-gh broker stream", serve(server, socket, machine, Budget::shared()));
    client
}

/// The owner of every broker stream's relay task. Each ends on its own, when either end of the
/// stream closes or the budget refuses its first line.
#[cfg(unix)]
fn scope() -> &'static cmux_scope::Scope {
    static SCOPE: OnceLock<cmux_scope::Scope> = OnceLock::new();
    SCOPE.get_or_init(|| cmux_scope::Scope::new("lane-gh broker streams"))
}

// ---------------------------------------------------------------------------------------------
// The per-caller budget (fleet-dogfoods-remote move 3: "Give broker calls cost lanes and a
// per-caller budget"; durability 4.6: "Cheap reads get their own queue and connection slot").
//
// The Python broker already admits per authenticated VM with pools of its own (hq
// `parts/59-caller-admission.py`: work, waits, creates, reads, fetches, each with a bounded line
// that answers `busy: ... retry after Ns`). Its key is the socket, so over the carrier all of a
// machine's lanes are one caller, and every stream is a connection and a broker thread before the
// broker can say no. This edge is the same idea one step earlier and one key finer: it keeps its
// limits looser than the broker's pools (the broker stays the authority on what it can run) and
// only bounds how many connections one machine, and one `lane` on it, may have open per cost
// lane, so a flood of bulk calls never takes the slots a ping or a read needs.
// ---------------------------------------------------------------------------------------------

/// Bytes the in-process pipe between the carrier stream and the budget task buffers each way.
const PIPE_BYTES: usize = 64 * 1024;

/// The longest first request line read before the call is classified. A line past this is
/// forwarded as it stands (a bulk call whose caller key is the empty lane).
const FIRST_LINE_MAX: usize = 4 * 1024 * 1024;

/// How long a stream may take to send its first line before it is closed without holding a slot
/// (a slot is only taken once the line is read, so an idle stream costs no budget).
const FIRST_LINE_WAIT: Duration = Duration::from_secs(60);

/// The longest one stream may hold its slot (above the longest call lane-gh makes, a merge's 1805 s
/// timeout): past it the stream is cut and the slot goes back, so a dead holder never keeps one.
pub(crate) const STREAM_MAX_HOLD: Duration = Duration::from_secs(1900);

/// How long a stream's caller side may stay open after the broker's side has ended (its answer
/// is out and it closed) before the stream ends and its slot goes back.
const ANSWERED_GRACE: Duration = Duration::from_secs(5);

/// The longest a `lane` field is kept as a budget key (longer is cut), so the table's keys stay
/// small whatever a machine sends.
const LANE_KEY_MAX: usize = 128;

/// The longest a `fetch_id` is kept as a charge key (longer is cut).
const FETCH_ID_MAX: usize = 64;

/// The most caller rows (in-flight or in a rate window) kept before idle ones are dropped.
const CALLER_ROWS_PRUNE_AT: usize = 1024;

/// What the broker's lane-gh clients wait out: the broker's own busy answers read
/// `busy: ... nothing was started, retry after Ns` with a `retry_after` field, and lane-gh's
/// `busy_answer` asks again (jittered, bounded) on exactly that shape.
const BUSY_RETRY_AFTER_S: u64 = 2;

/// Tools that only read (or wait for a read): a call to one is [`Cost::Cheap`]. Everything else,
/// including an unknown tool, a push, a fetch, a ci dispatch and a land, is [`Cost::Bulk`].
const CHEAP_TOOLS: &[&str] = &[
    "get",
    "search_issues",
    "graphql",
    "ci_status",
    "ci_wait",
    "ci_run_status",
    "ci_receipt",
    "ci_log_read",
    "lease_check",
    "lease_metrics",
    "backlog",
    "land_outcomes",
    "rest_breakdown",
    "slack_read",
    // Control reads: a few hundred bytes that gate other work. `content_pause` is asked before
    // every queued PR create and `now_keys` before every key lookup; as bulk calls they waited
    // behind the same machine's routine state syncs and fetches, and a machine whose bulk slots
    // stayed full never learned the pause was off, so its creates queued for hours.
    "content_pause",
    "now_keys",
];

/// Creates: a call to one is bulk, but it may take a slot of the machine's `create_reserve`
/// past `bulk_slots`, so a queued PR create never waits behind the machine's routine state syncs
/// and fetches. A create queued for 9 h is worth more than a state sync (2026-12-10: a machine's
/// outbox held 65 creates while its bulk slots were full of routine calls).
const CREATE_TOOLS: &[&str] = &["pr_create", "pr_reopen", "issue_create"];

/// A call's cost lane. Each lane has slots of its own on a machine, so one never waits on the
/// other.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Cost {
    /// A ping: the liveness probe every broker-forward and lane-gh's failover read. It has slots
    /// of its own, never shared with reads: a ping that shares the cheap share of a lane is
    /// refused whenever that lane's long reads (a `ci_wait` holds its stream up to 540 s) fill
    /// it, and a busy ping reads as "down", so the forward marked a live, busy owner down and
    /// every call it carried failed over (2026-12-11: "busy: this lane already has its share of
    /// cheap calls running" on every ping while the broker answered calls).
    Ping,
    /// A read.
    Cheap,
    /// A write, a git fetch or push, a ci run, a land, and anything not known to be cheap.
    Bulk,
}

impl Cost {
    fn name(self) -> &'static str {
        match self {
            Cost::Ping => "ping",
            Cost::Cheap => "cheap",
            Cost::Bulk => "bulk",
        }
    }
}

/// The knobs of the budget. [`Limits::default`] is what a daemon runs; tests build smaller ones.
#[derive(Clone, Debug)]
pub struct Limits {
    /// Ping streams one machine may have open at once, and one `(machine, lane)` too: a ping is
    /// answered by the broker itself in milliseconds, so these only ever fill in a flood of
    /// forwards (2026-12-10: one machine held 91), and a flood never takes the slots of a read.
    pub ping_slots: usize,
    /// Cheap streams one machine may have open at once, over all its lanes. Reads wait seconds
    /// (a `ci_wait` up to 540 s), so this is generous.
    pub cheap_slots: usize,
    /// Bulk streams one machine may have open at once. Kept at or under the broker's own work and
    /// fetch pools, which stay the authority on what runs.
    pub bulk_slots: usize,
    /// Cheap streams one `(machine, lane)` may have open at once.
    pub caller_cheap_inflight: usize,
    /// Bulk streams one `(machine, lane)` may have open at once, so one lane's burst of pushes
    /// leaves the machine's other lanes their share of `bulk_slots`.
    pub caller_bulk_inflight: usize,
    /// Cheap calls one `(machine, lane)` may start in a minute.
    pub caller_cheap_per_min: usize,
    /// Bulk calls one `(machine, lane)` may start in a minute.
    pub caller_bulk_per_min: usize,
    /// Bulk slots past `bulk_slots` that only a create ([`CREATE_TOOLS`]) may take.
    pub create_reserve: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            ping_slots: 32,
            cheap_slots: 128,
            bulk_slots: 32,
            caller_cheap_inflight: 48,
            caller_bulk_inflight: 12,
            caller_cheap_per_min: 1200,
            caller_bulk_per_min: 120,
            create_reserve: 2,
        }
    }
}

/// How long a rate window is.
const WINDOW: Duration = Duration::from_secs(60);

/// Why a call was not admitted.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refused {
    /// The machine's slots for this cost lane are all held.
    MachineSlots,
    /// This caller already has its share of the lane's slots open.
    CallerInflight,
    /// This caller started its minute's calls.
    CallerRate,
}

/// A refusal and when to ask again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Busy {
    pub why: Refused,
    pub retry_after_s: u64,
}

impl Busy {
    /// The one answer line, in the shape lane-gh's `busy_answer` retries: `ok` false, an error
    /// that starts `busy:` and says nothing was started, and `retry_after`.
    pub fn line(&self, cost: Cost) -> String {
        let what = match self.why {
            Refused::MachineSlots => {
                format!("all of this machine's {} slots are held", cost.name())
            }
            Refused::CallerInflight => {
                format!("this lane already has its share of {} calls running", cost.name())
            }
            Refused::CallerRate => {
                format!("this lane's {} calls this minute are spent", cost.name())
            }
        };
        busy_line(&what, self.retry_after_s)
    }
}

/// A busy answer line for `what`, retry after `retry_after_s`.
fn busy_line(what: &str, retry_after_s: u64) -> String {
    let mut line = serde_json::json!({
        "ok": false,
        "error": format!("busy: {what}; nothing was started, retry after {retry_after_s}s"),
        "retry_after": retry_after_s,
    })
    .to_string();
    line.push('\n');
    line
}

#[derive(Default)]
struct Machine {
    ping: usize,
    cheap: usize,
    bulk: usize,
}

#[derive(Default)]
struct Row {
    inflight: usize,
    started: VecDeque<Instant>,
    /// The fetches charged in this window, each with when: a call of one already here is not
    /// charged again. One `git fetch` through git-remote-lanegh is many `upload_pack` calls (an
    /// advertisement, then a request per batch of wants); counted one by one, a machine's lazy
    /// blob reads spent the 120-a-minute bulk count of its one lane key and its fetches got
    /// "this lane's bulk calls this minute are spent" (2026-12-06 16:27Z).
    fetches: VecDeque<(Instant, String)>,
}

impl Row {
    fn age_out(&mut self, now: Instant) {
        while self.started.front().is_some_and(|t| now.duration_since(*t) >= WINDOW) {
            self.started.pop_front();
        }
        while self.fetches.front().is_some_and(|(t, _)| now.duration_since(*t) >= WINDOW) {
            self.fetches.pop_front();
        }
    }
}

#[derive(Default)]
struct Table {
    machines: HashMap<String, Machine>,
    callers: HashMap<(String, String, Cost), Row>,
}

/// The per-caller budget: per-machine slots for each cost lane, and per `(machine, lane)` an
/// in-flight cap and a per-minute call count.
pub struct Budget {
    limits: Limits,
    table: Mutex<Table>,
}

/// A held admission: the slots go back when it drops.
pub struct Admitted {
    budget: Arc<Budget>,
    machine: String,
    lane: String,
    cost: Cost,
}

impl std::fmt::Debug for Admitted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Admitted({} {} {})", self.machine, self.lane, self.cost.name())
    }
}

impl Drop for Admitted {
    fn drop(&mut self) {
        let mut table = self.budget.table.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(m) = table.machines.get_mut(&self.machine) {
            let n = match self.cost {
                Cost::Ping => &mut m.ping,
                Cost::Cheap => &mut m.cheap,
                Cost::Bulk => &mut m.bulk,
            };
            *n = n.saturating_sub(1);
            if m.ping == 0 && m.cheap == 0 && m.bulk == 0 {
                table.machines.remove(&self.machine);
            }
        }
        let key = (self.machine.clone(), self.lane.clone(), self.cost);
        if let Some(row) = table.callers.get_mut(&key) {
            row.inflight = row.inflight.saturating_sub(1);
        }
    }
}

impl Budget {
    pub fn new(limits: Limits) -> Arc<Self> {
        Arc::new(Self { limits, table: Mutex::new(Table::default()) })
    }

    /// The daemon's one budget, with the default limits.
    fn shared() -> Arc<Self> {
        static SHARED: OnceLock<Arc<Budget>> = OnceLock::new();
        SHARED.get_or_init(|| Budget::new(Limits::default())).clone()
    }

    /// Admit one call of `cost` from `lane` on `machine` at `now`, or say when to ask again. A
    /// cheap call never looks at the bulk slots, nor a bulk call at the cheap ones.
    pub fn admit(
        self: &Arc<Self>,
        machine: &str,
        lane: &str,
        cost: Cost,
        now: Instant,
    ) -> Result<Admitted, Busy> {
        self.admit_in(machine, lane, cost, None, now)
    }

    /// [`Self::admit_in`] for a call that is a create ([`CREATE_TOOLS`]) when `create`: a bulk
    /// create may also take the machine's `create_reserve` slots.
    pub fn admit_call(
        self: &Arc<Self>,
        machine: &str,
        lane: &str,
        cost: Cost,
        fetch: Option<&str>,
        create: bool,
        now: Instant,
    ) -> Result<Admitted, Busy> {
        let extra = if create && cost == Cost::Bulk { self.limits.create_reserve } else { 0 };
        self.admit_with(machine, lane, cost, fetch, extra, now)
    }

    /// [`Self::admit`] for a call that is part of `fetch` (its `fetch_id`): the first call of a
    /// fetch in a window counts toward the caller's minute, the rest of it do not. Every call
    /// still holds a slot while it runs, so the in-flight caps are unchanged.
    pub fn admit_in(
        self: &Arc<Self>,
        machine: &str,
        lane: &str,
        cost: Cost,
        fetch: Option<&str>,
        now: Instant,
    ) -> Result<Admitted, Busy> {
        self.admit_with(machine, lane, cost, fetch, 0, now)
    }

    fn admit_with(
        self: &Arc<Self>,
        machine: &str,
        lane: &str,
        cost: Cost,
        fetch: Option<&str>,
        extra_slots: usize,
        now: Instant,
    ) -> Result<Admitted, Busy> {
        let l = &self.limits;
        let (slots, inflight_cap, per_min) = match cost {
            Cost::Ping => (l.ping_slots, l.ping_slots, l.caller_cheap_per_min),
            Cost::Cheap => (l.cheap_slots, l.caller_cheap_inflight, l.caller_cheap_per_min),
            Cost::Bulk => (l.bulk_slots, l.caller_bulk_inflight, l.caller_bulk_per_min),
        };
        let lane: String = lane.chars().take(LANE_KEY_MAX).collect();
        let mut table = self.table.lock().unwrap_or_else(|e| e.into_inner());
        if table.callers.len() >= CALLER_ROWS_PRUNE_AT {
            table.callers.retain(|_, row| {
                row.age_out(now);
                row.inflight > 0 || !row.started.is_empty()
            });
        }
        let held = table.machines.get(machine).map_or(0, |m| match cost {
            Cost::Ping => m.ping,
            Cost::Cheap => m.cheap,
            Cost::Bulk => m.bulk,
        });
        let key = (machine.to_owned(), lane.clone(), cost);
        let row = table.callers.entry(key.clone()).or_default();
        row.age_out(now);
        let fetch: Option<String> = fetch.map(|f| f.chars().take(FETCH_ID_MAX).collect());
        let charged = fetch.as_ref().is_some_and(|f| row.fetches.iter().any(|(_, g)| g == f));
        let refuse = if !charged && row.started.len() >= per_min {
            let oldest = row.started.front().copied().unwrap_or(now);
            let wait = WINDOW.saturating_sub(now.duration_since(oldest)).as_secs_f64().ceil();
            Some(Busy { why: Refused::CallerRate, retry_after_s: (wait as u64).max(1) })
        } else if row.inflight >= inflight_cap {
            Some(Busy { why: Refused::CallerInflight, retry_after_s: BUSY_RETRY_AFTER_S })
        } else if held >= slots.saturating_add(extra_slots) {
            Some(Busy { why: Refused::MachineSlots, retry_after_s: BUSY_RETRY_AFTER_S })
        } else {
            None
        };
        if let Some(busy) = refuse {
            if row.inflight == 0 && row.started.is_empty() {
                table.callers.remove(&key);
            }
            return Err(busy);
        }
        row.inflight += 1;
        if !charged {
            row.started.push_back(now);
            if let Some(fetch) = fetch {
                row.fetches.push_back((now, fetch));
            }
        }
        let m = table.machines.entry(machine.to_owned()).or_default();
        match cost {
            Cost::Ping => m.ping += 1,
            Cost::Cheap => m.cheap += 1,
            Cost::Bulk => m.bulk += 1,
        }
        drop(table);
        Ok(Admitted { budget: self.clone(), machine: machine.to_owned(), lane, cost })
    }
}

/// A request's cost lane and caller key, from its first line.
#[derive(Debug, PartialEq, Eq)]
pub struct Classified {
    pub cost: Cost,
    pub lane: String,
    /// The `fetch_id` the call names (git-remote-lanegh sends one per git fetch), if any.
    pub fetch: Option<String>,
    /// Whether the call is a create ([`CREATE_TOOLS`]).
    pub create: bool,
}

/// Classify a first request line: `{"op":"ping"}` is a ping, a `call` of a [`CHEAP_TOOLS`] tool
/// is cheap; every other op, tool or line that does not parse is bulk.
pub fn classify(first: &[u8]) -> Classified {
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(first) else {
        return Classified { cost: Cost::Bulk, lane: String::new(), fetch: None, create: false };
    };
    let lane = v.get("lane").and_then(|l| l.as_str()).unwrap_or_default().to_owned();
    let fetch =
        v.get("fetch_id").and_then(|f| f.as_str()).filter(|f| !f.is_empty()).map(str::to_owned);
    let ping = v.get("op").and_then(|o| o.as_str()) == Some("ping");
    let cheap = v.get("op").and_then(|o| o.as_str()) == Some("call")
        && v.get("tool").and_then(|t| t.as_str()).is_some_and(|t| CHEAP_TOOLS.contains(&t));
    let create = v.get("op").and_then(|o| o.as_str()) == Some("call")
        && v.get("tool").and_then(|t| t.as_str()).is_some_and(|t| CREATE_TOOLS.contains(&t));
    let cost = if ping {
        Cost::Ping
    } else if cheap {
        Cost::Cheap
    } else {
        Cost::Bulk
    };
    Classified { cost, lane, fetch, create }
}

/// Read the stream until its first newline (the bytes read, including any past it), or `None`
/// when it closed or stalled before sending any.
async fn read_first_line<R: AsyncRead + Unpin>(client: &mut R) -> Option<Vec<u8>> {
    let read = async {
        let mut got = Vec::new();
        let mut chunk = [0u8; 8192];
        loop {
            let n = client.read(&mut chunk).await.ok()?;
            if n == 0 {
                return (!got.is_empty()).then_some(got);
            }
            let fresh = chunk.get(..n).unwrap_or_default();
            got.extend_from_slice(fresh);
            if fresh.contains(&b'\n') || got.len() >= FIRST_LINE_MAX {
                return Some(got);
            }
        }
    };
    tokio::time::timeout(FIRST_LINE_WAIT, read).await.ok().flatten()
}

#[cfg(unix)]
/// One carrier stream's life: read its first line, take a slot of its cost lane (or answer busy
/// and close), connect to the broker's socket, replay the bytes read, and relay both ways until
/// either side ends. The slot is held for the whole stream.
async fn serve<C>(mut client: C, socket: PathBuf, machine: String, budget: Arc<Budget>)
where
    C: AsyncRead + AsyncWrite + Unpin,
{
    let Some(first) = read_first_line(&mut client).await else { return };
    let line = first.split(|b| *b == b'\n').next().unwrap_or_default();
    let Classified { cost, lane, fetch, create } = classify(line);
    let admitted =
        budget.admit_call(&machine, &lane, cost, fetch.as_deref(), create, Instant::now());
    let _admitted = match admitted {
        Ok(admitted) => admitted,
        Err(busy) => {
            tracing::warn!(
                machine = %machine.get(..8).unwrap_or(&machine),
                lane = %lane,
                cost = cost.name(),
                why = ?busy.why,
                retry_after_s = busy.retry_after_s,
                "lane-gh broker: a call was refused over its caller budget"
            );
            let _ = client.write_all(busy.line(cost).as_bytes()).await;
            let _ = client.shutdown().await;
            return;
        }
    };
    let mut broker = match tokio::net::UnixStream::connect(&socket).await {
        Ok(broker) => broker,
        Err(e) => {
            // A broker restarting: lane-gh waits that out on the busy shape, nothing was sent.
            let line = busy_line(
                &format!("the broker at {} is not listening ({e})", socket.display()),
                BUSY_RETRY_AFTER_S,
            );
            let _ = client.write_all(line.as_bytes()).await;
            let _ = client.shutdown().await;
            return;
        }
    };
    if broker.write_all(&first).await.is_err() {
        return;
    }
    // Each way on its own, so the slot goes back once the broker's side is done: the broker
    // answers and closes, and the caller's side gets ANSWERED_GRACE to end. With
    // copy_bidirectional a caller whose stream never ended (its process gone, its circuit
    // dropped without a close reaching here) held its slot for the daemon's life; a machine's 8
    // bulk slots filled that way while it had no call at the broker at all, and its creates
    // queued for hours behind "all of this machine's bulk slots are held" (2026-12-10).
    let (mut client_read, mut client_write) = tokio::io::split(client);
    let (mut broker_read, mut broker_write) = broker.into_split();
    let up = async move {
        let _ = tokio::io::copy(&mut client_read, &mut broker_write).await;
        let _ = broker_write.shutdown().await;
    };
    let down = async move {
        let _ = tokio::io::copy(&mut broker_read, &mut client_write).await;
        let _ = client_write.shutdown().await;
    };
    // And the whole stream is bounded: a broker side that never ends (no answer, no close) would
    // otherwise keep the slot for good, so past STREAM_MAX_HOLD the stream is cut either way.
    let _ = tokio::time::timeout(STREAM_MAX_HOLD, async move {
        tokio::pin!(up);
        tokio::pin!(down);
        tokio::select! {
            () = &mut down => {
                let _ = tokio::time::timeout(ANSWERED_GRACE, &mut up).await;
            }
            () = &mut up => {
                down.await;
            }
        }
    })
    .await;
}

/// No unix sockets: no broker to reach.
#[cfg(not(unix))]
pub(super) async fn open(
    _gate: Option<Arc<dyn LaneGhBrokerGate>>,
    _from: Option<String>,
) -> Result<tokio::io::DuplexStream, ServiceRefusal> {
    Err(off())
}

fn off() -> ServiceRefusal {
    ServiceRefusal::new(
        "service.off",
        "this machine serves no lane-gh broker to its other machines; its owner sets one with \
         `acpmux config --set lane_gh_broker=PATH` (the broker's socket)",
    )
}

/// The serving gate of a daemon: its config's `laneGhBroker` and its hub address book.
pub struct ConfiguredBrokerGate {
    hub: Weak<crate::hub::Hub>,
}

impl ConfiguredBrokerGate {
    pub fn new(hub: &Arc<crate::hub::Hub>) -> Self {
        Self { hub: Arc::downgrade(hub) }
    }
}

#[async_trait]
impl LaneGhBrokerGate for ConfiguredBrokerGate {
    async fn admit(&self, from: &str) -> Result<PathBuf, ServiceRefusal> {
        let hub =
            self.hub.upgrade().ok_or_else(|| ServiceRefusal::new("service.off", "stopping"))?;
        let configured = hub.config.read().await.lane_gh_broker.clone();
        // A machine a read dropped a moment ago waits for the reads to list it again
        // (`Hub::mesh_book_machine_settled`), as every gate on the book does.
        let _ = hub.mesh_book_machine_settled(from).await;
        let socket = admit(configured.as_deref(), &hub.mesh_book_machines(), from)?;
        // The broker makes a machine's socket only for a machine in its config; none is a
        // machine it does not serve, said as such rather than as a failed connect.
        let exists = {
            let socket = socket.clone();
            tokio::task::spawn_blocking(move || socket.exists()).await.unwrap_or(false)
        };
        if !exists {
            return Err(ServiceRefusal::new(
                "broker.no_client",
                format!(
                    "this machine's lane-gh broker has no socket for that machine ({})",
                    socket.display()
                ),
            ));
        }
        Ok(socket)
    }
}

/// The broker socket the machine whose `daemonId` is `from` reaches, given the configured broker
/// socket and the hub address book's `(daemonId, host)` rows: `client-<host>.sock` beside it.
/// Refused unless the book lists `from` under exactly one plain name.
pub fn admit(
    configured: Option<&str>,
    machines: &[(String, String)],
    from: &str,
) -> Result<PathBuf, ServiceRefusal> {
    let configured = configured.ok_or_else(off)?;
    let broker = broker_socket(configured)?;
    let names: Vec<&str> =
        machines.iter().filter(|(key, _)| key == from).map(|(_, host)| host.as_str()).collect();
    let [host] = names.as_slice() else {
        return Err(ServiceRefusal::new(
            "service.unknown_machine",
            not_once(machines, from, &names),
        ));
    };
    if !plain_name(host) {
        return Err(ServiceRefusal::new(
            "service.unknown_machine",
            "the dialing machine's name is not one a broker socket can have",
        ));
    }
    Ok(broker.with_file_name(format!("client-{host}.sock")))
}

/// Why the book does not name `from` once, in words that tell the two cases apart: its key is in
/// no row (a key the hub has not taken since a restart or rekey, a book read still partial) or in
/// more than one (two daemons under one key, a name the hub lists twice). Without it, hours of
/// bursts of this refusal said only "does not name the dialing machine once": no line said which
/// key or which case, so neither the hub's logs nor the daemon's could attribute one.
fn not_once(machines: &[(String, String)], from: &str, names: &[&str]) -> String {
    let key = from.get(..12).unwrap_or(from);
    if names.is_empty() {
        format!(
            "the hub's address book does not name the dialing machine once: its key {key}... is in \
             none of the book's {} rows",
            machines.len()
        )
    } else {
        format!(
            "the hub's address book does not name the dialing machine once: its key {key}... is \
             listed as {}",
            names.join(", ")
        )
    }
}

/// `configured` as an absolute path (`~/` is this user's home).
fn broker_socket(configured: &str) -> Result<PathBuf, ServiceRefusal> {
    let bad = || {
        ServiceRefusal::new(
            "service.misconfigured",
            format!(
                "laneGhBroker must be an absolute path to the broker's socket, not `{configured}`"
            ),
        )
    };
    let path = match configured.strip_prefix("~/") {
        Some(rest) => {
            Path::new(&std::env::var_os("HOME").filter(|h| !h.is_empty()).ok_or_else(bad)?)
                .join(rest)
        }
        None => PathBuf::from(configured),
    };
    if !path.is_absolute() || path.file_name().is_none() {
        return Err(bad());
    }
    Ok(path)
}

/// A machine name the broker's socket names may hold: letters, digits, `.`, `_` and `-`, not
/// starting with `.`, so it never leaves the broker's directory.
fn plain_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && !name.starts_with('.')
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hub_carrier_broker_tests.rs"]
mod tests;
