//! The pool budget on the Mac that lends its login (`github_broker.rs`): one agent
//! session reading in a loop cannot spend the hourly pool every other machine's agents, and the
//! person's own `gh`, draw from.
//!
//! The rules are the fleet's (`gh-quota.json`, `tools/gh_quota.py` in leo-workspace), moved into
//! the product so the broker that runs the call is the one that budgets it:
//!
//! - Only reads are charged. Actions that land work (`token`, issue, comment, draft pull request)
//!   are never refused here: a push that waits on a quota is the outage the budget exists to
//!   prevent.
//! - The pools are the Mac's keyring login's, read with `gh api rate_limit` (which GitHub does not
//!   charge) at most once a `READING_TTL`: `core` (REST) and `graphql` (`gh pr view --json` and
//!   `gh repo view --json` spend GraphQL points, not REST calls). Each read is judged against the
//!   pool it spends ([`Pool`], [`pool_of`]). GitHub's Actions endpoints answer from a REST counter
//!   of their own that `rate_limit` does not list; it is read from their answers' headers
//!   ([`Budget::set_pool_reading`]) and, until one is seen, an Actions read is held to `core`.
//!   An App installation token has a pool of its own per repository, so a read that runs with one
//!   is not judged against the keyring's.
//! - The floor is `FLOOR_SHARE` of the limit scaled by how much of the hour is left before the
//!   reset, never under `FLOOR_MIN_SHARE` of it; under `HARD_RESERVE` remaining, no read runs.
//! - The floor is the merge reserve ([`Class`], [`class_of`]): under it a plain read stops, while a
//!   merge-critical one (a single `gh pr view N`, the read a landing makes before it merges) still
//!   runs down to `HARD_RESERVE`.
//! - A caller (the lane peer and its session) gets `CALLER_READS_PER_HOUR` reads in a rolling hour,
//!   counted always and enforced while the pool has no fresh reading or (for merge-critical reads,
//!   with `MERGE_CRITICAL_EXTRA_PER_HOUR` more) is under its floor: a loop of `gh pr view N` is
//!   still a loop.
//! - Every read is kept in a per-pool ledger ([`Budget::ledger`]): who spent how much of each pool
//!   in the last hour. A `pool` or `floor` refusal names the biggest spender of that pool.
//! - Reads from every caller together start at most `PACE_PER_MINUTE` a minute.
//! - Writes the daemon runs for a local caller with the caller's own token
//!   (`server/github_write.rs`, `acpmux gh-write`) are metered against GitHub's secondary limits
//!   on content-creating requests ([`Budget::admit_write`]): at most `WRITES_PER_MINUTE` a minute
//!   and `WRITES_PER_HOUR` an hour from this machine. A plain write leaves
//!   `MERGE_WRITE_RESERVE_MINUTE` / `MERGE_WRITE_RESERVE_HOUR` of them for merges
//!   ([`write_class_of`]: `gh pr merge` and `PUT .../pulls/N/merge` are merge-critical), so a
//!   loop of comments cannot hold a landing behind it. Writes are kept in the same ledger, as the
//!   `write` row, and never count toward a caller's read cap.
//! - A refusal is `-32044` and names who is over (the caller or the pool), the reading, and when
//!   to ask again, spread over `RETRY_SPREAD` by caller so refused lanes do not all come back in
//!   the same second.

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::{HashMap, VecDeque};
use std::sync::{LazyLock, Mutex};

use serde_json::{Value, json};

use crate::rpc::RpcError;

pub const CALLER_READS_PER_HOUR: usize = 600;
pub const PACE_PER_MINUTE: usize = 170;
pub const MERGE_CRITICAL_EXTRA_PER_HOUR: usize = 60;
pub const HARD_RESERVE: u64 = 500;
pub const FLOOR_SHARE: f64 = 0.15;
pub const FLOOR_MIN_SHARE: f64 = 0.02;
pub const READING_TTL_MS: u64 = 60_000;
pub const RETRY_SPREAD_MS: u64 = 120_000;
/// GitHub's secondary limit on content-creating requests: about 80 a minute and 500 an hour
/// (docs.github.com, "Rate limits for the REST API", secondary rate limits).
pub const WRITES_PER_MINUTE: usize = 80;
pub const WRITES_PER_HOUR: usize = 500;
/// What a plain write leaves of those for merges.
pub const MERGE_WRITE_RESERVE_MINUTE: usize = 10;
pub const MERGE_WRITE_RESERVE_HOUR: usize = 50;
const HOUR_MS: u64 = 3_600_000;
const MINUTE_MS: u64 = 60_000;
/// How many callers' windows are kept; past that the least recently seen goes.
const CALLERS_MAX: usize = 4096;

/// Which of the login's pools a read spends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Pool {
    /// REST (`resources.core`).
    Core,
    /// GraphQL points (`resources.graphql`).
    Graphql,
    /// The REST counter GitHub's Actions endpoints answer from (runs, jobs, logs).
    Actions,
    /// GitHub's secondary limit on content-creating requests (writes, [`Budget::admit_write`]).
    Write,
}

impl Pool {
    pub const ALL: [Pool; 4] = [Pool::Core, Pool::Graphql, Pool::Actions, Pool::Write];

    pub fn name(self) -> &'static str {
        match self {
            Pool::Core => "core",
            Pool::Graphql => "graphql",
            Pool::Actions => "actions",
            Pool::Write => "write",
        }
    }
}

/// The pool `gh ARGS` spends: `gh api graphql` and the `--json` views (`gh` answers them with
/// GraphQL) spend GraphQL points; `gh run`, `gh workflow` and `gh api .../actions/...` the Actions
/// counter; every other `gh api` call REST.
pub fn pool_of<S: AsRef<str>>(args: &[S]) -> Pool {
    let words: Vec<&str> = args.iter().map(AsRef::as_ref).collect();
    match words.first().copied() {
        Some("api") => {
            let path = api_path(words.get(1..).unwrap_or_default());
            let path = path.trim_start_matches('/');
            if path == "graphql" {
                Pool::Graphql
            } else if path.split(['/', '?']).any(|seg| seg == "actions") {
                Pool::Actions
            } else {
                Pool::Core
            }
        }
        Some("run" | "workflow" | "cache") => Pool::Actions,
        Some(_) if words.iter().any(|w| *w == "--json" || w.starts_with("--json=")) => {
            Pool::Graphql
        }
        _ => Pool::Core,
    }
}

/// `gh api`'s endpoint: its first word that is neither a flag nor a flag's value.
fn api_path<'a>(words: &[&'a str]) -> &'a str {
    // `gh api`'s flags that take a value as the next word.
    const VALUED: [&str; 14] = [
        "-X",
        "--method",
        "-H",
        "--header",
        "-f",
        "--raw-field",
        "-F",
        "--field",
        "-q",
        "--jq",
        "-t",
        "--template",
        "--input",
        "--hostname",
    ];
    let mut it = words.iter();
    while let Some(w) = it.next() {
        if VALUED.contains(w) {
            it.next();
        } else if !w.starts_with('-') {
            return w;
        }
    }
    ""
}

/// How much of a pool a read may spend: a plain read stops at the floor (the merge reserve); a
/// merge-critical one runs down to `HARD_RESERVE`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Class {
    Reader,
    MergeCritical,
}

/// The class of `gh ARGS`: a single `gh pr view N` (what a landing reads before `gh pr merge`)
/// is merge-critical; every other read is a reader.
pub fn class_of<S: AsRef<str>>(args: &[S]) -> Class {
    let words: Vec<&str> = args.iter().map(AsRef::as_ref).collect();
    match words.as_slice() {
        ["pr", "view", n, ..] if !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()) => {
            Class::MergeCritical
        }
        _ => Class::Reader,
    }
}

/// The class of a write `gh ARGS`: `gh pr merge` and `gh api -X PUT .../pulls/N/merge` are
/// merge-critical (they may spend the merge reserve); every other write is a plain one.
pub fn write_class_of<S: AsRef<str>>(args: &[S]) -> Class {
    let words: Vec<&str> = args.iter().map(AsRef::as_ref).collect();
    match words.as_slice() {
        ["pr", "merge", ..] => Class::MergeCritical,
        ["api", rest @ ..] => {
            let put = rest
                .windows(2)
                .any(|w| matches!(w, [flag, m] if matches!(*flag, "-X" | "--method") && m.eq_ignore_ascii_case("PUT")))
                || rest.iter().any(|w| {
                    w.strip_prefix("--method=")
                        .or_else(|| w.strip_prefix("-X="))
                        .is_some_and(|m| m.eq_ignore_ascii_case("PUT"))
                });
            let path = api_path(rest);
            let segs: Vec<&str> = path.trim_start_matches('/').split(['/', '?']).collect();
            let merge = segs.windows(3).any(|w| {
                matches!(w, ["pulls", n, "merge"] if !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
            });
            if put && merge { Class::MergeCritical } else { Class::Reader }
        }
        _ => Class::Reader,
    }
}

/// One pool as `gh api rate_limit` (or an Actions answer's headers) last said it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Reading {
    pub limit: u64,
    pub remaining: u64,
    /// When the pool resets, ms since the epoch.
    pub reset_ms: u64,
    /// When it was read, ms since the epoch.
    pub read_ms: u64,
}

impl Reading {
    fn fresh(&self, now_ms: u64) -> bool {
        now_ms.saturating_sub(self.read_ms) <= READING_TTL_MS
    }

    /// The floor under which each caller's own cap holds.
    pub fn floor(&self, now_ms: u64) -> u64 {
        let left = self.reset_ms.saturating_sub(now_ms).min(HOUR_MS) as f64 / HOUR_MS as f64;
        let limit = self.limit as f64;
        (limit * FLOOR_SHARE * left).max(limit * FLOOR_MIN_SHARE) as u64
    }

    fn to_json(self) -> Value {
        json!({"limit": self.limit, "remaining": self.remaining, "resetAt": self.reset_ms, "readAt": self.read_ms})
    }
}

/// Every pool `gh api rate_limit` lists that a read spends, from one call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Readings {
    pub core: Reading,
    pub graphql: Option<Reading>,
}

/// One pool's last hour on this Mac: its limit (from the last reading, if any), the reads it let
/// in, and who spent them, most first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PoolLedger {
    pub pool: Pool,
    pub limit: Option<u64>,
    pub spent: usize,
    pub consumers: Vec<(String, usize)>,
}

impl PoolLedger {
    pub fn to_json(&self) -> Value {
        let consumers: Vec<Value> =
            self.consumers.iter().map(|(c, n)| json!({"caller": c, "calls": n})).collect();
        json!({"pool": self.pool.name(), "limit": self.limit, "spent": self.spent, "consumers": consumers})
    }

    /// The biggest spender, as `(caller, calls)`.
    pub fn top(&self) -> Option<(&str, usize)> {
        self.consumers.first().map(|(c, n)| (c.as_str(), *n))
    }
}

/// Every caller's reads in the last hour (when, and which pool each spent) and every read in the
/// last minute.
#[derive(Default)]
pub struct Budget {
    callers: HashMap<String, VecDeque<(u64, Pool)>>,
    minute: VecDeque<u64>,
    readings: HashMap<Pool, Reading>,
    /// Every write let in the last hour: when, by whom.
    writes: VecDeque<(u64, String)>,
}

impl Budget {
    /// One `rate_limit` answer: `core` and, when it lists it, `graphql`. The Actions counter keeps
    /// its own reading (`rate_limit` does not list it).
    pub fn set_readings(&mut self, readings: Readings) {
        self.readings.insert(Pool::Core, readings.core);
        if let Some(g) = readings.graphql {
            self.readings.insert(Pool::Graphql, g);
        }
    }

    /// A reading of one pool, e.g. the Actions counter from an Actions answer's headers.
    pub fn set_pool_reading(&mut self, pool: Pool, reading: Reading) {
        self.readings.insert(pool, reading);
    }

    pub fn reading(&self, pool: Pool) -> Option<Reading> {
        self.readings.get(&pool).copied()
    }

    /// The fresh reading a read from `pool` is held to: its own, and for the Actions counter
    /// with none yet, core's (the counter it was before GitHub split it).
    fn held_to(&self, pool: Pool, now_ms: u64) -> Option<(Pool, Reading)> {
        let own = self.readings.get(&pool).filter(|r| r.fresh(now_ms)).map(|r| (pool, *r));
        match (own, pool) {
            (Some(o), _) => Some(o),
            (None, Pool::Actions) => self.held_to(Pool::Core, now_ms),
            (None, _) => None,
        }
    }

    /// Each pool's last hour: what every caller spent of it, most first (ties by name).
    pub fn ledger(&self, now_ms: u64) -> Vec<PoolLedger> {
        Pool::ALL
            .iter()
            .map(|&pool| {
                if pool == Pool::Write {
                    let mut by: HashMap<&str, usize> = HashMap::new();
                    for (t, c) in &self.writes {
                        if now_ms.saturating_sub(*t) < HOUR_MS {
                            *by.entry(c.as_str()).or_default() += 1;
                        }
                    }
                    let mut consumers: Vec<(String, usize)> =
                        by.into_iter().map(|(c, n)| (c.to_owned(), n)).collect();
                    consumers.sort_by_erased(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                    return PoolLedger {
                        pool,
                        limit: Some(WRITES_PER_HOUR as u64),
                        spent: consumers.iter().map(|(_, n)| n).sum(),
                        consumers,
                    };
                }
                let mut consumers: Vec<(String, usize)> = self
                    .callers
                    .iter()
                    .map(|(c, w)| {
                        let n = w
                            .iter()
                            .filter(|(t, p)| *p == pool && now_ms.saturating_sub(*t) < HOUR_MS)
                            .count();
                        (c.clone(), n)
                    })
                    .filter(|(_, n)| *n > 0)
                    .collect();
                consumers.sort_by_erased(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                PoolLedger {
                    pool,
                    limit: self.readings.get(&pool).map(|r| r.limit),
                    spent: consumers.iter().map(|(_, n)| n).sum(),
                    consumers,
                }
            })
            .collect()
    }

    fn pool_ledger(&self, pool: Pool, now_ms: u64) -> PoolLedger {
        // `ledger` has a row for every pool; the empty row only keeps this panic-free.
        self.ledger(now_ms).into_iter().find(|l| l.pool == pool).unwrap_or(PoolLedger {
            pool,
            limit: None,
            spent: 0,
            consumers: Vec::new(),
        })
    }

    /// Whether `caller` may start a read of `class` from `pool` now (`pooled`: it runs with the
    /// login the readings are of); a read let in is counted against that pool.
    pub fn admit_read(
        &mut self,
        caller: &str,
        pool: Pool,
        class: Class,
        pooled: bool,
        now_ms: u64,
    ) -> Result<(), RpcError> {
        while self.minute.front().is_some_and(|t| now_ms.saturating_sub(*t) >= MINUTE_MS) {
            self.minute.pop_front();
        }
        let held = if pooled { self.held_to(pool, now_ms) } else { None };
        let reading = held.map(|(_, r)| r);
        let on = held.map_or(pool, |(p, _)| p);
        if let Some(r) = reading
            && r.remaining <= HARD_RESERVE
        {
            let top = self.pool_ledger(on, now_ms);
            return Err(
                refusal("pool", on, caller, Some(r), r.reset_ms.max(now_ms), now_ms).with_top(&top)
            );
        }
        if self.minute.len() >= PACE_PER_MINUTE {
            let next = self.minute.front().map_or(now_ms, |t| t + MINUTE_MS);
            return Err(refusal("pace", on, caller, reading, next, now_ms));
        }
        let under_floor = reading.is_some_and(|r| r.remaining < r.floor(now_ms));
        // Under the floor (the merge reserve) a plain read stops; a merge-critical one runs on.
        if under_floor
            && class == Class::Reader
            && let Some(r) = reading
        {
            let top = self.pool_ledger(on, now_ms);
            return Err(refusal("floor", on, caller, Some(r), r.reset_ms.max(now_ms), now_ms)
                .with_top(&top));
        }
        // No fresh reading of the pool this read draws from: hold every caller to its cap.
        let capped = under_floor || reading.is_none();
        let cap = match class {
            Class::Reader => CALLER_READS_PER_HOUR,
            Class::MergeCritical => CALLER_READS_PER_HOUR + MERGE_CRITICAL_EXTRA_PER_HOUR,
        };
        if !self.callers.contains_key(caller) && self.callers.len() >= CALLERS_MAX {
            let oldest = self
                .callers
                .iter()
                .min_by_key(|(_, w)| w.back().map_or(0, |(t, _)| *t))
                .map(|(k, _)| k.clone());
            if let Some(k) = oldest {
                self.callers.remove(&k);
            }
        }
        let window = self.callers.entry(caller.to_owned()).or_default();
        while window.front().is_some_and(|(t, _)| now_ms.saturating_sub(*t) >= HOUR_MS) {
            window.pop_front();
        }
        if capped && window.len() >= cap {
            let next = window.front().map_or(now_ms, |(t, _)| t + HOUR_MS);
            return Err(refusal("caller", on, caller, reading, next, now_ms));
        }
        window.push_back((now_ms, pool));
        self.minute.push_back(now_ms);
        // A read spends one from its pool: until the next reading, count it down.
        if let Some(r) = held.and_then(|(p, _)| self.readings.get_mut(&p)) {
            r.remaining = r.remaining.saturating_sub(1);
        }
        Ok(())
    }

    /// Whether `caller` may start a write of `class` now. GitHub's secondary limits are the
    /// machine's, not the caller's: a plain write stops `MERGE_WRITE_RESERVE_*` short of them, a
    /// merge (`Class::MergeCritical`) runs to the limit. A write let in is counted in the ledger's
    /// `write` row.
    pub fn admit_write(&mut self, caller: &str, class: Class, now_ms: u64) -> Result<(), RpcError> {
        while self.writes.front().is_some_and(|(t, _)| now_ms.saturating_sub(*t) >= HOUR_MS) {
            self.writes.pop_front();
        }
        let (minute_cap, hour_cap) = match class {
            Class::MergeCritical => (WRITES_PER_MINUTE, WRITES_PER_HOUR),
            Class::Reader => (
                WRITES_PER_MINUTE - MERGE_WRITE_RESERVE_MINUTE,
                WRITES_PER_HOUR - MERGE_WRITE_RESERVE_HOUR,
            ),
        };
        let in_minute: Vec<u64> = self
            .writes
            .iter()
            .map(|(t, _)| *t)
            .filter(|t| now_ms.saturating_sub(*t) < MINUTE_MS)
            .collect();
        if in_minute.len() >= minute_cap {
            // The write that frees a slot is the one `minute_cap` back from the newest.
            let freeing = in_minute.len().checked_sub(minute_cap).and_then(|at| in_minute.get(at));
            let next = freeing.copied().unwrap_or(now_ms).saturating_add(MINUTE_MS);
            return Err(write_refusal("write_pace", caller, class, next, now_ms));
        }
        if self.writes.len() >= hour_cap {
            let freeing =
                self.writes.len().checked_sub(hour_cap).and_then(|at| self.writes.get(at));
            let next = freeing.map_or(now_ms, |(t, _)| *t).saturating_add(HOUR_MS);
            let top = self.pool_ledger(Pool::Write, now_ms);
            return Err(write_refusal("write_hour", caller, class, next, now_ms).with_top(&top));
        }
        self.writes.push_back((now_ms, caller.to_owned()));
        Ok(())
    }
}

/// `-32044` for a write: `over` is `write_pace` (the minute's) or `write_hour`.
fn write_refusal(over: &str, caller: &str, class: Class, until_ms: u64, now_ms: u64) -> RpcError {
    let retry_ms = until_ms.saturating_sub(now_ms) + spread(caller) / 4;
    let kept = if class == Class::Reader { ", less the share kept for merges" } else { "" };
    let message = match over {
        "write_pace" => format!(
            "this machine started {WRITES_PER_MINUTE} GitHub writes this minute{kept} (GitHub's secondary limit); ask again in {}s",
            retry_ms / 1000
        ),
        _ => format!(
            "this machine started {WRITES_PER_HOUR} GitHub writes this hour{kept} (GitHub's secondary limit); ask again in {}s",
            retry_ms / 1000
        ),
    };
    RpcError::new(-32044, message).with_data(json!({
        "reason": format!("github.budget.{over}"),
        "caller": caller,
        "pool": Pool::Write.name(),
        "retryAfterMs": retry_ms,
        "retryable": true,
    }))
}

/// A caller's share of `RETRY_SPREAD_MS`, the same every time for one caller.
fn spread(caller: &str) -> u64 {
    let h = caller
        .bytes()
        .fold(0xcbf2_9ce4_8422_2325_u64, |h, b| (h ^ u64::from(b)).wrapping_mul(0x100_0000_01b3));
    h % RETRY_SPREAD_MS
}

/// `-32044`: `over` is `caller`, `pace`, `floor` or `pool`. Only a `caller` refusal stays on this caller:
/// another Mac's pool may still serve a `pool` or `pace` one (`server/github_lane.rs`; the lane's own per-session cap on running actions is `github_budget.rs`).
fn refusal(
    over: &str,
    pool: Pool,
    caller: &str,
    reading: Option<Reading>,
    until_ms: u64,
    now_ms: u64,
) -> RpcError {
    let retry_ms = until_ms.saturating_sub(now_ms) + spread(caller);
    let message = match over {
        "caller" => format!(
            "this session used its {CALLER_READS_PER_HOUR} GitHub reads for the hour while the Mac's pool is low; ask again in {}s",
            retry_ms / 1000
        ),
        "pace" => format!(
            "the Mac started {PACE_PER_MINUTE} GitHub reads this minute; ask again in {}s",
            retry_ms / 1000
        ),
        "floor" => format!(
            "the Mac's GitHub {} pool is under its floor, kept for merges (a single `gh pr view N` still runs); ask again in {}s",
            pool.name(),
            retry_ms / 1000
        ),
        _ => format!(
            "the Mac's GitHub {} pool is down to its last {HARD_RESERVE} calls, kept for pushes and merges; ask again in {}s",
            pool.name(),
            retry_ms / 1000
        ),
    };
    RpcError::new(-32044, message).with_data(json!({
        "reason": format!("github.budget.{over}"),
        "caller": caller,
        "pool": pool.name(),
        "retryAfterMs": retry_ms,
        "retryable": true,
        "reading": reading.map(Reading::to_json),
    }))
}

trait WithTop {
    fn with_top(self, ledger: &PoolLedger) -> Self;
}

impl WithTop for RpcError {
    /// A `pool` or `floor` refusal names who spent the pool: "; the biggest spender of it on this
    /// Mac in the last hour: CALLER, N of M calls (P%)".
    fn with_top(mut self, ledger: &PoolLedger) -> Self {
        let Some((caller, calls)) = ledger.top() else { return self };
        let of = ledger.spent.max(1);
        self.message.push_str(&format!(
            "; the biggest spender of it on this Mac in the last hour: {caller}, {calls} of {of} calls ({}%)",
            calls * 100 / of
        ));
        if let Some(Value::Object(data)) = self.data.as_mut() {
            data.insert("topSpender".into(), json!({"caller": caller, "calls": calls, "of": of}));
        }
        self
    }
}

static BUDGET: LazyLock<Mutex<Budget>> = LazyLock::new(Default::default);
/// One `gh api rate_limit` at a time.
static READER: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(Default::default);

/// This Mac's per-pool ledger now ([`Budget::ledger`]).
pub fn ledger() -> Vec<PoolLedger> {
    BUDGET.lock().unwrap_or_else(|e| e.into_inner()).ledger(crate::store::now_ms())
}

/// The gate for one write of `class` by `caller` ([`Budget::admit_write`]).
pub fn admit_write(caller: &str, class: Class) -> Result<(), RpcError> {
    BUDGET.lock().unwrap_or_else(|e| e.into_inner()).admit_write(
        caller,
        class,
        crate::store::now_ms(),
    )
}

/// The Mac's gate for one read of `class` by `caller` (`peer/session`) from `pool` that runs with
/// `login`.
pub async fn admit(
    caller: &str,
    pool: Pool,
    class: Class,
    login: &crate::github_app_token::Source,
) -> Result<(), RpcError> {
    let pooled = login.token().is_none();
    if pooled {
        refresh().await;
    }
    BUDGET.lock().unwrap_or_else(|e| e.into_inner()).admit_read(
        caller,
        pool,
        class,
        pooled,
        crate::store::now_ms(),
    )
}

/// The keyring login's pool, read again once the last reading is past `READING_TTL_MS`. A
/// failed read leaves the old one (it goes stale, and every caller is then held to its cap).
async fn refresh() {
    let stale = |now| {
        let b = BUDGET.lock().unwrap_or_else(|e| e.into_inner());
        !b.readings.get(&Pool::Core).is_some_and(|r| r.fresh(now))
    };
    if !stale(crate::store::now_ms()) {
        return;
    }
    let _one = READER.lock().await;
    if !stale(crate::store::now_ms()) {
        return;
    }
    if let Some(r) = read_pool().await {
        BUDGET.lock().unwrap_or_else(|e| e.into_inner()).set_readings(r);
    }
}

async fn read_pool() -> Option<Readings> {
    let mut gh = tokio::process::Command::new("gh");
    gh.args(["api", "rate_limit"]);
    crate::github_broker::login_env(gh.as_std_mut(), None);
    gh.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let out =
        tokio::time::timeout(std::time::Duration::from_secs(10), gh.output()).await.ok()?.ok()?;
    if !out.status.success() {
        return None;
    }
    parse_reading(&out.stdout, crate::store::now_ms())
}

/// `gh api rate_limit`'s answer: the core pool (required) and the GraphQL one (when listed).
pub fn parse_reading(body: &[u8], now_ms: u64) -> Option<Readings> {
    let v: Value = serde_json::from_slice(body).ok()?;
    let resources = v.get("resources")?;
    let one = |r: &Value| -> Option<Reading> {
        Some(Reading {
            limit: r.get("limit")?.as_u64()?,
            remaining: r.get("remaining")?.as_u64()?,
            reset_ms: r.get("reset")?.as_u64()? * 1000,
            read_ms: now_ms,
        })
    };
    Some(Readings {
        core: one(resources.get("core")?)?,
        graphql: resources.get("graphql").and_then(one),
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "github_pool_tests.rs"]
mod tests;
