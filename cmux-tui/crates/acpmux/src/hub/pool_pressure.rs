//! Part of `Hub`; see `hub/mod.rs`. The pool gateway's model-pool pressure, as the fleet reads it
//! (RFD cmuxterm-hq#24665 sections 3.2 and 3.6): a new Claude session started while Claude is
//! short is warned and pointed at Codex, and an idle background lane sleeps sooner while the pool
//! sheds. Nothing is refused for it, and a live conversation never changes harness.
//!
//! On 2026-11-24 the pool pool's Codex had about 30 idle accounts all day while Claude had 0 to 2,
//! and Claude sessions met 529s and "no non-exhausted claude accounts" 503s. Leo: "fix 529s
//! properly with better designs".
//!
//! The verdict is leo-workspace `tools/pool_pool.py` `pressure()`, which that tool writes into its
//! cache of the gateway's `/_pool/health` (`pool_wire::POOL_CACHE_ENV`, else
//! `the pool health cache`) each time lane placement or the elastic fleet reads it:
//! `{"level": "ok"|"tight"|"shed", "why", "codex_room"}`. acpmux reads that file, never the
//! gateway, and needs no credential. A file older than [`STALE`] or without a verdict means
//! no pressure: everything behaves as before.
//!
//! - Admission (`admission.rs`): a Claude-family create while the level is tight or shed starts
//!   as asked, with a warning (`poolPressure` in `_meta.acpmux.admission`) that suggests
//!   `-m codex` when Codex has room.
//! - Idle (`idle.rs`, `host_level.rs` `idle_period`): while the level is shed, a session that
//!   is no person's, coordinator's, Chief's, leader's or priority lane's (the model pool
//!   priority `background`, `pool_wire::PRIORITY_ENV.rs`) hibernates after [`SHED_IDLE`] instead of the
//!   full idle period, logged with the cause `pool-pressure`. The elastic fleet holds scale-up
//!   while the pool sheds (`tools/lane_elastic.py`), so sleeping lanes free host room for the
//!   work that waits. Its next prompt resumes it as any hibernated chat.
//! - Scale-up (`admission.rs`, `admission_scale_up.rs`; default off,
//!   `ACPMUX_POOL_HOLDS_SCALE_UP=1`): a Claude create past the lane cap does not ask the fleet
//!   for a machine while the level is shed and Codex has no room either ([`holds_scale_up`],
//!   lane_elastic's `pool_hold`): a new host would only start lanes into a pool that answers
//!   529 and 503 (RFD 0205 section 3.6). The create still starts as asked, and the warning says
//!   `scaleUpHeld`.

use super::*;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// A verdict older than this is no verdict (pool_pool's own `STALE`).
const STALE: Duration = Duration::from_secs(600);
/// How long a read of the cache file is kept: the idle pass asks on every wake.
const KEEP: Duration = Duration::from_secs(20);
/// The idle period of a background session while the pool sheds.
pub(super) const SHED_IDLE: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Level {
    Tight,
    Shed,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Pressure {
    pub level: Level,
    pub why: String,
    /// Codex is healthy enough to take new work (pool_pool `codex_healthy`).
    pub codex_room: bool,
    /// Codex's `usable/total`, when known.
    pub codex: Option<String>,
}

/// The verdict in an pool_pool cache document read at `now` (Unix seconds); None when there is
/// none, it is `ok`, or the document is older than [`STALE`].
pub(crate) fn parse(doc: &Value, now: f64) -> Option<Pressure> {
    let at = doc.get("at").and_then(Value::as_f64)?;
    if now - at > STALE.as_secs_f64() {
        return None;
    }
    let p = doc.get("pressure")?;
    let level = match p.get("level").and_then(Value::as_str)? {
        "tight" => Level::Tight,
        "shed" => Level::Shed,
        _ => return None,
    };
    Some(Pressure {
        level,
        why: p.get("why").and_then(Value::as_str).unwrap_or("the pool pool is short").to_owned(),
        codex_room: p.get("codex_room").and_then(Value::as_bool) == Some(true),
        codex: p.get("codex").and_then(Value::as_str).map(str::to_owned),
    })
}

/// Where pool_pool keeps its cache.
fn cache_path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("SR2_POOL_CACHE").filter(|p| !p.is_empty()) {
        return Some(PathBuf::from(p));
    }
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(|h| PathBuf::from(h).join(cmux_upstream_error::pool_wire::POOL_HEALTH_CACHE))
}

/// The verdict in the file at `path` now.
pub(crate) fn read_at(path: &Path) -> Option<Pressure> {
    let bytes = std::fs::read(path).ok()?;
    let doc: Value = serde_json::from_slice(&bytes).ok()?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0);
    parse(&doc, now)
}

/// The current verdict, read from the cache file at most once per [`KEEP`]: one small file
/// read, never a network call.
pub(crate) fn current() -> Option<Pressure> {
    static LAST: std::sync::Mutex<Option<(Instant, Option<Pressure>)>> =
        std::sync::Mutex::new(None);
    let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((at, kept)) = last.as_ref()
        && at.elapsed() < KEEP
    {
        return kept.clone();
    }
    let fresh = cache_path().and_then(|p| read_at(&p));
    *last = Some((Instant::now(), fresh.clone()));
    fresh
}

/// Whether harness family `family` draws on the pool pool's Claude accounts.
pub(crate) fn is_claude(family: &str) -> bool {
    family.trim().to_ascii_lowercase().starts_with("claude")
}

/// The admission warning of a Claude create under `p`.
pub(crate) fn warning(p: &Pressure) -> String {
    let state = match p.level {
        Level::Tight => "tight",
        Level::Shed => "shedding",
    };
    let next = if p.codex_room {
        let codex = p.codex.as_deref().map(|c| format!(" ({c} usable)")).unwrap_or_default();
        format!(
            " Codex has room{codex}: a new lane that need not be Claude can start with `acpmux new -m codex`."
        )
    } else {
        String::new()
    };
    format!(
        "the model pool's Claude is {state} ({}); started on Claude as asked, and its turns may wait or meet 529s.{next}",
        p.why
    )
}

/// The `poolPressure` admission field.
pub(crate) fn field(p: &Pressure) -> Value {
    json!({
        "level": match p.level { Level::Tight => "tight", Level::Shed => "shed" },
        "why": p.why,
        "codexRoom": p.codex_room,
    })
}

/// Whether a session of model pool priority `priority` sleeps after [`SHED_IDLE`] under `p`.
pub(crate) fn sleeps_sooner(p: Option<&Pressure>, priority: &str) -> bool {
    p.is_some_and(|p| p.level == Level::Shed) && priority == crate::pool_priority::BACKGROUND
}

/// The environment switch of the scale-up hold (module docs): on only when set to 1, true,
/// on or yes.
pub(crate) const HOLD_ENV: &str = "ACPMUX_POOL_HOLDS_SCALE_UP";

/// Whether the scale-up hold is switched on in an environment read through `env`.
pub(crate) fn hold_on(env: impl Fn(&str) -> Option<String>) -> bool {
    super::cold_wake::env_flag(env(HOLD_ENV).as_deref()) == Some(true)
}

/// Why a Claude create's scale-up is held under `p`, or None: the pool sheds and Codex has no
/// room either (lane_elastic `pool_hold`'s rule, so the daemon and the fleet scaler agree).
pub(crate) fn holds_scale_up(p: Option<&Pressure>) -> Option<String> {
    let p = p.filter(|p| p.level == Level::Shed && !p.codex_room)?;
    let codex = p.codex.as_deref().unwrap_or("?");
    Some(format!("model pool shedding ({}) and Codex has no room ({codex} usable)", p.why))
}

impl Hub {
    /// The ids live chats report to (`lane.reportsTo`): leaders, which stay up. Kept for
    /// [`KEEP`], so an idle pass under pressure costs one walk of the live chats, not one per
    /// chat.
    fn pool_pressure_leaders(&self) -> Arc<std::collections::HashSet<String>> {
        static LAST: std::sync::Mutex<Option<(Instant, Arc<std::collections::HashSet<String>>)>> =
            std::sync::Mutex::new(None);
        let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, kept)) = last.as_ref()
            && at.elapsed() < KEEP
        {
            return kept.clone();
        }
        let leaders: std::collections::HashSet<String> = self
            .live_session_handles()
            .iter()
            .filter_map(|s| {
                s.read_meta(|m| m.tags.clone()).get(super::REPORTS_TO_TAG).map(|t| t.value.clone())
            })
            .collect();
        let leaders = Arc::new(leaders);
        *last = Some((Instant::now(), leaders.clone()));
        leaders
    }

    /// Whether `session` hibernates after [`SHED_IDLE`] now (module docs): the pool sheds and
    /// it is background work. The pressure is read first, so with none this costs one cached
    /// read.
    pub(super) fn pool_pressure_sleeps(&self, session: &Session) -> bool {
        let pressure = current();
        if !sleeps_sooner(pressure.as_ref(), crate::pool_priority::BACKGROUND) {
            return false;
        }
        // Only the name and the priority tag: a whole `SessionMeta` clone here (its `lastTurn`
        // JSON and tags) ran once per chat on every idle pass and was most of a pressed
        // daemon's CPU (perf, 2026-11-30: 25% of samples in this function, almost all clone
        // and drop).
        let (name, tag) = session.read_meta(|m| {
            // fleet-only-ok: unchanged behavior; this only borrows what the old full-meta clone read.
            (m.name.clone(), m.tags.get(crate::pool_priority::TAG).map(|t| t.value.clone()))
        });
        let leads = usize::from(self.pool_pressure_leaders().contains(&session.id));
        let priority = crate::pool_priority::classify_role(
            &name,
            self.for_a_person(session),
            leads,
            tag.as_deref(),
        );
        // One a coordinator or the person waits on stays up (`wait_edges.rs`).
        let priority = self.inherit_priority(session, priority);
        sleeps_sooner(pressure.as_ref(), priority)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "pool_pressure_tests.rs"]
mod tests;
