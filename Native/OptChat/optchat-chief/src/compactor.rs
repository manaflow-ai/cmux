//! A configured Morph Ultra provider can answer text-only compactions
//! directly (see `morph`). The other routes run through acpmux:
//! the team subrouter serves Claude Code clients and answers raw Messages
//! API calls with 429, so on the subrouter each node is built by the normal
//! harness (claude-sr) in its own acpmux session, never by a request that
//! pretends to be Claude Code.
//!
//! One node, one session: `deny-all`, every tool denied, and the
//! compactor's own acpmux preset, which the session REQUIRES (acpmux refuses
//! to start it without the preset). The session signs in with the user's
//! Claude login (no `CLAUDE_CONFIG_DIR` of its own: an empty one has no
//! login); the preset turns off auto-memory, CLAUDE.md files, bundled
//! skills and Claude Code's own refusal fallback, and the slot's project
//! settings deny every tool and every hook. The session's cwd is a slot
//! directory under the system temporary directory, outside any directory
//! with instruction files. The request maps onto the session's prompts.
//! On a Claude harness whose acpmux takes a preset `systemPrompt`, the
//! cached layout: each slot has its own preset, whose system prompt the
//! node sets to the system text plus the context up to the first cache mark
//! (acpmux writes it into its own preset directory and checks its sha256
//! when the session starts), and the first prompt is the rest of the
//! context with one `cache_control` marker at the last mark, then the step
//! (`cached_prompt`). Otherwise the old layout: the system text, the
//! context pieces and the step as one prompt, which a harness with
//! automatic prefix caching (codex) reads back from its cache as long as
//! the prefix is byte-identical; its nodes share one working directory. Each size loop retry is the next prompt in the same session, the
//! reply text the line. `end` (after the node is built or failed) kills the session with
//! purge, deletes its Claude Code transcript and logs its seconds and token
//! use. At most COMPACTOR_SESSIONS sessions live at once across the main and fallback
//! compactors (one `Slots` gate).

mod morph;
pub(crate) use morph::DirectModels;
pub use morph::ReviewAccount;
pub(crate) use morph::configured_models;
pub(crate) use morph::opencode_turn_models;

use std::collections::{BTreeMap, HashMap};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{RecvTimeoutError, channel};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use cmux_chief::acp::AcpmuxEvent;
use optchat_host::{
    CompactModel, CompactRequest, Config, Followup, ModelError, NodeId, PROBE_NODE, Reply,
};
use serde_json::{Value, json};

use crate::acpmux::{AgentPort, Family, Preset, SessionSpec, TurnSignal};
use crate::fold::{TurnFold, Usage, answer_usage};
use crate::paths::{Paths, home_id};

/// The permission policy of every compactor session: a node needs no tool.
pub const POLICY: &str = "deny-all";

/// Longest one compactor prompt may take, the session's start included.
pub const CALL_TIMEOUT: Duration = Duration::from_secs(300);

/// Days the host keeps a compactor transcript that `end` could not delete
/// (a crash): TurnRetention prunes the slot projects past it.
pub const TRANSCRIPT_DAYS: u64 = 1;

/// Claude Code's built-in tools, denied in each compactor slot's project
/// settings so the harness does not offer them (section 4.2: no tools;
/// checked live: a tool denied in project settings leaves the model's list).
/// The interactive ones matter most: acpmux keeps questions and plan
/// approval for a human under every policy, so one call would hang the
/// node (and, under rule 3, every turn) until `CALL_TIMEOUT`. The
/// `deny-all` policy refuses any call that still happens, and the start-up
/// probe reports any tool or MCP server the session still offers.
pub const DENIED_TOOLS: [&str; 48] = [
    "Agent",
    "AskUserQuestion",
    "Bash",
    "BashOutput",
    "CronCreate",
    "CronDelete",
    "CronList",
    "DesignSync",
    "Edit",
    "EnterPlanMode",
    "EnterWorktree",
    "ExitPlanMode",
    "ExitWorktree",
    "Glob",
    "Grep",
    "KillShell",
    "LS",
    "LSP",
    "ListAgents",
    "ListMcpResourcesTool",
    "Monitor",
    "MultiEdit",
    "NotebookEdit",
    "NotebookRead",
    "PushNotification",
    "Read",
    "ReadMcpResourceTool",
    "RemoteTrigger",
    "ReportFindings",
    "ScheduleWakeup",
    "SendMessage",
    "Skill",
    "SlashCommand",
    "Task",
    "TaskCreate",
    "TaskGet",
    "TaskList",
    "TaskOutput",
    "TaskStop",
    "TaskUpdate",
    "TeamCreate",
    "TeamDelete",
    "TodoWrite",
    "ToolSearch",
    "WebFetch",
    "WebSearch",
    "Workflow",
    "Write",
];

/// How compactor sessions start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompactorSpec {
    /// Session names are `<name>-<node>` (`<name>-probe` for the probe).
    pub name: String,
    /// Where the slot working directories live (`<work>/slot-<k>`): outside
    /// the home, so no CLAUDE.md of a parent directory loads.
    pub work: PathBuf,
    /// Actual turn working directory for Pi project account checks.
    pub turn_session: PathBuf,
    /// Claude Code configuration directories a node's transcript may land
    /// in (under `projects/`), each cleaned when the node ends: the
    /// compactor's own `CLAUDE_CONFIG_DIR`, and the user's Claude home,
    /// because `sr claude proxy` (claude-sr) resets `CLAUDE_CONFIG_DIR` to it.
    pub transcript_dirs: Vec<PathBuf>,
    /// The base name of the acpmux presets compactor sessions require: slot
    /// `k` uses `<preset>-slot-<k>` (`slot_preset`).
    pub preset: String,
    pub harness: String,
    /// The harness's family as acpmux reports it (`acpmux::harness_family`).
    pub family: Family,
    /// Codex: the slots' own `CODEX_HOME`s live under it (`<dir>/slot-<k>`,
    /// `codex_slot_home`), emptied but for their configuration around
    /// every node.
    pub codex_home: PathBuf,
    pub model: Option<String>,
    /// acpmux's `effort` (`COMPACTOR_EFFORT` by default on a Claude or
    /// codex harness, `OPTCHAT_COMPACTOR_EFFORT` overrides); None leaves the
    /// harness's own default.
    pub effort: Option<String>,
    /// Longest one prompt may take.
    pub timeout: Duration,
    /// This Chief's home id: the `cmux.chief` tag on every compactor session.
    pub chief: String,
    /// The `env` of the user's Claude Code settings: the slots load no user
    /// setting source, so their project settings carry it.
    pub user_env: BTreeMap<String, String>,
    /// Sessions at the fast service tier (`compactor_speed` fast).
    pub fast: bool,
    /// Added to a slot for its preset, working directory and codex home:
    /// each family compaction follows has its own range
    /// (`compactor_presets_at`), on the same `Slots` gate.
    pub slot_offset: usize,
}

/// Bound both the live sessions and the requests prepared for them.
/// The host reduces new admissions to two during an interactive turn.
/// OPTCHAT_COMPACTOR_SESSIONS still sets the idle width (1..=JOBS).
pub const COMPACTOR_SESSIONS: usize = 4;

pub fn compactor_sessions() -> usize {
    compactor_sessions_from(std::env::var("OPTCHAT_COMPACTOR_SESSIONS").ok().as_deref())
}

/// Spare slots for warm sessions started ahead (`Slots::with_spares`):
/// `OPTCHAT_COMPACTOR_SPARES` (0 to 16), else `DEFAULT_SPARES`.
pub fn compactor_spares() -> usize {
    std::env::var("OPTCHAT_COMPACTOR_SPARES")
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
        .filter(|n| *n <= 16)
        .unwrap_or(DEFAULT_SPARES)
}

/// No spare slots by default: on a 2,020-message import, 4 spares hid 175
/// of 1,207 Claude Code starts and the import took 26.0 min against 24.2
/// min without (noise), for about 1 GB more memory (cmux-lawrence-2,
/// 2026-10-09). The setting stays for measuring.
pub const DEFAULT_SPARES: usize = 0;

/// Every compactor slot: the active ones and the spares (one preset and
/// working directory each).
pub fn compactor_slot_count() -> usize {
    compactor_sessions() + compactor_spares()
}

/// `compactor_sessions` for a setting value: a number from 1 to JOBS, else
/// the default.
pub fn compactor_sessions_from(value: Option<&str>) -> usize {
    value
        .and_then(|v| v.trim().parse::<usize>().ok())
        .filter(|n| (1..=optchat_core::JOBS).contains(n))
        .unwrap_or(COMPACTOR_SESSIONS)
}

/// Warm sessions the main compactor keeps (`with_warm`): a node takes a
/// Claude Code process that already started instead of waiting for one.
/// Each idle one costs a process (200-400 MB) and holds a slot; most turns
/// end with 1-4 nodes to build, so 4 cover them, and a burst starts the
/// rest cold. A session is never reused across nodes: each node needs a
/// fresh conversation (its system prompt, its view, its task), and neither
/// acpmux nor Claude Code clears one.
pub const WARM_SESSIONS: usize = 4;

/// How long warm sessions outlive the compactor's last work: the next
/// turn's nodes start fast, and an idle Chief does not keep about 0.8 GB of
/// Claude Code processes. `OPTCHAT_COMPACTOR_WARM_IDLE_SECS` sets it.
pub const WARM_IDLE: Duration = Duration::from_secs(600);

/// `WARM_IDLE`, or `OPTCHAT_COMPACTOR_WARM_IDLE_SECS` when it is a number.
pub fn warm_idle() -> Duration {
    std::env::var("OPTCHAT_COMPACTOR_WARM_IDLE_SECS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .map_or(WARM_IDLE, Duration::from_secs)
}

/// Calls a function after a delay, unless stopped first (the compactor's
/// end). Runtime code waits on a condition variable (`ThreadTimer`); tests
/// move time themselves. Never a sleep.
pub trait IdleTimer: Send + Sync {
    /// Calls `f` after `d`, unless `stop` comes first.
    fn after(&self, d: Duration, f: Box<dyn FnOnce() + Send>);
    /// Drops every pending call.
    fn stop(&self);
}

/// The runtime `IdleTimer`: a thread per call, waiting on the stoppable
/// `ProbeDelay`.
#[derive(Default)]
pub struct ThreadTimer {
    delay: Arc<crate::host::ProbeDelay>,
}

impl IdleTimer for ThreadTimer {
    fn after(&self, d: Duration, f: Box<dyn FnOnce() + Send>) {
        let delay = self.delay.clone();
        let _ = std::thread::Builder::new()
            .name("optchat-compact-idle".into())
            .spawn(move || {
                if crate::host::Delay::wait(&*delay, d) {
                    f();
                }
            });
    }

    fn stop(&self) {
        self.delay.stop();
    }
}

/// The session slots of the compactor (`COMPACTOR_SESSIONS`), shared by the main
/// and the fallback compactor. Each slot has its own working directory, so a
/// node's Claude Code project directory holds only that node's transcript.
pub struct Slots {
    /// Routes the Chief switches between share the provider's quota.
    budgets: morph::Budgets,
    state: Mutex<SlotState>,
    freed: Condvar,
    /// Whether the machine is over budget now (`machine_limits`): while it
    /// is, at most `OVER_BUDGET_SESSIONS` nodes work and no warm session
    /// starts.
    over_budget: Box<dyn Fn() -> bool + Send + Sync>,
}

/// Compactor sessions at work while the machine is over budget (CPUs at
/// least 90% busy, or memory pressure): on 2026-12-07 a Chief on a 15-core
/// Mac at load 66-370 ran up to 16 Claude Code compactor sessions at once;
/// 90 of 244 nodes hit `CALL_TIMEOUT` (300 s) with no prompt sent, sessions
/// took up to 139 s to start, and the Chief's own turns slowed with the
/// machine (one took 167 s for 6 tool calls). Two keep the summaries
/// moving without adding 14 processes to a machine that is already full.
pub const OVER_BUDGET_SESSIONS: usize = crate::machine_limits::FLOOR;

/// How often a node waiting behind the over-budget width reads the load
/// again (a freed slot wakes it sooner).
const BUDGET_RECHECK: Duration = Duration::from_secs(5);

/// Nodes that may hold a session now: `max_active`, or while the machine
/// is over budget no more than `OVER_BUDGET_SESSIONS` (never below 1).
pub fn session_width(max_active: usize, over_budget: bool) -> usize {
    if over_budget {
        max_active.clamp(1, OVER_BUDGET_SESSIONS)
    } else {
        max_active
    }
}

/// This machine over budget (`machine_limits::over_budget`), read at most
/// once per `BUDGET_RECHECK` (a few sysctls).
fn machine_over_budget() -> bool {
    static LAST: Mutex<Option<(Instant, bool)>> = Mutex::new(None);
    let mut last = LAST
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some((at, over)) = *last
        && at.elapsed() < BUDGET_RECHECK
    {
        return over;
    }
    let over = crate::machine_limits::this_machine().is_some_and(|m| {
        crate::machine_limits::over_budget(m, crate::machine_limits::load_now()).is_some()
    });
    *last = Some((Instant::now(), over));
    over
}

#[derive(Default)]
struct SlotState {
    /// Each slot (a working directory and preset, one session at a time):
    /// free or not. There are `max_active` plus the spares.
    free: Vec<bool>,
    /// Nodes holding a slot (prompting, or starting their session).
    active: usize,
    /// At most this many nodes at once (`COMPACTOR_SESSIONS`); the other
    /// slots hold warm sessions, started ahead for the next nodes.
    max_active: usize,
    /// Warm sessions, each holding its slot, waiting for a node.
    warm: Vec<Warm>,
    /// The first user of each warm name range reaps abandoned sessions.
    /// All models and tiers on that range must finish that sweep before use.
    sweeps: HashMap<(String, usize), Arc<std::sync::Once>>,
    /// Warm sessions being started (their slots held).
    warming: usize,
    /// Nodes blocked in `acquire`.
    waiting: usize,
    queue: WaitQueue,
}

/// Both session slots and text requests prefer new chat work to imports.
#[derive(Default)]
struct WaitQueue {
    /// Tickets of the nodes waiting in `acquire`, oldest first: the chat's
    /// own nodes (foreground) and imported ones (background).
    queues: [std::collections::VecDeque<u64>; 2],
    next_ticket: u64,
    /// Slots given to foreground nodes in a row while a background node
    /// waited (`BACKGROUND_EVERY`).
    foreground_run: usize,
}

/// Session hand-outs in a row the chat's own nodes may take while an
/// imported node waits; the next goes to the import, so it never starves.
const BACKGROUND_EVERY: usize = 4;

impl WaitQueue {
    fn join(&mut self, q: usize) -> u64 {
        let ticket = self.next_ticket;
        self.next_ticket += 1;
        self.queues[q].push_back(ticket);
        ticket
    }

    /// Whether ticket `t` of queue `q` (0 foreground, 1 background) is the
    /// one to take the next session: the oldest of its queue; foreground
    /// first, except every `BACKGROUND_EVERY`-th hand-out while a
    /// background node waits.
    fn turn(&self, q: usize, t: u64) -> bool {
        if self.queues[q].front() != Some(&t) {
            return false;
        }
        let background_due = !self.queues[1].is_empty() && self.foreground_run >= BACKGROUND_EVERY;
        match q {
            0 => !background_due,
            _ => self.queues[0].is_empty() || background_due,
        }
    }

    /// Ticket `t` of queue `q` took a session.
    fn took(&mut self, q: usize) {
        self.queues[q].pop_front();
        self.foreground_run = if q == 0 && !self.queues[1].is_empty() {
            self.foreground_run + 1
        } else {
            0
        };
    }
}

/// A started session no node has prompted yet: a Claude Code process
/// that is ready when a node needs one (`with_warm`).
struct Warm {
    id: String,
    slot: usize,
    cwd: PathBuf,
    preset: String,
    /// What a node must need to take it: its system prompt and model.
    key: u64,
    system: Option<String>,
}

/// What `acquire` hands a node.
enum Acquired {
    Warm(Warm),
    Slot(usize),
    /// A free slot held by a warm session no node of this kind can use (another
    /// model or system prompt): end it, then use the slot.
    Stale(Warm),
}

impl Slots {
    /// `jobs` nodes at once, with `WARM_SESSIONS` spare slots for warm
    /// sessions.
    pub fn new(jobs: usize) -> Arc<Slots> {
        Slots::with_spares(jobs, WARM_SESSIONS)
    }

    /// `jobs` nodes at once, and `spares` more slots where warm sessions
    /// start ahead: a node that frees its slot starts the next session in
    /// the background (`rewarm`), and a waiting node takes a ready one, so
    /// its prompt does not wait for a Claude Code start (about 3.7 s).
    pub fn with_spares(jobs: usize, spares: usize) -> Arc<Slots> {
        Slots::with_budget(jobs, spares, Box::new(machine_over_budget))
    }

    /// `with_spares`, with `over_budget` saying whether the machine is over
    /// budget now (tests set it; the host reads `machine_limits`).
    pub fn with_budget(
        jobs: usize,
        spares: usize,
        over_budget: Box<dyn Fn() -> bool + Send + Sync>,
    ) -> Arc<Slots> {
        let jobs = jobs.max(1);
        Arc::new(Slots {
            budgets: morph::Budgets::default(),
            state: Mutex::new(SlotState {
                free: vec![true; jobs + spares],
                max_active: jobs,
                ..SlotState::default()
            }),
            freed: Condvar::new(),
            over_budget,
        })
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, SlotState> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// A warm session with `key`, else a free slot, else a stale warm
    /// session's slot; waits while none is there. Waiting nodes take
    /// sessions in order, the chat's own (`foreground`) before imported
    /// ones, as the reference client's background calls yield to
    /// foreground work; every `BACKGROUND_EVERY`-th hand-out goes to a
    /// waiting import, so it never starves.
    fn acquire(&self, key: Option<u64>, foreground: bool) -> Acquired {
        let q = usize::from(!foreground);
        let mut st = self.lock();
        let t = st.queue.join(q);
        st.waiting += 1;
        let got = loop {
            let width = session_width(st.max_active, (self.over_budget)());
            let capped = width < st.max_active;
            if st.active < width && st.queue.turn(q, t) {
                let got = if let Some(key) = key
                    && let Some(k) = st.warm.iter().position(|w| w.key == key)
                {
                    Some(Acquired::Warm(st.warm.remove(k)))
                } else if let Some(k) = st.free.iter().position(|f| *f) {
                    st.free[k] = false;
                    Some(Acquired::Slot(k))
                } else {
                    st.warm
                        .iter()
                        .position(|w| Some(w.key) != key)
                        .map(|k| Acquired::Stale(st.warm.remove(k)))
                };
                if let Some(got) = got {
                    st.queue.took(q);
                    st.active += 1;
                    break got;
                }
            }
            // Held back by the load: read it again soon, as no slot may
            // free for minutes.
            st = if capped {
                self.freed
                    .wait_timeout(st, BUDGET_RECHECK)
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .0
            } else {
                self.freed
                    .wait(st)
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
            };
        };
        st.waiting -= 1;
        drop(st);
        // The next in line may take a session that is still free.
        self.freed.notify_all();
        got
    }

    /// Whether the caller, which holds a slot it is done with, should start
    /// a warm session in it: fewer than `max` are warm or warming. True
    /// counts the slot as warming until `put_warm` or `give_slot(_, true)`,
    /// and frees the caller's place among the active nodes at once: a
    /// waiting node goes on in a spare slot meanwhile.
    fn rewarm(&self, max: usize) -> bool {
        let mut st = self.lock();
        if st.warm.len() + st.warming >= max {
            return false;
        }
        // No Claude Code started ahead on a machine over budget.
        if (self.over_budget)() {
            return false;
        }
        // Without spare slots a warm session takes a node's slot: none
        // starts while a node waits for one.
        if st.free.len() <= st.max_active && st.waiting > 0 {
            return false;
        }
        st.warming += 1;
        st.active = st.active.saturating_sub(1);
        drop(st);
        self.freed.notify_all();
        true
    }

    /// A ready warm session with `key`, for a node that already holds a
    /// place among the active nodes (a size retry).
    fn take_warm(&self, key: u64) -> Option<Warm> {
        let mut st = self.lock();
        let k = st.warm.iter().position(|w| w.key == key)?;
        Some(st.warm.remove(k))
    }

    /// Frees slot `k` without changing the active count (a retry that took
    /// a warm session instead of the slot it kept).
    fn release_slot(&self, k: usize) {
        let mut st = self.lock();
        if let Some(slot) = st.free.get_mut(k) {
            *slot = true;
        }
        drop(st);
        self.freed.notify_all();
    }

    /// No node prompts or waits for a slot.
    fn idle(&self) -> bool {
        let st = self.lock();
        st.active == 0 && st.waiting == 0
    }

    fn put_warm(&self, warm: Warm) {
        let mut st = self.lock();
        st.warming = st.warming.saturating_sub(1);
        st.warm.push(warm);
        drop(st);
        self.freed.notify_all();
    }

    /// Gives `k` back; `warming`: the slot was counted as warming, else a
    /// node held it (one active node fewer).
    fn give_slot(&self, k: usize, warming: bool) {
        let mut st = self.lock();
        if warming {
            st.warming = st.warming.saturating_sub(1);
        } else {
            st.active = st.active.saturating_sub(1);
        }
        if let Some(slot) = st.free.get_mut(k) {
            *slot = true;
        }
        drop(st);
        self.freed.notify_all();
    }

    fn give(&self, k: usize) {
        self.give_slot(k, false);
    }

    /// Whether a warm session with id `id` is currently held in the pool
    /// (so another same-family compactor's `reap_warm` never kills a live one).
    fn holds_warm(&self, id: &str) -> bool {
        self.lock().warm.iter().any(|w| w.id == id)
    }

    /// Takes the warm sessions `mine` says are the caller's, their slots
    /// freed: the compactors of other routes share these slots
    /// (compactor_follow.rs).
    fn drain_warm_where(&self, mine: impl Fn(&Warm) -> bool) -> Vec<Warm> {
        let mut st = self.lock();
        let (warm, kept) = std::mem::take(&mut st.warm)
            .into_iter()
            .partition(|w| mine(w));
        st.warm = kept;
        for w in &warm {
            if let Some(slot) = st.free.get_mut(w.slot) {
                *slot = true;
            }
        }
        drop(st);
        self.freed.notify_all();
        warm
    }
}

/// A node's open session.
struct Live {
    id: String,
    /// The last event seq already read.
    seq: u64,
    slot: usize,
    cwd: PathBuf,
    /// The slot's preset, and the system prompt this node set in it.
    preset: String,
    system: Option<String>,
    /// The node's first message carries our mark (Claude Code's own off).
    ours: bool,
    /// The route (harness) the session runs on.
    route: String,
    /// Capture the requested model at start, before a fallback can change it.
    model: Option<String>,
    /// The last model named by the harness, which may have resolved an alias.
    served_model: Option<String>,
    purpose: Option<crate::brain::reaction_wake::JudgePurpose>,
    opened: Instant,
    prompts: u32,
    /// Token use the harness reported, summed over the node's prompts.
    usage: Option<Usage>,
    cost: Option<f64>,
    /// The last prompt's failure (None: it built the line), for the trace.
    error: Option<String>,
    /// The node's context as the trace records it (size, hash, pieces).
    context: Value,
    /// Where the node's time went, for the trace: waiting for a session
    /// slot, starting the sessions, and each prompt (first output, whole).
    timing: Timing,
}

/// A node's time split (`node` trace event `timing`), in milliseconds.
#[derive(Clone, Debug, Default)]
struct Timing {
    /// Waiting for a free session slot (`Slots::acquire`), summed over tries.
    slot_wait_ms: u64,
    /// Starting Claude Code sessions (0 for a warm one), summed.
    session_start_ms: u64,
    /// Per prompt: until its first streamed output (None: none seen).
    ttft_ms: Vec<Option<u64>>,
    /// Per prompt: until its answer.
    prompt_ms: Vec<u64>,
}

impl Timing {
    fn add(&mut self, older: Timing) {
        self.slot_wait_ms += older.slot_wait_ms;
        self.session_start_ms += older.session_start_ms;
        let mut ttft = older.ttft_ms;
        ttft.append(&mut self.ttft_ms);
        self.ttft_ms = ttft;
        let mut prompt = older.prompt_ms;
        prompt.append(&mut self.prompt_ms);
        self.prompt_ms = prompt;
    }

    fn json(&self) -> Value {
        json!({
            "slot_wait_ms": self.slot_wait_ms,
            "session_start_ms": self.session_start_ms,
            "ttft_ms": self.ttft_ms,
            "prompt_ms": self.prompt_ms,
        })
    }
}

pub type Log = Arc<dyn Fn(&str) + Send + Sync>;

/// The harness, model, and optional effort one node runs on instead of the compactor's.
#[derive(Clone, Debug)]
struct NodeOverride {
    purpose: crate::brain::reaction_wake::JudgePurpose,
    harness: Option<String>,
    model: Option<String>,
    effort: Option<String>,
}

pub struct AcpmuxCompactor {
    port: Arc<dyn AgentPort>,
    spec: CompactorSpec,
    slots: Arc<Slots>,
    live: Mutex<HashMap<NodeId, Live>>,
    /// Text-only compaction can use the configured provider without an agent.
    morph: Option<morph::Morph>,
    /// Slots a node keeps across its fresh size retry (`retire`): the retry
    /// is part of the same job, so it never queues behind waiting nodes.
    held: Mutex<HashMap<NodeId, usize>>,
    prompts: AtomicU64,
    /// Image descriptions started (each gets its own node id).
    describes: AtomicU64,
    /// Fresh session names given when acpmux kept a node's name taken (`start`).
    renames: AtomicU64,
    /// The harness and model a node runs on instead of the compactor's
    /// (a reaction classifier's, `ReactionJudge`); such a node never takes
    /// or leaves a warm session.
    overrides: Mutex<HashMap<NodeId, NodeOverride>>,
    /// Makes prompt ids unique across host starts (acpmux runs an id once).
    stamp: u64,
    /// Claude Code refused the node's cache marker (it placed a fourth
    /// breakpoint of its own): the next `MARK_RETRY_AFTER` nodes go without
    /// it, then it is tried again.
    marker_refused: crate::prompt::MarkLatch,
    /// The turns' cache TTL on this route (`with_cache_ttl`).
    cache_ttl: SharedTtl,
    /// The model sessions start with: `spec.model`, until the account
    /// turns it down and `model_fallback` (Some) takes over.
    model: Mutex<Option<String>>,
    model_fallback: Option<Option<String>>,
    /// Warm sessions kept for the next nodes (`with_warm`; 0: none).
    warm: usize,
    /// The harness to build with while `spec.harness` is exhausted, and
    /// until when it is (`with_alternate_harness`).
    alternate: Option<String>,
    exhausted_until: Mutex<Option<Instant>>,
    sweep: Arc<std::sync::Once>,
    /// Probe sessions this host started: each gets its own name (cx-oqnw3).
    probes: std::sync::atomic::AtomicU64,
    /// This compactor, when shared (`shared`): a warm session then starts on
    /// its own thread after the node returns.
    me: std::sync::Weak<AcpmuxCompactor>,
    log: Option<Log>,
    trace: crate::trace::Trace,
    /// Ends the warm sessions after `warm_idle` without compactor work.
    idle_timer: Arc<dyn IdleTimer>,
    warm_idle: Duration,
    /// Counts the nodes opened: an idle check that sees a newer count
    /// leaves the warm sessions alone.
    work: AtomicU64,
    /// Parallel nodes with the same cached prefix: one writes it, the others
    /// wait for its response to begin and read it (`single_flight`).
    flight: crate::single_flight::SingleFlight,
}

impl AcpmuxCompactor {
    pub fn new(
        port: Arc<dyn AgentPort>,
        spec: CompactorSpec,
        slots: Arc<Slots>,
    ) -> AcpmuxCompactor {
        let model = Mutex::new(sanitize_model_for_family(spec.family, spec.model.clone()));
        let sweep = slots
            .lock()
            .sweeps
            .entry((spec.name.clone(), spec.slot_offset))
            .or_insert_with(|| Arc::new(std::sync::Once::new()))
            .clone();
        AcpmuxCompactor {
            port,
            spec,
            slots,
            live: Mutex::new(HashMap::new()),
            morph: None,
            held: Mutex::new(HashMap::new()),
            prompts: AtomicU64::new(0),
            flight: crate::single_flight::SingleFlight::new(),
            describes: AtomicU64::new(0),
            renames: AtomicU64::new(0),
            overrides: Mutex::new(HashMap::new()),
            stamp: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |d| d.as_millis() as u64),
            marker_refused: crate::prompt::MarkLatch::default(),
            cache_ttl: SharedTtl::default(),
            model,
            model_fallback: None,
            alternate: None,
            exhausted_until: Mutex::new(None),
            warm: 0,
            sweep,
            probes: std::sync::atomic::AtomicU64::new(0),
            me: std::sync::Weak::new(),
            log: None,
            trace: crate::trace::Trace::off(),
            idle_timer: Arc::new(ThreadTimer::default()),
            warm_idle: warm_idle(),
            work: AtomicU64::new(0),
        }
    }

    /// Ends the warm sessions `after` the compactor's last work, on `timer`.
    pub fn with_idle_timer(
        mut self,
        timer: Arc<dyn IdleTimer>,
        after: Duration,
    ) -> AcpmuxCompactor {
        self.idle_timer = timer;
        self.warm_idle = after;
        self
    }

    /// When the compactor has no work: in `warm_idle`, unless work came
    /// meanwhile, ends the warm sessions.
    fn schedule_idle_reap(&self) {
        if self.warm == 0 || !self.slots.idle() {
            return;
        }
        let seen = self.work.load(Ordering::SeqCst);
        let me = self.me.clone();
        self.idle_timer.after(
            self.warm_idle,
            Box::new(move || {
                let Some(me) = me.upgrade() else { return };
                if me.work.load(Ordering::SeqCst) != seen || !me.slots.idle() {
                    return;
                }
                let warm = me.slots.drain_warm_where(|w| me.owns(w));
                if !warm.is_empty() {
                    me.say(&format!(
                        "compactor: no work for {} s, ending {} warm session(s)",
                        me.warm_idle.as_secs(),
                        warm.len()
                    ));
                }
                for w in &warm {
                    me.end_warm(w);
                }
            }),
        );
    }

    /// Each node's cache TTL: the brain's current one (one TTL for turns
    /// and compactions on a route). Default 1 hour.
    pub fn with_cache_ttl(mut self, ttl: SharedTtl) -> AcpmuxCompactor {
        self.cache_ttl = ttl;
        self
    }

    /// Traces every node: seconds, prompts, token use, cost, outcome.
    pub fn with_trace(mut self, trace: crate::trace::Trace) -> AcpmuxCompactor {
        self.trace = trace;
        self
    }

    /// The model to build with when the account cannot use `spec.model`
    /// (None: the harness's default model).
    pub fn with_model_fallback(mut self, model: Option<String>) -> AcpmuxCompactor {
        self.model_fallback = Some(sanitize_model_for_family(self.spec.family, model));
        self
    }

    /// The model sessions start with now.
    fn model(&self) -> Option<String> {
        self.model
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    /// `error` says the account cannot use the current model: switch to the
    /// fallback for good and say so once. False: no switch (none set, or
    /// done already, or another error).
    fn switch_model(&self, error: &ModelError) -> bool {
        let Some(fallback) = &self.model_fallback else {
            return false;
        };
        if !is_model_unavailable(&error.message) {
            return false;
        }
        let mut model = self
            .model
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if *model == *fallback {
            return false;
        }
        let old = model.clone().unwrap_or_else(|| "(default)".to_owned());
        *model = fallback.clone();
        drop(model);
        self.say(&format!(
            "compactor model {old} is not available on {} ({}); building with {} from now on",
            self.spec.harness,
            error.message,
            fallback.as_deref().unwrap_or("the harness's default model")
        ));
        true
    }

    /// The compactor shared, as the host holds it: a node's slot then warms
    /// up on its own thread, after the node's line is returned.
    pub fn shared(self) -> Arc<AcpmuxCompactor> {
        let mut compactor = self.with_text_provider();
        Arc::new_cyclic(|me| {
            compactor.me = me.clone();
            compactor
        })
    }

    /// The compactor harness to build with while `spec.harness` is exhausted
    /// (a 429/503/529 with retry-after), until its wait ends.
    pub fn with_alternate_harness(mut self, harness: Option<String>) -> AcpmuxCompactor {
        self.alternate = harness.filter(|h| *h != self.spec.harness);
        self
    }

    /// The harness sessions start on now: the alternate while the first
    /// route is exhausted, the first route again once its wait ends.
    fn harness(&self) -> String {
        let mut until = self
            .exhausted_until
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match (*until, &self.alternate) {
            (Some(t), Some(alternate)) if Instant::now() < t => alternate.clone(),
            (Some(_), _) => {
                *until = None;
                drop(until);
                self.say(&format!(
                    "compactor route {} is back; building on it again",
                    self.spec.harness
                ));
                self.spec.harness.clone()
            }
            (None, _) => self.spec.harness.clone(),
        }
    }

    /// The trace's `compactor.capacity`: the exhausted route, the error's
    /// status and retry-after, and the route the node fails over to (null:
    /// none, the node waits).
    fn trace_capacity(&self, node: NodeId, route: &str, error: &ModelError, failed_over: bool) {
        self.trace.emit(
            "compactor.capacity",
            json!({
                "node": node.name(),
                "route": route,
                "status": optchat_host::error_class(&error.message).map(|c| c.status),
                "retry_after_s": error.retry_after.or_else(|| optchat_host::capacity_wait(&error.message)).map(|w| w.as_secs()),
                "failover": failed_over.then(|| self.alternate.clone()).flatten(),
            }),
        );
    }

    /// `error` says the first route is exhausted (a capacity error with its
    /// wait): build on the alternate until the wait ends, and say so once.
    /// False: no alternate, or already on it, or another error.
    fn fail_over(&self, error: &ModelError) -> bool {
        let Some(alternate) = &self.alternate else {
            return false;
        };
        let Some(wait) = optchat_host::capacity_wait(&error.message) else {
            return false;
        };
        let mut until = self
            .exhausted_until
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if until.is_some_and(|t| Instant::now() < t) {
            return false;
        }
        *until = Some(Instant::now() + wait);
        drop(until);
        self.say(&format!(
            "compactor route {} is exhausted (ready in ~{}m); building on {alternate} until then",
            self.spec.harness,
            wait.as_secs().div_ceil(60)
        ));
        true
    }

    /// Keeps up to `n` warm sessions (`WARM_SESSIONS` in the host).
    pub fn with_warm(mut self, n: usize) -> AcpmuxCompactor {
        self.warm = n;
        self
    }

    /// Logs one line per node: its seconds, prompts and token use.
    pub fn with_log(mut self, log: Log) -> AcpmuxCompactor {
        self.log = Some(log);
        self
    }

    fn say(&self, line: &str) {
        if let Some(log) = &self.log {
            log(line);
        }
    }

    /// Warn-only: the probe session's Claude Code is older than the first
    /// version that knows the compactor model. Such a Claude Code prices the
    /// model at its default rates and checks it with one more request
    /// (max_tokens 1) in every session. One host.log line and one
    /// `compactor.model_unknown` trace event; never a note, never a failure.
    fn check_model_known(&self, events: &[AcpmuxEvent]) {
        let Some(model) = self.model() else { return };
        let Some(version) = claude_code_version(events) else {
            return;
        };
        if harness_knows_model(&model, &version) != Some(false) {
            return;
        }
        let harness = self.harness();
        self.say(&format!(
            "compactor: Claude Code {version} ({harness}) does not know {model}: it prices it at its default rates and checks it with one more request per session; update Claude Code"
        ));
        self.trace.emit(
            "compactor.model_unknown",
            json!({"harness": harness, "cc_version": version, "model": model}),
        );
    }

    fn session_name(&self, node: NodeId) -> String {
        if node == PROBE_NODE {
            // Its own name per host and probe (cx-oqnw3): after a brain restart on
            // the same Chief home the fixed `<name>-probe` was still taken in the
            // shared acpmux although `start` ends a session it finds by that name
            // (cause not known yet; `start` logs the sessions when a name is taken).
            // The probe's session is purged when the probe ends.
            let n = self.probes.fetch_add(1, Ordering::SeqCst);
            format!("{}-probe-{}-{n}", self.spec.name, std::process::id())
        } else if is_describe(node) {
            // The count under a description's id restarts with each host, so the id alone
            // named the last run's description again: this run's stamp keeps it apart.
            format!(
                "{}-describe-{}-{}",
                self.spec.name,
                self.stamp,
                u64::MAX - node.i
            )
        } else {
            format!("{}-{}", self.spec.name, node.name())
        }
    }

    /// A Claude Code harness: the cached layout's flags and system prompt
    /// apply, and each slot needs its own directory (Claude Code keeps a
    /// transcript per project directory, deleted per node).
    fn claude(&self) -> bool {
        self.spec.family == Family::Claude
    }

    /// Codex: empties the slot's `CODEX_HOME` but for its configuration
    /// (the node's transcript, thread database and logs go).
    fn wipe_codex(&self, slot: usize) {
        if self.spec.family != Family::Codex {
            return;
        }
        let dir = codex_slot_home(&self.spec.codex_home, slot + self.spec.slot_offset);
        if let Err(e) = wipe_codex_home(&dir) {
            self.say(&format!(
                "emptying the compactor's CODEX_HOME {}: {e}",
                dir.display()
            ));
        }
    }

    /// The slot's working directory, created, by its real path (Claude
    /// Code names the project directory after the real path). Another
    /// harness shares one directory across slots: codex names the cwd in
    /// its environment context, ahead of the prompt, so one cwd keeps the
    /// request prefix identical from node to node.
    fn slot_dir(&self, slot: usize, ttl: CacheTtl, ours: bool) -> io::Result<PathBuf> {
        private_dir(&self.spec.work)?;
        let dir = if self.claude() {
            self.spec
                .work
                .join(format!("slot-{}", slot + self.spec.slot_offset))
        } else {
            self.spec.work.join("shared")
        };
        private_dir(&dir)?;
        if self.claude() {
            // Project settings: the only settings claude-sr is sure to read
            // (sr resets CLAUDE_CONFIG_DIR, so the preset's user settings are
            // not), and the ones that take denied tools off the model's list.
            std::fs::create_dir_all(dir.join(".claude"))?;
            write_settings_for(
                &dir.join(".claude").join("settings.json"),
                ttl,
                ours,
                &self.spec.user_env,
            )?;
        }
        std::fs::canonicalize(&dir)
    }

    /// What a warm session must match for a node: its system prompt and the
    /// model sessions start with now.
    fn warm_key(&self, system: Option<&str>, ttl: CacheTtl, ours: bool) -> u64 {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        std::hash::Hash::hash(&system, &mut h);
        // A warm session's Claude Code read its slot's TTL when it started.
        std::hash::Hash::hash(ttl.as_str(), &mut h);
        // ...and whether Claude Code's own marks were off (DISABLE).
        std::hash::Hash::hash(&ours, &mut h);
        std::hash::Hash::hash(&self.model(), &mut h);
        // ...and the route it started on.
        std::hash::Hash::hash(&self.harness(), &mut h);
        std::hash::Hash::hash(&self.spec.fast, &mut h);
        std::hash::Hasher::finish(&h)
    }

    /// Opens the node's session: a warm one with its system prompt when
    /// there is one (`with_warm`), else a new one in a slot (so at most
    /// COMPACTOR_SESSIONS live), with `system` as its slot preset's system
    /// prompt in the cached layout.
    fn open(
        &self,
        node: NodeId,
        system: Option<&str>,
        ttl: CacheTtl,
        ours: bool,
        foreground: bool,
    ) -> Result<String, ModelError> {
        // Claude only through acpmux's own Claude Code adapter
        // (harness_gate), checked before a slot is taken.
        let admitted = self.admit(node)?;
        let overridden = self.node_override(node);
        // An unselected Pi review means the adapter's own default.
        // A model or effort pinned for summaries (including a direct
        // HTTP selector) is not a default for a deny-all review.
        let pi_review = overridden.as_ref().is_some_and(|ov| {
            matches!(
                ov.purpose,
                crate::brain::reaction_wake::JudgePurpose::MemoryReview
            ) && ov.harness.as_deref().unwrap_or(&self.spec.harness) == "pi"
        });
        let chosen = overridden
            .as_ref()
            .and_then(|ov| sanitize_model_for_family(self.spec.family, ov.model.clone()));
        let model = if pi_review {
            chosen
        } else {
            sanitize_model_for_family(self.spec.family, chosen.or_else(|| self.model()))
        };
        self.work.fetch_add(1, Ordering::SeqCst);
        self.reap_warm();
        let route = overridden
            .as_ref()
            .and_then(|ov| ov.harness.clone())
            .unwrap_or_else(|| self.harness());
        let key = self.warm_key(system, ttl, ours);
        let asked = Instant::now();
        let kept = self
            .held
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&node);
        let acquired = match kept {
            // A size retry: a ready warm session, else the slot its first
            // try held.
            Some(k) => match (self.warm > 0 && overridden.is_none())
                .then(|| self.slots.take_warm(key))
                .flatten()
            {
                Some(w) => {
                    self.slots.release_slot(k);
                    Acquired::Warm(w)
                }
                None => Acquired::Slot(k),
            },
            None => self.slots.acquire(
                (self.warm > 0 && overridden.is_none()).then_some(key),
                foreground,
            ),
        };
        let slot_wait = asked.elapsed();
        let got = Instant::now();
        let (id, slot, cwd, preset) = match acquired {
            Acquired::Warm(w) => (w.id, w.slot, w.cwd, w.preset),
            other => {
                let slot = match other {
                    Acquired::Stale(w) => {
                        self.end_warm(&w);
                        w.slot
                    }
                    Acquired::Slot(k) => k,
                    Acquired::Warm(_) => unreachable!(),
                };
                let effort = overridden.as_ref().and_then(|ov| ov.effort.clone());
                let effort = if pi_review {
                    effort
                } else {
                    effort.or_else(|| self.spec.effort.clone())
                };
                let name = self.session_name(node);
                match self.start(
                    slot,
                    &name,
                    system,
                    &admitted,
                    ttl,
                    ours,
                    model.clone(),
                    effort,
                ) {
                    Ok((id, cwd, preset)) => (id, slot, cwd, preset),
                    Err(e) => {
                        self.slots.give(slot);
                        return Err(e);
                    }
                }
            }
        };
        self.live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(
                node,
                Live {
                    id: id.clone(),
                    seq: 0,
                    slot,
                    cwd,
                    preset,
                    system: system.map(str::to_owned),
                    ours,
                    route,
                    model,
                    served_model: None,
                    purpose: overridden.map(|choice| choice.purpose),
                    opened: Instant::now(),
                    prompts: 0,
                    usage: None,
                    cost: None,
                    error: None,
                    context: Value::Null,
                    timing: Timing {
                        slot_wait_ms: slot_wait.as_millis() as u64,
                        session_start_ms: got.elapsed().as_millis() as u64,
                        ..Timing::default()
                    },
                },
            );
        Ok(id)
    }

    fn admit(&self, node: NodeId) -> Result<crate::harness_gate::Admitted, ModelError> {
        let harness = self
            .node_override(node)
            .and_then(|ov| ov.harness)
            .unwrap_or_else(|| self.harness());
        let refused = |reason: String, setup: bool| {
            self.say(&format!("compactor node {}: {reason}", node.name()));
            crate::harness_gate::trace_refusal(&self.trace, "compactor", &harness, &reason);
            if setup {
                // The bare reason: the turn goes on, nothing is sent again.
                ModelError::setup(reason)
            } else {
                ModelError::new(crate::harness_gate::refusal(&reason))
            }
        };
        // No catalog (acpmux is away for now): an ordinary error, retried.
        let answer = self.port.harness_catalog().map_err(|e| {
            refused(
                format!("acpmux did not say what its harnesses are ({e})"),
                false,
            )
        })?;
        // The harness cannot run here: a setup error, no turn waits for it.
        crate::harness_gate::admit(&answer, &harness).map_err(|reason| refused(reason, true))
    }

    /// Starts a session named `name` in `slot` (held by the caller), with
    /// `system` as the slot preset's system prompt and `model`: its id, cwd
    /// and preset.
    // Each argument is one fact of the session; a struct would only rename them.
    #[allow(clippy::too_many_arguments)]
    fn start(
        &self,
        slot: usize,
        name: &str,
        system: Option<&str>,
        admitted: &crate::harness_gate::Admitted,
        ttl: CacheTtl,
        ours: bool,
        model: Option<String>,
        effort: Option<String>,
    ) -> Result<(String, PathBuf, String), ModelError> {
        let cwd = self.slot_dir(slot, ttl, ours).map_err(|e| {
            ModelError::new(format!("creating the compactor's working directory: {e}"))
        })?;
        let preset_slot = slot + self.spec.slot_offset;
        let preset = slot_preset(&self.spec.preset, preset_slot);
        // A slot preset acpmux did not install: no session ever starts, so
        // this is a setup error at once (no turn waits on its retries).
        // One refresh first: the install at connect may have failed for now.
        if self.port.preset_installed(&preset) == Some(false) {
            let lines = self.port.refresh_preset(&preset);
            if self.port.preset_installed(&preset) == Some(false) {
                let why = lines
                    .iter()
                    .find(|l| l.contains(preset.as_str()))
                    .map_or_else(String::new, |l| format!(" ({l})"));
                return Err(ModelError::setup(format!(
                    "starting a compactor session: the acpmux preset {preset} is not installed{why}, and this session never starts without it"
                )));
            }
        }
        // The slot is this caller's alone, so is its preset: no other node
        // changes the prompt before this session starts with it.
        if let Some(text) = system {
            self.port.set_system_prompt(&preset, text).map_err(|e| {
                ModelError::new(format!("setting the compactor's system prompt: {e}"))
            })?;
        }
        // A transcript left by a crash in this slot.
        self.delete_transcript(&cwd);
        self.wipe_codex(slot);
        // Left by a host that stopped while the node was being built. When the
        // list does not name it, acpmux ends a session by its exact name too
        // (`_acpmux/kill` resolves a name; cx-oqnw3: the list missed one).
        let ended = match self.port.find(name) {
            Ok(Some(old)) => self.port.end_session(&old),
            _ => self.port.end_session(name),
        };
        let model = sanitize_model_for_family(self.spec.family, model);
        let mut spec = SessionSpec {
            name: name.to_owned(),
            cwd: cwd.clone(),
            harness: admitted.profile.clone(),
            policy: POLICY.to_owned(),
            model,
            effort,
            preset: Some(preset.clone()),
            tags: {
                let mut tags =
                    crate::acpmux::chief_tags(&self.spec.chief, crate::acpmux::COMPACTOR_ROLE);
                tags.insert(
                    crate::acpmux::CHIEF_SLOT_TAG.into(),
                    preset_slot.to_string(),
                );
                tags
            },
            env: Default::default(),
            fast: self.spec.fast,
            peer: None,
            stop_condition: None,
        };
        let id = self
            .port
            .new_session(&spec)
            .or_else(|e| {
                if !e.contains("is taken") {
                    return Err(e);
                }
                // acpmux keeps the name: its session did not end (a refused purge kept it
                // for days, and every try asked for the same name). A fresh name builds
                // the node now; the old session stays for acpmux to end.
                let listed = self.port.find(name);
                let why = ended.as_ref().err().map_or_else(String::new, |k| format!("; ending it: {k}"));
                let n = self.renames.fetch_add(1, Ordering::SeqCst);
                spec.name = format!("{name}-r{}-{n}", self.stamp);
                self.say(&format!(
                    "compactor: acpmux says the session name {name} is taken (acpmux finds it as {listed:?}{why}); starting it as {}",
                    spec.name
                ));
                self.trace.emit(
                    "compactor.name_taken",
                    json!({"name": name, "fresh": spec.name, "end_error": ended.as_ref().err()}),
                );
                self.port.new_session(&spec).map_err(|again| {
                    format!("{again} (after {e}{why})")
                })
            })
            .and_then(|id| {
                // The session's own harness is what answers (a name that is
                // also a family resolves through acpmux's preference list).
                match crate::harness_gate::session_harness(&*self.port, &id, admitted) {
                    Ok(_) => Ok(id),
                    Err(reason) => {
                        let _ = self.port.end_session(&id);
                        crate::harness_gate::trace_refusal(
                            &self.trace,
                            "compactor",
                            &self.spec.harness,
                            &reason,
                        );
                        Err(crate::harness_gate::refusal(&reason))
                    }
                }
            })
            .map_err(|e| {
                // An adapter that cannot enforce deny-all cannot be fixed
                // by retrying or by granting more access in the background.
                if e.contains("cannot ask before tools") {
                    ModelError::setup(format!(
                        "{} cannot run a tool-free summary session. Choose an available API summary model or another harness in Memory summaries.",
                        admitted.profile
                    ))
                } else {
                    ModelError::new(format!("starting a compactor session: {e}"))
                }
            })?;
        Ok((id, cwd, preset))
    }

    /// The warm session name of `slot`; a restarted host ends the one a
    /// stopped host left when it starts its own there.
    fn warm_name(&self, slot: usize) -> String {
        format!("{}-warm-{}", self.spec.name, slot + self.spec.slot_offset)
    }

    /// Whether this compactor started `w`: its preset is in this
    /// compactor's slot range (the other routes' compactors share the slots).
    fn owns(&self, w: &Warm) -> bool {
        w.preset == slot_preset(&self.spec.preset, w.slot + self.spec.slot_offset)
    }

    /// Starts a warm session in `slot` (counted as warming by
    /// `Slots::rewarm`) with `system`; gives the slot back when it cannot.
    fn warm_up(&self, slot: usize, system: Option<String>, ours: bool) {
        let ttl = self.cache_ttl.get();
        // The next node likely carries our mark as the last one did (a
        // context of the same size): its key says so, and a node that does
        // not match it starts a fresh session.
        let started = self.admit(PROBE_NODE).and_then(|admitted| {
            self.start(
                slot,
                &self.warm_name(slot),
                system.as_deref(),
                &admitted,
                ttl,
                ours,
                self.model(),
                self.spec.effort.clone(),
            )
        });
        match started {
            Ok((id, cwd, preset)) => self.slots.put_warm(Warm {
                id,
                slot,
                cwd,
                preset,
                key: self.warm_key(system.as_deref(), ttl, ours),
                system,
            }),
            Err(e) => {
                self.say(&format!("starting a warm compactor session: {e}"));
                self.slots.give_slot(slot, true);
            }
        }
    }

    /// A borrowed warm session is no longer in the idle pool. A second
    /// sweep after a model switch would mistake it for a previous host's
    /// orphan. Never hold the slots mutex while talking to the daemon.
    fn reap_warm(&self) {
        if self.warm == 0 {
            return;
        }
        self.sweep.call_once(|| {
            let slots = self.slots.lock().free.len();
            for k in 0..slots {
                if let Ok(Some(old)) = self.port.find(&self.warm_name(k))
                    && !self.slots.holds_warm(&old)
                {
                    let _ = self.port.end_session(&old);
                }
            }
        });
    }

    /// Ends a warm session no node will prompt; its slot stays the caller's.
    fn end_warm(&self, w: &Warm) {
        let _ = self.port.end_session(&w.id);
        self.delete_transcript(&w.cwd);
        self.wipe_codex(w.slot);
        if w.system.is_some() {
            let _ = self.port.set_system_prompt(&w.preset, "");
        }
    }

    fn delete_transcript(&self, cwd: &Path) {
        for root in &self.spec.transcript_dirs {
            let dir = root.join("projects").join(project_dir_name(cwd));
            if dir.exists()
                && let Err(e) = std::fs::remove_dir_all(&dir)
            {
                self.say(&format!(
                    "deleting the compactor transcript {}: {e}",
                    dir.display()
                ));
            }
        }
    }

    /// One prompt in the node's session; its reply text.
    fn prompt(
        &self,
        node: NodeId,
        session: &str,
        blocks: Vec<Value>,
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        // Auxiliary calls and a few retry paths end the session before
        // call_started records its result. Record failures before teardown.
        self.prompt_inner(node, session, blocks, started)
            .inspect_err(|error| {
                if let Some(live) = self
                    .live
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get_mut(&node)
                {
                    live.error = Some(error.message.clone());
                }
            })
    }

    fn prompt_inner(
        &self,
        node: NodeId,
        session: &str,
        blocks: Vec<Value>,
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        let n = self.prompts.fetch_add(1, Ordering::SeqCst);
        let before = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&node)
            .map_or(0, |l| l.seq);
        let mut begun = false;
        let asked = Instant::now();
        let mut ttft = None;
        let prompt_id = format!("optchat-compact:{}:{}:{n}", self.stamp, node.name());
        let (tx, rx) = channel();
        self.port
            .start_prompt(session, blocks, &prompt_id, tx)
            .map_err(|e| ModelError::new(format!("prompting the compactor session: {e}")))?;
        let deadline = Instant::now() + self.spec.timeout;
        let answer = loop {
            match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(TurnSignal::Changed | TurnSignal::Noted) => {
                    // The first streamed output: the response started.
                    if !begun
                        && self.port.events(session, before).is_ok_and(|events| {
                            events.iter().any(|e| crate::acpmux::is_output(&e.kind))
                        })
                    {
                        begun = true;
                        ttft = Some(asked.elapsed().as_millis() as u64);
                        started();
                    }
                }
                // Reply drafts are for turns.
                Ok(TurnSignal::Streamed | TurnSignal::Handoff) => {}
                Ok(TurnSignal::Done(answer)) => break answer,
                Ok(TurnSignal::Lost) | Err(RecvTimeoutError::Disconnected) => {
                    return Err(ModelError::new(
                        "the acpmux connection was lost during a compactor call",
                    ));
                }
                Err(RecvTimeoutError::Timeout) => {
                    let _ = self.port.cancel(session);
                    return Err(ModelError::new(format!(
                        "the compactor session did not answer within {} s",
                        self.spec.timeout.as_secs()
                    )));
                }
            }
        };
        if let Some(l) = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get_mut(&node)
        {
            l.timing.ttft_ms.push(ttft);
            l.timing.prompt_ms.push(asked.elapsed().as_millis() as u64);
        }
        // acpmux answers a refused Claude turn with a JSON-RPC error that
        // carries Claude Code's text (claude_stdio/inbound.rs), never with
        // `stopReason: "refusal"`; both are refusals.
        let outcome = answer
            .map_err(|e| {
                if self.claude() && is_refusal_error(&e) {
                    ModelError::refusal(format!("refused: {e}"))
                } else {
                    ModelError::new(format!("compactor session: {e}"))
                }
            })
            .and_then(|answer| {
                self.count(node, &answer);
                match answer.get("stopReason").and_then(Value::as_str) {
                    Some("refusal") => Err(ModelError::refusal(format!("refused: {answer}"))),
                    Some("max_tokens") => Err(ModelError::new("reply hit max_tokens")),
                    Some("end_turn") | None => Ok(()),
                    Some(other) => Err(ModelError::new(format!(
                        "the compactor turn stopped early ({other})"
                    ))),
                }
            });
        // A truncated or cancelled answer may already have a model receipt.
        // Preserve the stop reason if the session log is also unavailable.
        let events = match self.port.events(session, before) {
            Ok(events) => events,
            Err(error) => {
                outcome?;
                return Err(ModelError::new(format!(
                    "reading the compactor reply: {error}"
                )));
            }
        };
        let mut fold = TurnFold::after(before);
        for event in &events {
            fold.apply(event);
        }
        fold.finish(None);
        if let Some(l) = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get_mut(&node)
        {
            l.seq = fold.seq();
            if let Some(model) = fold
                .requests()
                .iter()
                .rev()
                .find_map(|r| receipt_model(r.model.as_deref()))
            {
                l.served_model = Some(model);
            }
        }
        outcome?;
        if node == PROBE_NODE {
            check_isolation(&events).map_err(ModelError::new)?;
            self.check_model_known(&events);
        }
        if let Some(error) = fold.ended().and_then(|e| e.error.clone()) {
            return Err(ModelError::new(format!("compactor turn: {error}")));
        }
        if !begun {
            // A reply whose first chunk this call did not see: written too.
            started();
        }
        Ok(Reply::text(strip_preamble(
            &fold.final_text().unwrap_or_default(),
        )))
    }

    /// Adds a prompt's reported token use and cost to its node.
    fn count(&self, node: NodeId, answer: &Value) {
        let mut live = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(l) = live.get_mut(&node) else { return };
        l.prompts += 1;
        if let Some((u, _)) = answer_usage(answer) {
            let sum = l.usage.get_or_insert_with(Usage::default);
            sum.input += u.input;
            sum.cache_read += u.cache_read;
            sum.cache_write += u.cache_write;
            sum.output += u.output;
        }
        if let Some(cost) = answer
            .pointer("/_meta/claude/cost_usd")
            .and_then(Value::as_f64)
        {
            *l.cost.get_or_insert(0.0) += cost;
        }
    }
}

impl AcpmuxCompactor {
    /// A node's first prompt in the cached layout (when the preset carries
    /// its args): the system prompt file, one marker, and one retry without
    /// the marker when Claude Code's own breakpoints leave no room for it.
    fn first_cached(
        &self,
        request: &CompactRequest,
        note: Option<&str>,
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        let node = request.node;
        let marker = self.marker_refused.take();
        // The turns' TTL on this route, read once: the mark, the slot's
        // Claude Code settings and the warm session key agree.
        let ttl = self.cache_ttl.get();
        let mut layout = cached_prompt_with(request, marker, ttl);
        if let Some(note) = note {
            layout.blocks.push(text_block(note));
        }
        let ours = layout
            .blocks
            .iter()
            .any(|b| b.get("cache_control").is_some());
        // A parallel node writing the same prefix: wait until its response
        // begins, then read the entry it wrote (before taking a slot).
        let model = self
            .model
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let seed = format!("{}\n{model:?}\n{}", self.spec.harness, layout.system);
        let keys = crate::single_flight::keys(&seed, &layout.blocks);
        let life = match ttl {
            CacheTtl::FiveMinutes => Duration::from_secs(270),
            CacheTtl::OneHour => Duration::from_secs(55 * 60),
        };
        let flight = self
            .flight
            .wait(&keys, life, crate::single_flight::MAX_WAIT);
        let session = self.open(node, Some(&layout.system), ttl, ours, !request.imported)?;
        let has_marker = ours;
        let began = || {
            flight.begun();
            started();
        };
        match self.prompt(node, &session, layout.blocks, &began) {
            Err(e) if has_marker && is_marker_limit_error(&e.message) => {
                self.marker_refused.refused();
                self.say(&format!(
                    "compactor node {}: Claude Code refused the cache_control marker ({}); retrying without it, and the next {} nodes go without it",
                    node.name(),
                    e.message,
                    crate::prompt::MARK_RETRY_AFTER
                ));
                // A fresh session: the refused prompt may sit in the old one's history.
                self.end(request);
                let mut layout = cached_prompt_with(request, false, ttl);
                if let Some(note) = note {
                    layout.blocks.push(text_block(note));
                }
                let session =
                    self.open(node, Some(&layout.system), ttl, false, !request.imported)?;
                self.prompt(node, &session, layout.blocks, &began)
            }
            other => other,
        }
    }
}

impl AcpmuxCompactor {
    fn call_inner(
        &self,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        let node = request.node;
        let Some(last) = followups.last() else {
            // A fresh conversation: whatever an earlier try left is gone.
            self.end(request);
            return self.first_call(request, None, started);
        };
        // A size retry is a fresh call, as the reference client makes it: a
        // new session with the node's first prompt (its cached prefix is read
        // again) and the retry note, never the model's own long line. The
        // node's counts carry over.
        let old = self.retire(node);
        let reply = self.first_call(request, Some(&last.retry), started);
        // The retry failed before it opened a session: the slot goes back.
        self.give_held(node);
        let Some(mut old) = old else { return reply };
        let mut live = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(l) = live.get_mut(&node) else {
            drop(live);
            // The paid attempt was retired, but its replacement never
            // started. Nothing remains for end_node to count or release.
            if let Err(error) = &reply {
                old.error = Some(error.message.clone());
                self.log_node(node, &old);
            }
            return reply;
        };
        if l.served_model.is_none() && l.route == old.route && l.model == old.model {
            l.served_model = old.served_model;
        }
        l.opened = old.opened;
        l.prompts += old.prompts;
        l.timing.add(old.timing);
        l.cost = match (l.cost, old.cost) {
            (Some(a), Some(b)) => Some(a + b),
            (a, b) => a.or(b),
        };
        if let Some(u) = old.usage {
            let sum = l.usage.get_or_insert_with(Usage::default);
            sum.input += u.input;
            sum.cache_read += u.cache_read;
            sum.cache_write += u.cache_write;
            sum.output += u.output;
        }
        if l.context.is_null() {
            l.context = old.context;
        }
        reply
    }

    /// A node's first prompt (with `note`, a size retry's), in a new session.
    fn first_call(
        &self,
        request: &CompactRequest,
        note: Option<&str>,
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        if self.claude()
            && self
                .port
                .system_prompt(&slot_preset(&self.spec.preset, self.spec.slot_offset))
        {
            return self.first_cached(request, note, started);
        }
        let mut blocks = request_blocks(request);
        if let Some(note) = note {
            blocks.push(text_block(note));
        }
        let session = self.open(
            request.node,
            None,
            self.cache_ttl.get(),
            false,
            !request.imported,
        )?;
        self.prompt(request.node, &session, blocks, started)
    }

    /// Ends `node`'s session for a fresh retry: no trace, no warm-up; the
    /// node keeps its slot for the retry (`held`). Its counts, for the next
    /// session of the node.
    fn retire(&self, node: NodeId) -> Option<Live> {
        let live = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&node)?;
        let _ = self.port.end_session(&live.id);
        self.delete_transcript(&live.cwd);
        self.wipe_codex(live.slot);
        if live.system.is_some() {
            let _ = self.port.set_system_prompt(&live.preset, "");
        }
        self.held
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(node, live.slot);
        Some(live)
    }
}

impl CompactModel for AcpmuxCompactor {
    fn call(&self, request: &CompactRequest, followups: &[Followup]) -> Result<Reply, ModelError> {
        self.call_started(request, followups, &|| {})
    }

    fn call_started(
        &self,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        if let Some(morph) = &self.morph
            && let Some(result) = morph.call(self, request, followups, started)
        {
            return result;
        }
        // A direct API selection names the global file. Never silently
        // switch to an agent account when it cannot be used.
        if self
            .spec
            .model
            .as_deref()
            .is_some_and(|m| m.starts_with("direct:morph-ultra/"))
        {
            return Err(ModelError::setup(
                "The selected Morph Ultra API route is unavailable. Check the memory summary model.",
            ));
        }
        let route = self.harness();
        let result = match self.call_inner(request, followups, started) {
            // The account cannot use the model: the node again, fresh, on the fallback.
            Err(e) if followups.is_empty() && self.switch_model(&e) => {
                self.end(request);
                self.call_inner(request, followups, started)
            }
            // The route is exhausted: one trace event per wait, then the node
            // again, fresh, on the other route when there is one.
            Err(e) if followups.is_empty() && optchat_host::capacity_wait(&e.message).is_some() => {
                let failed_over = self.fail_over(&e);
                self.trace_capacity(request.node, &route, &e, failed_over);
                if failed_over {
                    self.end(request);
                    self.call_inner(request, followups, started)
                } else {
                    Err(e)
                }
            }
            other => other,
        };
        if let Some(l) = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get_mut(&request.node)
        {
            l.error = result.as_ref().err().map(|e| e.message.clone());
            if l.context.is_null() {
                l.context = trace_context(request);
            }
        }
        result
    }

    fn route_changed(&self) {
        if let Some(morph) = &self.morph {
            morph.route_changed();
        }
    }

    fn end(&self, request: &CompactRequest) {
        if let Some(morph) = &self.morph {
            morph.end(self, request);
        }
        self.end_node(request.node);
    }
}

impl AcpmuxCompactor {
    /// Gives back the slot `node` kept for a size retry it did not use.
    fn give_held(&self, node: NodeId) {
        let kept = self
            .held
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&node);
        if let Some(k) = kept {
            self.slots.give(k);
        }
    }

    /// Ends `node`'s session: purges its transcript, gives its slot back
    /// and logs its use.
    fn end_node(&self, node: NodeId) {
        self.give_held(node);
        let Some(live) = self
            .live
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&node)
        else {
            return;
        };
        self.log_node(node, &live);
        // Purged: a node's session holds the chat's text, and nothing reads it again.
        let _ = self.port.end_session(&live.id);
        // So is Claude Code's own transcript of it (the whole view, each time),
        // and the slot preset's system prompt (the view's first piece).
        self.delete_transcript(&live.cwd);
        self.wipe_codex(live.slot);
        // The next node's session starts now, in this slot, so it does not
        // wait for one; else the slot goes back. Not after the start-up
        // probe: no chat work follows it, and its warm Claude Code sat idle
        // from launch until the idle reap (about 100 MB).
        if self.warm > 0 && node != PROBE_NODE && !is_describe(node) && self.slots.rewarm(self.warm)
        {
            // Off the node's path: starting Claude Code takes seconds, and
            // the node's line (and any turn waiting for it) must not wait.
            let (slot, system, ours) = (live.slot, live.system.clone(), live.ours);
            match self.me.upgrade() {
                Some(me) => {
                    let spawned = std::thread::Builder::new()
                        .name("optchat-compact-warm".into())
                        .spawn(move || me.warm_up(slot, system, ours));
                    if let Err(e) = spawned {
                        self.say(&format!("starting a warm compactor session: {e}"));
                        self.slots.give_slot(slot, true);
                    }
                }
                None => self.warm_up(slot, system, ours),
            }
        } else {
            if live.system.is_some() {
                let _ = self.port.set_system_prompt(&live.preset, "");
            }
            self.slots.give(live.slot);
        }
        self.schedule_idle_reap();
    }

    fn log_node(&self, node: NodeId, live: &Live) {
        use crate::brain::reaction_wake::JudgePurpose;
        let (label, what) = match live.purpose {
            Some(JudgePurpose::Reaction) => {
                ("reaction".to_owned(), "reaction classifier".to_owned())
            }
            Some(JudgePurpose::MemoryReview) => (
                "memory_review".to_owned(),
                "memory review request".to_owned(),
            ),
            None if node == PROBE_NODE => (node_label(node), "compactor probe".to_owned()),
            None if is_describe(node) => {
                (node_label(node), "compactor image description".to_owned())
            }
            None => (node_label(node), format!("compactor node {}", node.name())),
        };
        self.trace.emit(
            "node",
            json!({
                "node": label,
                "usage_key": format!("{}:{}", node.name(), live.id),
                "harness": live.route,
                "model": live.model,
                "served_model": live.served_model,
                "ms": live.opened.elapsed().as_millis() as u64,
                "prompts": live.prompts,
                "usage": live.usage.as_ref().map(crate::trace::usage),
                "cost_usd": live.cost,
                "ok": live.error.is_none(),
                "error": live.error.as_deref().map(|e| self.trace.text(e)),
                "context": live.context,
                "timing": live.timing.json(),
            }),
        );
        let tokens = match live.usage {
            Some(u) => format!(
                "uncached {} cache write {} cache read {} output {}",
                u.input, u.cache_write, u.cache_read, u.output
            ),
            None => "tokens not reported".to_owned(),
        };
        let cost = live.cost.map_or(String::new(), |c| format!(", ${c:.3}"));
        self.say(&format!(
            "{what} ({}, {}): {:.1} s, {} prompt(s), {tokens}{cost}",
            live.route,
            live.served_model
                .as_deref()
                .or(live.model.as_deref())
                .unwrap_or("default model"),
            live.opened.elapsed().as_secs_f64(),
            live.prompts
        ));
    }
}

/// A provider can omit a model. Only accept a bounded model ID from the
/// receipt, never a block of text supplied by the response.
fn receipt_model(model: Option<&str>) -> Option<String> {
    model
        .filter(|id| {
            !id.is_empty()
                && id.len() <= 200
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_./:+@".contains(&b))
        })
        .map(str::to_owned)
}

fn trace_context(request: &CompactRequest) -> Value {
    // Distinguish the original history, the per-node instructions/input
    // and the available answer space without logging their contents.
    json!({
        "bytes": request.context.len(),
        "system_bytes": request.system.len(),
        "step_bytes": request.step.len(),
        "room_bytes": request.room(),
        "hash": crate::trace::hash(&request.context),
        "pieces": crate::trace::pieces(&request.context),
        "system_hash": crate::trace::hash(&request.system),
    })
}

/// The trace's name of `node`: `probe` and `describe` for the ids no chat
/// node has (the start-up probe's level 63, image descriptions'), else its
/// `id+n`.
fn node_label(node: NodeId) -> String {
    if node == PROBE_NODE {
        "probe".to_owned()
    } else if is_describe(node) {
        "describe".to_owned()
    } else {
        node.name()
    }
}

/// Image descriptions count down from the top of level 0's id space.
fn is_describe(node: NodeId) -> bool {
    node.l == 0 && node.i > u64::MAX / 2
}

impl Drop for AcpmuxCompactor {
    /// The warm sessions end with the compactor: no Claude Code process
    /// outlives the host idle.
    fn drop(&mut self) {
        self.idle_timer.stop();
        for w in self.slots.drain_warm_where(|w| self.owns(w)) {
            self.end_warm(&w);
        }
    }
}

/// Image descriptions for the OptChat log (chief-done.md item 12): one
/// deny-all session per image, under a node id no chat node uses (level 0,
/// counting down from the top of the id space), ended at once.
impl crate::brain::images::Describe for AcpmuxCompactor {
    fn describe(&self, blocks: Vec<Value>) -> Result<String, String> {
        let n = self.describes.fetch_add(1, Ordering::SeqCst);
        let node = NodeId::new(0, u64::MAX - n);
        let session = self
            // A user's image: foreground work, ahead of an import.
            .open(node, None, self.cache_ttl.get(), false, true)
            .map_err(|e| e.message)?;
        let reply = self.prompt(node, &session, blocks, &|| {});
        self.end_node(node);
        reply.map(|r| r.text).map_err(|e| e.message)
    }
}

impl AcpmuxCompactor {
    /// The harness and model node `node` runs on instead of the compactor's.
    fn node_override(&self, node: NodeId) -> Option<NodeOverride> {
        self.overrides
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&node)
            .cloned()
    }
}

/// The reaction classifier (brain/reaction_wake.rs, a416): one deny-all
/// session per question on a compactor slot (its isolated configuration),
/// with the asked model and, when set, the asked harness, which must be of
/// the compactor's family (its slot presets are made for that family).
impl crate::brain::reaction_wake::ReactionJudge for AcpmuxCompactor {
    fn judge(&self, ask: &crate::brain::reaction_wake::JudgeAsk) -> Result<String, String> {
        self.judge_priced(ask).map(|(t, _)| t)
    }

    fn judge_priced(
        &self,
        ask: &crate::brain::reaction_wake::JudgeAsk,
    ) -> Result<(String, Option<f64>), String> {
        self.judge_for(ask, crate::brain::reaction_wake::JudgePurpose::Reaction)
    }

    fn review_if_current(
        &self,
        ask: &crate::brain::reaction_wake::JudgeAsk,
        account: &crate::compactor::ReviewAccount,
        current: &dyn Fn() -> bool,
    ) -> Result<(String, Option<f64>), String> {
        let purpose = crate::brain::reaction_wake::JudgePurpose::MemoryReview;
        self.pi_memory_review(ask, purpose, Some(current), account)
            .unwrap_or_else(|| Err("A verified Pi memory review account is required.".into()))
    }

    fn judge_for(
        &self,
        ask: &crate::brain::reaction_wake::JudgeAsk,
        purpose: crate::brain::reaction_wake::JudgePurpose,
    ) -> Result<(String, Option<f64>), String> {
        if let Some(result) = self.pi_memory_review(ask, purpose, None, &ReviewAccount::default()) {
            return result;
        }
        if let Some(h) = ask.harness.as_deref() {
            let mine = self.harness();
            let catalog = self.port.harness_catalog().unwrap_or(Value::Null);
            let family = |name: &str| crate::acpmux::harness_family(&catalog, name).ok();
            if h != mine && (family(h).is_none() || family(h) != family(&mine)) {
                return Err(format!(
                    "harness {h} is not of the compactor's family ({mine}); set a harness like {mine}, or leave it unset"
                ));
            }
        }
        let n = self.describes.fetch_add(1, Ordering::SeqCst);
        let node = NodeId::new(0, u64::MAX - n);
        self.overrides
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(
                node,
                NodeOverride {
                    purpose,
                    harness: ask.harness.clone(),
                    model: ask.model.clone(),
                    effort: ask.effort.clone(),
                },
            );
        let answer = self
            .open(node, None, self.cache_ttl.get(), false, true)
            .map_err(|e| e.message)
            .and_then(|session| {
                let reply = self.prompt(node, &session, vec![text_block(&ask.prompt)], &|| {});
                // The node's cost, before end_node removes its record.
                let cost = self
                    .live
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .get(&node)
                    .and_then(|l| l.cost);
                self.end_node(node);
                reply.map(|r| (r.text, cost)).map_err(|e| e.message)
            });
        self.overrides
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&node);
        answer
    }
}

pub(crate) fn private_dir(dir: &Path) -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
}

fn text_block(text: &str) -> Value {
    json!({"type": "text", "text": text})
}

/// The node's first prompt: the system text, the context cut at the view's
/// cache marks (section 8), then the step, one text block each. acpmux
/// forwards text blocks without `cache_control`, so the pieces keep the
/// spec's order and boundaries but carry no breakpoints (README).
pub fn request_blocks(request: &CompactRequest) -> Vec<Value> {
    let mut blocks = vec![text_block(&request.system)];
    blocks.extend(
        optchat_core::cache_pieces(&request.context)
            .into_iter()
            .map(text_block),
    );
    blocks.push(text_block(&request.step));
    blocks
}

/// The compactor presets' harness arguments on a Claude harness: acpmux's
/// allowlist of preset args, every one of which takes a capability away: no
/// tools, no MCP servers, no transcript, no user or local settings, no
/// skills or slash commands. The system prompt is the preset's
/// `systemPrompt` text (acpmux writes and checks the file), never a path.
pub const COMPACTOR_ARGS: [&str; 7] = [
    "--tools",
    "",
    "--strict-mcp-config",
    "--no-session-persistence",
    "--setting-sources",
    "project",
    "--disable-slash-commands",
];

/// The slot presets' system prompt at install, before any node sets its
/// own (acpmux needs some text to take the key, which detects support).
pub const COMPACTOR_PROMPT_SEED: &str = "optchat compactor (each node sets its own system prompt)";

pub use crate::prompt::CachedPrompt;
use crate::prompt::{CacheTtl, SharedTtl};

/// A node's first prompt in the cached layout (`prompt::cached_layout`): the
/// compactor's system text plus the context up to its first cache mark is
/// the session's system prompt, then the rest of the context with one
/// marker at the last mark, then the step.
pub fn cached_prompt(request: &CompactRequest, marker: bool) -> CachedPrompt {
    crate::prompt::cached_layout_at_marks(&request.system, &request.context, &request.step, marker)
}

/// `cached_prompt` with its mark at `ttl` (the turns' TTL on this route).
pub fn cached_prompt_with(request: &CompactRequest, marker: bool, ttl: CacheTtl) -> CachedPrompt {
    let mark = marker
        .then(|| crate::prompt::Mark::last_whole(&request.context, ttl))
        .flatten();
    crate::prompt::cached_layout_marked(&request.system, &request.context, &request.step, mark)
}

/// Whether a failed turn's error is the API's limit of four cache
/// breakpoints ("A maximum of 4 blocks with cache_control may be provided.
/// Found 5."): a Claude Code that places a fourth one of its own.
pub fn is_marker_limit_error(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("cache_control") && (lower.contains("maximum") || lower.contains("too many"))
}

/// Whether a failed Claude turn's error text is a refusal: Claude Code's
/// refusal messages all link the usage policy (2.1.289: "... safeguards
/// flagged this message (https://www.anthropic.com/legal/aup) ...";
/// older: "... appears to violate our Usage Policy ..."). A usage limit,
/// an overload or a dead process is not one: those are retried.
pub fn is_refusal_error(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("anthropic.com/legal/aup")
        || lower.contains("usage policy")
        || lower.contains("safeguards flagged")
}

/// Drops a lead-in line ("Here is the line:") before the summary line,
/// which the model or Claude Code sometimes writes. A lead-in ends with a
/// colon and has no other `: ` in it, so a real line ("user: asked:") stays.
pub fn strip_preamble(text: &str) -> String {
    let text = text.trim();
    let lines: Vec<&str> = text.lines().collect();
    let mut start = 0;
    while start + 1 < lines.len() {
        let line = lines[start].trim();
        if line.is_empty() || (line.ends_with(':') && line.len() < 100 && !line.contains(": ")) {
            start += 1;
        } else {
            break;
        }
    }
    if start == 0 {
        return text.to_owned();
    }
    lines[start..].join("\n").trim().to_owned()
}

/// The name Claude Code gives the project directory of `cwd` under its
/// configuration's `projects/`: every character but ASCII letters and
/// digits becomes `-`.
pub fn project_dir_name(cwd: &Path) -> String {
    cwd.to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

/// The first Claude Code version known to have each model in its own model
/// list (2.1.287 has no claude-haiku-5-5; 2.1.293 has it, with its prices).
const KNOWN_SINCE: &[(&str, [u32; 3])] = &[("claude-haiku-5-5", [2, 1, 293])];

/// Whether Claude Code `version` knows `model`: None when this table has no
/// entry for the model or the version does not parse.
pub fn harness_knows_model(model: &str, version: &str) -> Option<bool> {
    let since = KNOWN_SINCE.iter().find(|(m, _)| *m == model)?.1;
    let mut parts = version.trim().split('.').map(|p| p.parse::<u32>().ok());
    let mut have = [0u32; 3];
    for slot in &mut have {
        *slot = parts.next()??;
    }
    Some(have >= since)
}

/// The Claude Code version its `system/init` reported (acpmux records it as
/// a `session_info_update`).
pub fn claude_code_version(events: &[AcpmuxEvent]) -> Option<String> {
    events
        .iter()
        .filter(|e| e.kind == "session_info_update")
        .find_map(|e| {
            e.msg
                .get("params")
                .and_then(|p| p.pointer("/update/_meta/claude/version"))
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
}

/// Section 4.2 says a compactor call has no tools: the probe fails when the
/// session's Claude Code reports a tool or an MCP server (its `system/init`,
/// which acpmux records as a `session_info_update`), or when the session
/// offers a skill (codex-acp's `available_commands_update`).
pub fn check_isolation(events: &[AcpmuxEvent]) -> Result<(), String> {
    for event in events {
        // Codex lists every skill it loaded as a `$name` command (a user
        // skill, a plugin's, a bundled one); a chat line that names one
        // would pull its text into the node.
        if event.kind == "available_commands_update" {
            let skills: Vec<&str> = event
                .msg
                .get("params")
                .and_then(|p| p.pointer("/update/availableCommands"))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|c| c.get("name").and_then(Value::as_str))
                .filter(|name| name.starts_with('$'))
                .collect();
            if !skills.is_empty() {
                return Err(format!(
                    "the compactor session is not isolated: it offers skills [{}]",
                    skills.join(", ")
                ));
            }
            continue;
        }
        if event.kind != "session_info_update" {
            continue;
        }
        let Some(claude) = event
            .msg
            .get("params")
            .and_then(|p| p.pointer("/update/_meta/claude"))
        else {
            continue;
        };
        let names = |key: &str| -> Vec<String> {
            claude
                .get(key)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|v| match v {
                    Value::String(s) => s.clone(),
                    other => other
                        .get("name")
                        .and_then(Value::as_str)
                        .map_or_else(|| other.to_string(), str::to_owned),
                })
                .collect()
        };
        let (tools, servers) = (names("tools"), names("mcp_servers"));
        if !tools.is_empty() || !servers.is_empty() {
            return Err(format!(
                "the compactor session is not isolated: it offers tools [{}] and MCP servers [{}]",
                tools.join(", "),
                servers.join(", ")
            ));
        }
    }
    Ok(())
}

/// The start-up probe of both compactor models: the main one, then the
/// refusal fallback (which nothing else checks until a node is refused).
pub fn probe_models(
    main: &dyn CompactModel,
    fallback: Option<&dyn CompactModel>,
    system: &str,
) -> Result<String, String> {
    let line =
        optchat_host::probe(main, system).map_err(|e| format!("the compactor model: {e}"))?;
    if let Some(fallback) = fallback {
        optchat_host::probe(fallback, system)
            .map_err(|e| format!("the fallback model (for refused nodes): {e}"))?;
    }
    Ok(line)
}

/// The compactor's Claude Code settings (each slot's project settings, and
/// its own configuration's user settings): every tool denied, no
/// auto-memory, no hooks (the user's included), no bundled skills, and a
/// one-day transcript retention for whatever `end` could not delete.
pub fn compactor_settings() -> Value {
    compactor_settings_for(CacheTtl::OneHour)
}

/// `compactor_settings` with Claude Code's own marks at `ttl`, the TTL of
/// the node's mark (the API refuses a 1h mark after a 5m one): its
/// `promptCacheTtl`, and at 5 minutes FORCE_PROMPT_CACHING_5M, which wins
/// over a subscription login's 1 hour.
pub fn compactor_settings_for(ttl: CacheTtl) -> Value {
    compactor_settings_with(ttl, false)
}

/// `compactor_settings_for`, and with `ours` (the node's first message
/// carries our mark) DISABLE_PROMPT_CACHING=1: Claude Code marks its two
/// system blocks and the last two messages of every later request in a
/// session (a size-loop follow-up), and the API takes at most 4 marks.
pub fn compactor_settings_with(ttl: CacheTtl, ours: bool) -> Value {
    let mut value = json!({
        "permissions": {"deny": DENIED_TOOLS.as_slice()},
        "autoMemoryEnabled": false,
        "hooks": {},
        "disableAllHooks": true,
        "disableBundledSkills": true,
        "promptCacheTtl": ttl.as_str(),
        "enableAllProjectMcpServers": false,
        // No `cleanupPeriodDays`: the slot runs on the user's Claude home,
        // whose every project the retention sweep would reach
        // (session_dir::PROJECT_SETTINGS_STORE_WIDE_KEYS). `end` deletes the
        // node's transcript; TurnRetention prunes what a crash left.
    });
    let mut env = serde_json::Map::new();
    if ttl == CacheTtl::FiveMinutes {
        env.insert("FORCE_PROMPT_CACHING_5M".into(), json!("1"));
    }
    if ours {
        env.insert("DISABLE_PROMPT_CACHING".into(), json!("1"));
    }
    if !env.is_empty() {
        value["env"] = Value::Object(env);
    }
    value
}

/// Creates the compactor's configuration directory (0700) and its settings.
pub fn prepare_config(dir: &Path) -> io::Result<()> {
    private_dir(dir)?;
    write_settings(&dir.join("settings.json"))
}

fn write_settings(path: &Path) -> io::Result<()> {
    write_settings_for(path, CacheTtl::OneHour, false, &BTreeMap::new())
}

/// The slot settings at `ttl`, with `user_env` (the user's Claude Code
/// settings env: the slot loads no user setting source) under the slot's
/// own env.
fn write_settings_for(
    path: &Path,
    ttl: CacheTtl,
    ours: bool,
    user_env: &BTreeMap<String, String>,
) -> io::Result<()> {
    let mut settings = compactor_settings_with(ttl, ours);
    if !user_env.is_empty() {
        let mut env: serde_json::Map<String, Value> = user_env
            .iter()
            .map(|(k, v)| (k.clone(), Value::String(v.clone())))
            .collect();
        if let Some(own) = settings.get("env").and_then(Value::as_object) {
            env.extend(own.clone());
        }
        settings["env"] = Value::Object(env);
    }
    // It may hold the user's settings env (an API token): the user's alone.
    crate::session_dir::write_private(
        path,
        format!(
            "{}\n",
            serde_json::to_string_pretty(&settings).map_err(io::Error::other)?
        )
        .as_bytes(),
    )
}

/// The user's Claude Code home: `CLAUDE_CONFIG_DIR` of the host, else
/// `~/.claude` (where claude-sr puts every session's transcript).
pub fn user_claude_home() -> PathBuf {
    if let Some(dir) = crate::cli::env("CLAUDE_CONFIG_DIR") {
        return PathBuf::from(dir);
    }
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| "/".into())
        .join(".claude")
}

/// The acpmux preset of compactor slot `k` (`<base>-slot-<k>`). One preset
/// per slot: a node sets its slot preset's system prompt just before its
/// session starts, and no other node uses that slot meanwhile.
pub fn slot_preset(base: &str, k: usize) -> String {
    format!("{base}-slot-{k}")
}

/// acpmux's highest built-in compactor slot (`optchat-compact-<id>-slot-63`,
/// acpmux `config/chief_builtins.rs`): a slot past it gets no isolated env.
pub const MAX_PRESET_SLOT: usize = 63;

/// The compactor's acpmux presets (`optchat-compact-<home id>-slot-<k>`, one
/// per slot), which every compactor session requires.
/// OPTCHAT_CHIEF_ISOLATE=0 does not touch them.
pub fn compactor_presets(paths: &Paths, home: &Path, harness: &str, family: Family) -> Vec<Preset> {
    compactor_presets_at(paths, home, harness, family, 0)
}

/// `compactor_presets` for slots `offset..offset + compactor_slot_count()`:
/// each family compaction may follow (compactor_follow.rs) has its own
/// range, as acpmux fills a slot preset's env from its harness's family and
/// knows only the `-slot-<k>` names.
pub fn compactor_presets_at(
    paths: &Paths,
    home: &Path,
    harness: &str,
    family: Family,
    offset: usize,
) -> Vec<Preset> {
    let base = format!("optchat-compact-{}", home_id(home));
    let slots = offset..offset + compactor_slot_count();
    if family == Family::Codex {
        // Codex: the slot's own CODEX_HOME and the Chief's compactor cache key.
        return slots
            .map(|k| Preset {
                name: slot_preset(&base, k),
                harness: harness.to_owned(),
                env: BTreeMap::from([
                    // No cmux agent tools (acpmux `agent_tools.rs`): a
                    // compactor session stays isolated.
                    ("ACPMUX_AGENT_TOOLS".to_owned(), "0".to_owned()),
                    // No user skills (`$HOME/.agents/skills`): a private,
                    // empty HOME (`codex_private_home`).
                    (
                        "HOME".to_owned(),
                        crate::codex_home::codex_private_home(&paths.compactor_codex)
                            .display()
                            .to_string(),
                    ),
                    (
                        "CODEX_HOME".to_owned(),
                        codex_slot_home(&paths.compactor_codex, k)
                            .display()
                            .to_string(),
                    ),
                ])
                .into_iter()
                .chain(codex_preset_env(home, "compact"))
                .chain(crate::codex_home::chief_codex(paths).map(|c| {
                    (
                        crate::codex_home::CODEX_PATH_ENV.to_owned(),
                        c.display().to_string(),
                    )
                }))
                .collect(),
                args: Vec::new(),
                system_prompt: None,
            })
            .collect();
    }
    let mut env = BTreeMap::new();
    // No cmux agent tools (acpmux `agent_tools.rs`); `--strict-mcp-config`
    // already keeps them out, this says so for every harness.
    env.insert("ACPMUX_AGENT_TOOLS".to_owned(), "0".to_owned());
    // Claude Code env, flags and system prompts: a Claude harness only
    // (claude, claude-sr, ...); another harness keeps a clean env.
    let claude = family == Family::Claude;
    if claude {
        // No CLAUDE_CONFIG_DIR of its own (cx-1hpt): the user's Claude login
        // lives with the user's Claude home, and a plain `claude` compactor in
        // an empty one cannot sign in. The slot's project settings (every tool
        // denied, no hooks, no auto-memory, no bundled skills), the env below
        // and the preset's flags keep the session isolated; `end` deletes its
        // transcript there.
        // One sticky subrouter account for every node of this Chief, so nodes
        // read each other's cached context (claude-sr; harmless elsewhere).
        env.insert(
            SUBROUTER_SESSION_KEY_ENV.to_owned(),
            codex_cache_key(home, "compact"),
        );
        env.insert(SUBROUTER_SESSION_HEADER_ENV.to_owned(), "1".to_owned());
        for key in [
            "CLAUDE_CODE_DISABLE_AUTO_MEMORY",
            "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
            "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS",
            // A refusal must reach the host, whose fallback model is probed.
            "CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK",
        ] {
            env.insert(key.to_owned(), "1".to_owned());
        }
        env.extend(crate::session_dir::claude_session_env());
    }
    slots
        .map(|k| Preset {
            name: slot_preset(&base, k),
            harness: harness.to_owned(),
            env: env.clone(),
            args: if claude {
                COMPACTOR_ARGS.iter().map(|a| (*a).to_owned()).collect()
            } else {
                Vec::new()
            },
            system_prompt: claude.then(|| COMPACTOR_PROMPT_SEED.to_owned()),
        })
        .collect()
}

/// The effort of a Claude compactor session: medium, with Claude Haiku 5.5
/// (`optchat_host::DEFAULT_EFFORT`, chosen by measurement). acpmux maps
/// `effort` onto Claude Code's `--effort`.
pub const COMPACTOR_EFFORT: &str = optchat_host::DEFAULT_EFFORT;

/// The effort of a codex compactor session (codex's `reasoning_effort`):
/// medium, as section 4.2 runs its compactor; codex is not Haiku.
pub const CODEX_COMPACTOR_EFFORT: &str = "medium";

/// The default effort of `family`'s compactor sessions; another harness
/// keeps its own default (its effort names are not known here).
pub fn compactor_effort(family: Family) -> Option<String> {
    match family {
        Family::Claude => Some(COMPACTOR_EFFORT.to_owned()),
        Family::Codex => Some(CODEX_COMPACTOR_EFFORT.to_owned()),
        Family::Other => None,
    }
}

/// The compactor model a Claude Code harness is asked for: the full id
/// `claude-haiku-5-5` (`optchat_host::DEFAULT_MODEL`). Claude Code 2.1.287
/// only warns that it does not list it ("[claude-code:unrecognized_model]")
/// and runs it; its `haiku` alias is Haiku 4.5 (measured: 52 s and no
/// prompt caching for one node, against 1.3 s at effort low).
pub const CLAUDE_CODE_COMPACTOR_MODEL: &str = optchat_host::DEFAULT_MODEL;

/// The compactor's other route when `harness` is exhausted: the user's own
/// Claude login (`claude`) for a pooled or routed Claude harness, when
/// acpmux has it (`admitted`). None: no other route.
pub fn derived_alternate(harness: &str, admitted: &[String]) -> Option<String> {
    let own = "claude";
    (harness != own && harness.starts_with("claude") && admitted.iter().any(|h| h == own))
        .then(|| own.to_owned())
}

/// Whether `model` is a Claude-specific model id or alias that must never be
/// sent to a non-Claude harness (Codex, Antigravity, Gemini, ...).
pub fn is_claude_only_model(model: &str) -> bool {
    let lower = model.trim().to_ascii_lowercase();
    let bare = lower.strip_prefix("anthropic/").unwrap_or(&lower);
    let base = bare.split('[').next().unwrap_or(bare);
    base.starts_with("claude-") || matches!(base, "haiku" | "sonnet" | "opus" | "claude")
}

/// Drops a Claude-only model when `family` is not `Family::Claude`.
pub fn sanitize_model_for_family(family: Family, model: Option<String>) -> Option<String> {
    let model = model.and_then(|m| {
        let trimmed = m.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_owned())
    });
    match model {
        Some(m) if family != Family::Claude && is_claude_only_model(&m) => None,
        other => other,
    }
}

/// The default compactor model of `family`'s harness (None: the harness's
/// own default model).
pub fn compactor_model_for(family: Family) -> Option<String> {
    (family == Family::Claude).then(|| CLAUDE_CODE_COMPACTOR_MODEL.to_owned())
}

/// Whether a failed compactor turn says the account cannot use the model:
/// Claude Code's "There's an issue with the selected model (...). It may
/// not exist or you may not have access to it", or the API's
/// `not_found_error` for the model. A usage limit or an overload is not.
pub fn is_model_unavailable(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("issue with the selected model")
        || lower.contains("may not exist or you may not have access")
        || (lower.contains("not_found_error") && lower.contains("model"))
}

/// The compactor's working directory for `home` (its slot directories
/// are under it): `optchat-compact-<home id>` in the system temp dir.
pub fn compactor_work(home: &Path) -> PathBuf {
    std::env::temp_dir().join(format!("optchat-compact-{}", home_id(home)))
}

/// How the compactor's sessions start for `home`.
pub fn compactor_spec(
    paths: &Paths,
    home: &Path,
    harness: &str,
    family: Family,
    model: Option<&str>,
) -> CompactorSpec {
    CompactorSpec {
        work: compactor_work(home),
        turn_session: paths.session.clone(),
        transcript_dirs: vec![paths.compactor_config.clone(), user_claude_home()],
        preset: format!("optchat-compact-{}", home_id(home)),
        name: format!("optchat-compact-{}", home_id(home)),
        harness: harness.to_owned(),
        family,
        codex_home: paths.compactor_codex.clone(),
        model: model.map(str::to_owned),
        effort: compactor_effort(family),
        timeout: CALL_TIMEOUT,
        chief: home_id(home),
        user_env: crate::session_dir::host_user_env(),
        fast: false,
        slot_offset: 0,
    }
}

pub use crate::codex_home::*;

/// `sr claude proxy` sends this as `X-Subrouter-Session` (subrouter PR 511):
/// the subrouter keeps every process with one key on one sticky account, so
/// fresh per-turn Claude Code processes of one Chief share its prompt cache.
/// Earlier `sr` builds ignore it.
pub const SUBROUTER_SESSION_KEY_ENV: &str = "SUBROUTER_SESSION_KEY";

/// `1`: acpmux sends [`SUBROUTER_SESSION_KEY_ENV`] as the
/// `X-Subrouter-Session` header itself (acpmux `subrouter_session.rs`), so
/// routes whose launcher ignores the key (`sr2 claude`) stay sticky too.
/// Turns and compactor nodes opt in; subagents (one long session each) do not.
pub const SUBROUTER_SESSION_HEADER_ENV: &str = "SUBROUTER_SESSION_HEADER";

/// Which model builds the compactor's nodes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompactRoute {
    /// A deny-all acpmux session per node (the harness's own sign-in).
    Acpmux,
    /// The Messages API at `OPTCHAT_ANTHROPIC_BASE_URL` with a real key.
    Api,
}

impl CompactRoute {
    pub fn name(self) -> &'static str {
        match self {
            CompactRoute::Acpmux => "acpmux",
            CompactRoute::Api => "api",
        }
    }
}

/// `OPTCHAT_COMPACTOR` when set (`acpmux` or `api`); else acpmux on the
/// team subrouter or without a real key, the Messages API on a configured
/// endpoint with a key.
pub fn compact_route(choice: Option<&str>, config: &Config) -> Result<CompactRoute, String> {
    match choice {
        Some("acpmux") => Ok(CompactRoute::Acpmux),
        Some("api") => Ok(CompactRoute::Api),
        Some(other) => Err(format!("OPTCHAT_COMPACTOR={other}: use acpmux or api")),
        // Purely local ACP: the Messages API only when asked for.
        None => {
            let _ = config;
            Ok(CompactRoute::Acpmux)
        }
    }
}

#[cfg(test)]
mod over_budget_tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicUsize};

    /// 2026-12-07: 16 compactor sessions on a machine at load 66-370; 90 of
    /// 244 nodes timed out with no prompt. Over budget, two work; when the
    /// load falls, the waiting nodes go on without a slot freeing.
    #[test]
    fn an_over_budget_machine_runs_at_most_two_compactor_sessions_and_widens_when_it_has_room() {
        let over = Arc::new(AtomicBool::new(true));
        let read = over.clone();
        // Spare slots: on the base a freed slot would start a warm session here.
        let slots = Slots::with_budget(16, 4, Box::new(move || read.load(Ordering::SeqCst)));
        let holding = Arc::new(AtomicUsize::new(0));
        let workers: Vec<_> = (0..6)
            .map(|_| {
                let slots = slots.clone();
                let holding = holding.clone();
                std::thread::spawn(move || {
                    let _got = slots.acquire(None, true);
                    holding.fetch_add(1, Ordering::SeqCst);
                })
            })
            .collect();
        let deadline = Instant::now() + Duration::from_secs(10);
        while holding.load(Ordering::SeqCst) < OVER_BUDGET_SESSIONS && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        // The cap is an upper bound: no later read may see more than two.
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(holding.load(Ordering::SeqCst), OVER_BUDGET_SESSIONS);
        assert!(!slots.rewarm(4), "no warm session starts over budget");

        over.store(false, Ordering::SeqCst);
        let deadline = Instant::now() + BUDGET_RECHECK + Duration::from_secs(5);
        while holding.load(Ordering::SeqCst) < 6 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(holding.load(Ordering::SeqCst), 6, "the width is 16 again");
        for w in workers {
            w.join().unwrap();
        }
    }

    #[test]
    fn the_session_width_is_the_setting_unless_the_machine_is_over_budget() {
        assert_eq!(session_width(16, false), 16);
        assert_eq!(session_width(16, true), OVER_BUDGET_SESSIONS);
        assert_eq!(session_width(1, true), 1);
    }
}
