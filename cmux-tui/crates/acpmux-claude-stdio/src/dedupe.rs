//! Harness magic `dedupe`: a call whose answer is already in the model's context is answered
//! with a one-line stub instead of running again.
//!
//! Measured on our own sessions (leo-workspace `tools/costs_sessions.py`, 2026-11-20): 6.7% of
//! tool calls were identical (tool and input) to an earlier call in the same session, and every
//! extra request reads the whole context again. Claude Code 2.1.331 carries its own "File
//! unchanged since last read" stub, but it did not fire in a `claude -p` stream-json session: two
//! Reads of one unchanged file, in separate steps, both returned the whole file (2026-11-24, haiku
//! and sonnet). So acpmux answers them itself, through a PreToolUse hook callback
//! ([`DEDUPE_CALLBACK`]) registered at `initialize` beside `cmux-repo-sync` and
//! `acpmux-policy-gate`. Claude Code runs every matching hook and takes the strictest answer, so
//! the gate still holds: this callback only ever answers nothing or `deny` with the stub.
//!
//! Two kinds of call are stubbed, each at most once per earlier result (the model that asks
//! again gets the call run, so a context that lost the earlier result costs one call, not a
//! loop):
//! - a `Read` of a file (same path, the same lines or fewer) whose content hash and stat are
//!   what they were when this session last read it;
//! - in the same turn, the same Bash command from a short read-only list whose every input
//!   (`dedupe_shell.rs`) stats the same;
//! - a `Grep` or `Glob` with the same input from the same directory, when no directory or file in
//!   the tree it searches has moved since (`dedupe_search.rs`; RFD 0147 names Read, Grep and Glob).
//!
//! State resets on a compaction (`compact_boundary`), on `/clear`, after 5 minutes with no tool
//! call (Claude Code may clear old tool results once its prompt cache has lapsed), and with the
//! process (a resumed chat is a new process with a new translator). A subagent's calls are kept
//! apart from the main thread's: its context is its own.
//!
//! The output cap the feature also planned is Claude Code's already: a Bash result over 30,000
//! characters is saved to a file and the model gets a 2 KB preview and the path (38 KB and 59.5
//! KB results, measured the same day), so acpmux adds nothing there.
//!
//! A file the hub's prefetch attached to the prompt (`hub/prefetch.rs`, RFD 0160) is entered
//! as the prompt goes out ([`Dedupe::seed_prefetch`]), when it is still the blob the block names:
//! a later Read of those lines, the file unchanged, gets a stub that points back at the
//! attachment (`readsStubbedPrefetched`).
//!
//! Off by default (Leo, 2026-11-26: "identify all the weird opinionated fleet things we shipped
//! into the app and remove them"): it refuses a call the agent made, so only a person who asked
//! for it gets it. On: `agents.harnessMagic.dedupe.enabled: true`; `ACPMUX_HM_DEDUPE=0` turns it
//! off whatever the file says. Fails open: any
//! error, a fingerprint that takes over [`WORK_BOUND`], or a call it does not know passes through
//! with no decision. Counted per turn on the prompt result's `_meta.harnessMagic.dedupe`, which
//! the hub puts on `turn_result` (`readsStubbed`, `callsStubbed`, `searchesStubbed`,
//! `estTokensSaved`).
//!
//! Its regret (RFD 0147, "What would change it") is counted beside them: `stubRegrets`, a stub
//! the model did not take, as it asked for the same answer again (the same call, or a Bash
//! command naming a file whose Read was stubbed); `spills`, a tool result Claude Code saved to a
//! file (`<persisted-output>`), and `spillReadBacks`, a spill file the model then read. The
//! scorecard divides them (`dedupeRegretRate`, `spillReadBackRate`), per turn group and feature.

use super::dedupe_search::{self, Search};
use super::dedupe_shell::{self, Inputs};
use super::*;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// The callback's id.
pub const DEDUPE_CALLBACK: &str = "acpmux-dedupe";
/// The tools it is fired for.
pub const DEDUPE_MATCHER: &str = "Read|Bash|Grep|Glob";
/// Claude Code's wait for the answer, in seconds. The answer comes in milliseconds; a fingerprint
/// past [`WORK_BOUND`] answers nothing.
pub(super) const DEDUPE_TIMEOUT_S: u64 = 30;
/// The setting that turns it on (off unless `true`).
pub const SETTING_ENABLED: &str = "agents.harnessMagic.dedupe.enabled";
/// The daemon's switch, over the setting: `0` (or `false`, `off`, `no`) turns it off, `1` (or
/// `true`, `on`, `yes`) on.
pub const KILL_ENV: &str = "ACPMUX_HM_DEDUPE";

const IDLE_RESET: Duration = Duration::from_secs(300);
const WORK_BOUND: Duration = Duration::from_secs(3);
/// The largest file it hashes; a bigger one passes through.
const MAX_HASHED: u64 = 4 << 20;
/// Claude Code's Read with no `limit` shows this many lines.
const DEFAULT_READ_LINES: u64 = 2000;
const MAX_READS_PER_FILE: usize = 4;
const MAX_PENDING: usize = 512;
const MAX_RECORDS: usize = 4096;

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Turns the feature on for this test thread, whatever the settings file says (it is off by
    /// default; a `#[tokio::test]` runs on one thread).
    pub static ON_FOR_TEST: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Whether the feature is on now (the setting is read at most every 5 s).
pub fn enabled() -> bool {
    let env = std::env::var(KILL_ENV).ok();
    if env_off(env.as_deref()) {
        return false;
    }
    if env.as_deref().is_some_and(|v| {
        matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "on" | "yes")
    }) {
        return true;
    }
    #[cfg(any(test, feature = "test-support"))]
    if ON_FOR_TEST.with(std::cell::Cell::get) {
        return true;
    }
    static CACHE: std::sync::Mutex<Option<(Instant, bool)>> = std::sync::Mutex::new(None);
    let Ok(mut cache) = CACHE.lock() else { return false };
    if let Some((at, on)) = *cache
        && at.elapsed() < Duration::from_secs(5)
    {
        return on;
    }
    let on = crate::runtime::runtime()
        .read_user_setting(SETTING_ENABLED)
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    *cache = Some((Instant::now(), on));
    on
}

/// Whether the feature is on for `doc` and the daemon's switch value `env`, uncached: the
/// harness-magic stamp's reading (`hub/harness_magic.rs`), so the scorecard can split turns by it.
// Its reader, the harness-magic stamp, is not wired yet; kept for it, not deleted.
#[allow(dead_code)]
pub fn enabled_with(doc: Option<&Value>, env: Option<&str>) -> bool {
    if env_off(env) {
        return false;
    }
    if env.is_some_and(|v| {
        matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "on" | "yes")
    }) {
        return true;
    }
    enabled_in(doc)
}

/// On unless the settings document turns it off.
pub(super) fn enabled_in(doc: Option<&Value>) -> bool {
    doc.and_then(|d| json_dotted_value(d, SETTING_ENABLED)).and_then(|v| v.as_bool()) == Some(true)
}

pub(super) fn env_off(value: Option<&str>) -> bool {
    matches!(
        value.map(|v| v.trim().to_ascii_lowercase()).as_deref(),
        Some("0" | "false" | "off" | "no")
    )
}

/// A turn's counts.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Counters {
    pub reads_stubbed: u64,
    pub calls_stubbed: u64,
    pub searches_stubbed: u64,
    pub est_tokens_saved: u64,
    /// Of `reads_stubbed`, those answered from a prefetch attachment.
    pub reads_stubbed_prefetched: u64,
    /// Stubs the model asked past: the same call again, or a Bash command naming a file whose
    /// Read was stubbed.
    pub stub_regrets: u64,
    /// Tool results Claude Code saved to a file (`<persisted-output>`).
    pub spills: u64,
    /// Of those, spill files a later call named.
    pub spill_read_backs: u64,
}

impl Counters {
    pub(super) fn to_json(self) -> Value {
        json!({
            "readsStubbed": self.reads_stubbed,
            "callsStubbed": self.calls_stubbed,
            "searchesStubbed": self.searches_stubbed,
            "estTokensSaved": self.est_tokens_saved,
            "readsStubbedPrefetched": self.reads_stubbed_prefetched,
            "stubRegrets": self.stub_regrets,
            "spills": self.spills,
            "spillReadBacks": self.spill_read_backs,
        })
    }
}

/// A call the callback knows.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Call {
    /// `lines`: the first line and one past the last.
    Read {
        path: PathBuf,
        lines: (u64, u64),
    },
    Shell {
        cwd: String,
        command: String,
        inputs: Inputs,
    },
    /// A `Grep` or `Glob`; `key`: its whole input, keys sorted.
    Search {
        cwd: String,
        key: String,
        search: Search,
    },
}

impl Call {
    /// The call in a PreToolUse hook `input`, when it is one the callback may stub.
    pub fn of(input: &Value) -> Option<Call> {
        let tool = input.get("tool_name")?.as_str()?;
        let args = input.get("tool_input")?.as_object()?;
        match tool {
            "Read" => {
                if args.keys().any(|k| !matches!(k.as_str(), "file_path" | "offset" | "limit")) {
                    return None;
                }
                let path = PathBuf::from(args.get("file_path")?.as_str()?);
                if !path.is_absolute() {
                    return None;
                }
                let number = |k: &str| match args.get(k) {
                    None | Some(Value::Null) => Some(None),
                    Some(v) => v.as_u64().map(Some),
                };
                let start = number("offset")?.unwrap_or(1).max(1);
                let count = number("limit")?.unwrap_or(DEFAULT_READ_LINES);
                Some(Call::Read { path, lines: (start, start.saturating_add(count)) })
            }
            "Bash" => {
                if args.keys().any(|k| !matches!(k.as_str(), "command" | "description" | "timeout"))
                {
                    return None;
                }
                let command = args.get("command")?.as_str()?.trim().to_owned();
                let cwd = input.get("cwd")?.as_str()?.to_owned();
                if !Path::new(&cwd).is_absolute() {
                    return None;
                }
                let inputs = dedupe_shell::inputs(&command, Path::new(&cwd))?;
                Some(Call::Shell { cwd, command, inputs })
            }
            "Grep" | "Glob" => {
                let cwd = input.get("cwd")?.as_str()?.to_owned();
                if !Path::new(&cwd).is_absolute() {
                    return None;
                }
                let search = dedupe_search::search(tool, args, Path::new(&cwd))?;
                let sorted: std::collections::BTreeMap<_, _> = args.iter().collect();
                let key = format!("{tool} {}", serde_json::to_string(&sorted).ok()?);
                Some(Call::Search { cwd, key, search })
            }
            _ => None,
        }
    }

    /// The fingerprint of what the call's answer depends on, or `None` when it cannot be taken.
    pub fn fingerprint(&self) -> Option<String> {
        match self {
            Call::Read { path, .. } => file_fingerprint(path),
            Call::Shell { inputs, .. } => dedupe_shell::fingerprint(inputs),
            Call::Search { search, .. } => dedupe_search::fingerprint(
                search,
                Instant::now().checked_add(WORK_BOUND).unwrap_or_else(Instant::now),
            ),
        }
    }
}

/// A regular file's stat and content hash.
fn file_fingerprint(path: &Path) -> Option<String> {
    file_fingerprint_and_bytes(path).map(|(f, _)| f)
}

/// [`file_fingerprint`] and the bytes it was taken from.
fn file_fingerprint_and_bytes(path: &Path) -> Option<(String, Vec<u8>)> {
    use sha2::Digest;
    use std::io::Read;
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() > MAX_HASHED {
        return None;
    }
    let before = dedupe_shell::FileStamp::from_meta(&meta);
    let len = usize::try_from(meta.len()).ok()?;
    let mut file = std::fs::File::open(path).ok()?;
    let mut bytes = vec![0u8; len];
    file.read_exact(&mut bytes).ok()?;
    // Written while it was read: no fingerprint.
    if dedupe_shell::FileStamp::of(path)? != before {
        return None;
    }
    let hash = sha2::Sha256::digest(&bytes);
    let mut out = String::with_capacity(path.as_os_str().len().saturating_add(128));
    dedupe_shell::push_stamp_fields(&mut out, path, before);
    out.push('\n');
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut hex_buf = [0u8; 64];
    for (pair, &byte) in hex_buf.chunks_exact_mut(2).zip(hash.iter()) {
        if let [slot_hi, slot_lo] = pair {
            *slot_hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
            *slot_lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    if let Ok(hex) = std::str::from_utf8(&hex_buf) {
        out.push_str(hex);
    }
    Some((out, bytes))
}

/// One file a prefetch block attached: its absolute path, the lines shown (1-based, inclusive),
/// its line count, its git blob id and the characters it took in the prompt.
#[derive(Debug, Clone, PartialEq)]
pub struct Attached {
    pub path: PathBuf,
    pub ranges: Vec<(u64, u64)>,
    pub total_lines: u64,
    pub blob: String,
    pub chars: usize,
}

/// The files of a prompt block the hub's prefetch made (`_meta.acpmux.context` and `prefetch`,
/// marks a client cannot set: `prompt_context::strip_marks`). Empty for any other block.
pub fn attached(block: &Value) -> Vec<Attached> {
    let Some(acpmux) = block.get("_meta").and_then(|m| m.get("acpmux")) else {
        return Vec::new();
    };
    if acpmux.get("context").and_then(Value::as_bool) != Some(true)
        || acpmux.get("prefetch").and_then(Value::as_bool) != Some(true)
    {
        return Vec::new();
    }
    let Some(text) = block.get("text").and_then(Value::as_str) else { return Vec::new() };
    const OPEN: &str = "<file path=\"";
    const CLOSE: &str = "</file>\n";
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(at) = rest.find(OPEN) {
        let Some(after) = rest.get(at.saturating_add(OPEN.len())..) else { break };
        let Some(head_end) = after.find("\">\n") else { break };
        let Some(head) = after.get(..head_end) else { break };
        let Some(tail) = after.get(head_end..) else { break };
        let Some(end) = tail.find(CLOSE) else { break };
        let chars =
            OPEN.len().saturating_add(head_end).saturating_add(end).saturating_add(CLOSE.len());
        let next_at = head_end.saturating_add(end).saturating_add(CLOSE.len());
        rest = after.get(next_at..).unwrap_or("");
        // `PATH" lines="1-9,20-30" totalLines="40" blob="HEX`, read from the end: the path may
        // hold anything.
        let Some((h, blob)) = head.rsplit_once("\" blob=\"") else { continue };
        let Some((h, total)) = h.rsplit_once("\" totalLines=\"") else { continue };
        let Some((path, lines)) = h.rsplit_once("\" lines=\"") else { continue };
        let ranges: Option<Vec<(u64, u64)>> = lines
            .split(',')
            .map(|r| {
                let (a, b) = r.split_once('-')?;
                let (a, b) = (a.parse::<u64>().ok()?, b.parse::<u64>().ok()?);
                (a >= 1 && a <= b).then_some((a, b))
            })
            .collect();
        let (Some(ranges), Ok(total_lines)) = (ranges, total.parse::<u64>()) else { continue };
        let path = PathBuf::from(path);
        if !path.is_absolute() || ranges.is_empty() || blob.is_empty() {
            continue;
        }
        out.push(Attached { path, ranges, total_lines, blob: blob.to_owned(), chars });
    }
    out
}

/// The fingerprint of `a`'s file now, when it is still the blob the attachment showed.
pub fn attached_fingerprint(a: &Attached) -> Option<String> {
    let (fingerprint, bytes) = file_fingerprint_and_bytes(&a.path)?;
    (crate::runtime::runtime().blob_hash(&bytes) == a.blob).then_some(fingerprint)
}

/// The fingerprint's stat part, to check a call's inputs did not move while it ran.
fn stamp_part(call: &Call, fingerprint: &str) -> Option<String> {
    match call {
        Call::Read { path, .. } => {
            let now = dedupe_shell::stamp(path);
            fingerprint.strip_prefix(&now).is_some_and(|rest| rest.starts_with('\n')).then_some(now)
        }
        Call::Shell { inputs, .. } => {
            (dedupe_shell::fingerprint(inputs).as_deref() == Some(fingerprint)).then(String::new)
        }
        Call::Search { .. } => {
            (call.fingerprint().as_deref() == Some(fingerprint)).then(String::new)
        }
    }
}

struct Pending {
    agent: String,
    call: Call,
    fingerprint: String,
    at: u64,
    turn: u64,
    epoch: u64,
}

struct Seen {
    fingerprint: String,
    lines: (u64, u64),
    at: u64,
    turn: u64,
    chars: usize,
    stubbed: bool,
    /// Asked for again after its stub (counted once).
    regretted: bool,
    /// Entered from a prefetch attachment, not a Read.
    prefetched: bool,
}

#[derive(Default)]
struct State {
    /// Tool calls the callback saw, numbered from 1.
    calls: u64,
    turn: u64,
    /// Bumped by each reset: a result of a call made before it records nothing.
    epoch: u64,
    last_call: Option<Instant>,
    pending: HashMap<String, Pending>,
    reads: HashMap<(String, PathBuf), std::collections::VecDeque<Seen>>,
    shells: HashMap<(String, String, String), Seen>,
    /// Keyed (agent, cwd, input); kept across turns like a Read, as the fingerprint covers the
    /// whole tree.
    searches: HashMap<(String, String, String), Seen>,
    /// Spill files not yet read back; kept across resets (the file stays on disk).
    spill_paths: std::collections::HashSet<String>,
    counters: Counters,
}

impl State {
    fn forget(&mut self) {
        self.pending.clear();
        self.reads.clear();
        self.shells.clear();
        self.searches.clear();
        self.epoch = self.epoch.saturating_add(1);
    }
}

/// One Claude Code process's dedupe state.
#[derive(Default)]
pub struct Dedupe {
    state: std::sync::Mutex<State>,
}

impl Dedupe {
    /// The stub for tool call `use_id` by `agent` ("" for the main thread), or `None` to let it
    /// run (it is then remembered until its result comes).
    pub(super) fn decide(
        &self,
        use_id: &str,
        agent: &str,
        call: Call,
        fingerprint: String,
        now: Instant,
    ) -> Option<String> {
        let mut s = self.state.lock().ok()?;
        if s.last_call.is_some_and(|at| now.saturating_duration_since(at) > IDLE_RESET) {
            s.forget();
        }
        s.last_call = Some(now);
        s.calls = s.calls.saturating_add(1);
        let n = s.calls;
        let turn = s.turn;
        let found = match &call {
            Call::Read { path, lines } => s
                .reads
                .get_mut(&(agent.to_owned(), path.clone()))
                .and_then(|seen| {
                    seen.iter_mut().find(|r| {
                        !r.stubbed
                            && r.fingerprint == fingerprint
                            && r.lines.0 <= lines.0
                            && lines.1 <= r.lines.1
                    })
                })
                .map(|r| {
                    r.stubbed = true;
                    (n.saturating_sub(r.at), r.chars, r.prefetched)
                }),
            Call::Shell { cwd, command, .. } => s
                .shells
                .get_mut(&(agent.to_owned(), cwd.clone(), command.clone()))
                .filter(|r| !r.stubbed && r.turn == turn && r.fingerprint == fingerprint)
                .map(|r| {
                    r.stubbed = true;
                    (n.saturating_sub(r.at), r.chars, false)
                }),
            Call::Search { cwd, key, .. } => s
                .searches
                .get_mut(&(agent.to_owned(), cwd.clone(), key.clone()))
                .filter(|r| !r.stubbed && r.fingerprint == fingerprint)
                .map(|r| {
                    r.stubbed = true;
                    (n.saturating_sub(r.at), r.chars, false)
                }),
        };
        if let Some((ago, chars, prefetched)) = found {
            let stub = if prefetched { prefetch_stub() } else { stub(&call, ago) };
            if prefetched {
                s.counters.reads_stubbed_prefetched =
                    s.counters.reads_stubbed_prefetched.saturating_add(1);
            }
            let saved = (chars.saturating_sub(stub.len()) >> 2) as u64;
            match call {
                Call::Read { .. } => {
                    s.counters.reads_stubbed = s.counters.reads_stubbed.saturating_add(1)
                }
                Call::Shell { .. } => {
                    s.counters.calls_stubbed = s.counters.calls_stubbed.saturating_add(1)
                }
                Call::Search { .. } => {
                    s.counters.searches_stubbed = s.counters.searches_stubbed.saturating_add(1)
                }
            }
            s.counters.est_tokens_saved = s.counters.est_tokens_saved.saturating_add(saved);
            return Some(stub);
        }
        if regretted(&mut s, agent, &call, &fingerprint) {
            s.counters.stub_regrets = s.counters.stub_regrets.saturating_add(1);
        }
        if s.pending.len() >= MAX_PENDING {
            s.pending.clear();
        }
        let epoch = s.epoch;
        s.pending.insert(
            use_id.to_owned(),
            Pending { agent: agent.to_owned(), call, fingerprint, at: n, turn, epoch },
        );
        None
    }

    /// Tool call `use_id`'s result came: a clean one whose inputs did not move while it ran is
    /// what a later identical call is answered from.
    pub fn result(&self, use_id: &str, is_error: bool, text: &str) {
        let Some(p) = self.state.lock().ok().and_then(|mut s| s.pending.remove(use_id)) else {
            return;
        };
        if is_error || text.is_empty() || !full_answer(text) {
            return;
        }
        if stamp_part(&p.call, &p.fingerprint).is_none() {
            return;
        }
        let Ok(mut s) = self.state.lock() else { return };
        if s.epoch != p.epoch {
            return;
        }
        let total: usize = s
            .reads
            .values()
            .map(std::collections::VecDeque::len)
            .sum::<usize>()
            .saturating_add(s.shells.len())
            .saturating_add(s.searches.len());
        if total >= MAX_RECORDS {
            s.reads.clear();
            s.shells.clear();
            s.searches.clear();
        }
        let chars = text.chars().count();
        match p.call {
            Call::Read { path, lines } => {
                let seen = s.reads.entry((p.agent, path)).or_default();
                seen.retain(|r| r.fingerprint == p.fingerprint);
                if seen.len() >= MAX_READS_PER_FILE {
                    seen.pop_front();
                }
                seen.push_back(Seen {
                    fingerprint: p.fingerprint,
                    lines,
                    at: p.at,
                    turn: p.turn,
                    chars,
                    stubbed: false,
                    regretted: false,
                    prefetched: false,
                });
            }
            Call::Shell { cwd, command, .. } => {
                s.shells.insert(
                    (p.agent, cwd, command),
                    Seen {
                        fingerprint: p.fingerprint,
                        lines: (0, 0),
                        at: p.at,
                        turn: p.turn,
                        chars,
                        stubbed: false,
                        regretted: false,
                        prefetched: false,
                    },
                );
            }
            Call::Search { cwd, key, .. } => {
                s.searches.insert(
                    (p.agent, cwd, key),
                    Seen {
                        fingerprint: p.fingerprint,
                        lines: (0, 0),
                        at: p.at,
                        turn: p.turn,
                        chars,
                        stubbed: false,
                        regretted: false,
                        prefetched: false,
                    },
                );
            }
        }
    }

    /// The prompt going out carries `files`, the main thread's from now on: each with the
    /// fingerprint it was checked at ([`attached_fingerprint`]). A whole file covers any Read of
    /// it; windows cover the Reads inside one.
    pub fn seed_prefetch(&self, files: Vec<(Attached, String)>, now: Instant) {
        let Ok(mut s) = self.state.lock() else { return };
        if s.last_call.is_some_and(|at| now.saturating_duration_since(at) > IDLE_RESET) {
            s.forget();
        }
        // The idle clock runs from what entered the context last.
        s.last_call = Some(now);
        let total: usize = s
            .reads
            .values()
            .map(std::collections::VecDeque::len)
            .sum::<usize>()
            .saturating_add(s.shells.len())
            .saturating_add(s.searches.len());
        if total.saturating_add(files.len()) >= MAX_RECORDS {
            s.reads.clear();
            s.shells.clear();
            s.searches.clear();
        }
        let (at, turn) = (s.calls, s.turn);
        for (a, fingerprint) in files {
            let whole = a.ranges == [(1, a.total_lines)];
            let seen = s.reads.entry((String::new(), a.path)).or_default();
            seen.retain(|r| r.fingerprint == fingerprint);
            let spans: Vec<(u64, u64)> = if whole {
                vec![(1, u64::MAX)]
            } else {
                a.ranges.iter().map(|(x, y)| (*x, y.saturating_add(1))).collect()
            };
            let per = a.chars.checked_div(spans.len().max(1)).unwrap_or(0);
            for lines in spans {
                if seen.len() >= MAX_READS_PER_FILE {
                    seen.pop_front();
                }
                seen.push_back(Seen {
                    fingerprint: fingerprint.clone(),
                    lines,
                    at,
                    turn,
                    chars: per,
                    stubbed: false,
                    regretted: false,
                    prefetched: true,
                });
            }
        }
    }

    /// The context no longer holds what was read (a compaction, `/clear`).
    pub fn reset(&self) {
        if let Ok(mut s) = self.state.lock() {
            s.forget();
        }
    }

    /// A turn ended: its counts (taken), and shell results stop counting.
    pub fn turn_ended(&self) -> Counters {
        let Ok(mut s) = self.state.lock() else { return Counters::default() };
        s.turn = s.turn.saturating_add(1);
        s.shells.clear();
        std::mem::take(&mut s.counters)
    }
}

/// Whether a result's text is the call's whole answer: not Claude Code's own unchanged-file stub,
/// and not a view its token cap cut.
fn full_answer(text: &str) -> bool {
    const NOT: [&str; 4] = [
        "File unchanged since last read",
        "Wasted call",
        "<system-reminder>This file is already in your context",
        "[dedupe]",
    ];
    !NOT.iter().any(|p| text.starts_with(p)) && !text.contains("[Truncated: PARTIAL view")
}

/// What the model reads instead of a Read of lines acpmux attached to the prompt.
pub fn prefetch_stub() -> String {
    "[dedupe] unchanged since acpmux attached it to your prompt (<cmux-prefetch-context>, same \
     blob); those lines are still in your context. (Not read again. If that attachment is no \
     longer in your context, Read again and it runs.)"
        .to_owned()
}

/// What the model reads instead of the call's result.
pub(super) fn stub(call: &Call, ago: u64) -> String {
    let ago = match ago {
        1 => "1 call ago".to_owned(),
        n => format!("{n} calls ago"),
    };
    match call {
        Call::Read { .. } => format!(
            "[dedupe] unchanged since your Read {ago}; it is still in your context. (Not read \
             again. If that result is no longer in your context, Read again and it runs.)"
        ),
        Call::Shell { command, .. } => format!(
            "[dedupe] `{command}` ran {ago} with the same inputs (no file or ref it reads \
             changed), so its output is the same; it is still in your context. (Not run again. \
             Run it again and it runs.)"
        ),
        Call::Search { search, .. } => format!(
            "[dedupe] the same {} ran {ago} and no file or directory it searches changed since, \
             so its answer is the same; it is still in your context. (Not run again. If that \
             result is no longer in your context, call it again and it runs.)",
            search.tool.name()
        ),
    }
}

impl Translator {
    /// Claude Code fired the dedupe callback (`req`, its `hook_callback`).
    pub(super) async fn dedupe_hook(&self, rid: &str, req: &Value) {
        let output = self.dedupe_output(req).await;
        self.stdin_replies.lock().await.push(policy_gate::hook_reply(rid, output));
    }

    async fn dedupe_output(&self, req: &Value) -> Value {
        let pass = json!({});
        if !enabled() {
            return pass;
        }
        let input = req.get("input").cloned().unwrap_or(Value::Null);
        let agent = input.get("agent_id").and_then(Value::as_str).unwrap_or("").to_owned();
        self.dedupe.observe(&agent, &input);
        let Some(call) = Call::of(&input) else { return pass };
        let use_id = input
            .get("tool_use_id")
            .or_else(|| req.get("tool_use_id"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        if use_id.is_empty() {
            return pass;
        }
        let probe = call.clone();
        let work = tokio::task::spawn_blocking(move || probe.fingerprint());
        let Ok(Ok(Some(fingerprint))) = tokio::time::timeout(WORK_BOUND, work).await else {
            return pass;
        };
        match self.dedupe.decide(&use_id, &agent, call, fingerprint, Instant::now()) {
            Some(stub) => policy_gate::pre_tool("deny", &stub),
            None => pass,
        }
    }

    /// A tool result (`inbound.rs`): off the reading task, as its check stats files.
    pub(super) async fn dedupe_result(&self, use_id: &str, is_error: bool, text: &str) {
        if let Some(path) = spill_path(text).filter(|_| enabled()) {
            self.dedupe.spilled(path);
        }
        if use_id.is_empty() || !self.dedupe.has_pending(use_id) {
            return;
        }
        let dedupe = self.dedupe.clone();
        let (use_id, text) = (use_id.to_owned(), text.to_owned());
        let work = tokio::task::spawn_blocking(move || dedupe.result(&use_id, is_error, &text));
        let _ = tokio::time::timeout(WORK_BOUND, work).await;
    }
}

impl Translator {
    /// A prompt going out (`outbound.rs`): the files its prefetch block attached enter the
    /// table, those still at their blob. Off the writer, bounded; fails open.
    pub(super) async fn dedupe_prefetch(&self, blocks: &[Value]) {
        if !enabled() {
            return;
        }
        let files: Vec<Attached> = blocks.iter().flat_map(attached).collect();
        if files.is_empty() {
            return;
        }
        let dedupe = self.dedupe.clone();
        let work = tokio::task::spawn_blocking(move || {
            let checked: Vec<(Attached, String)> = files
                .into_iter()
                .filter_map(|a| attached_fingerprint(&a).map(|f| (a, f)))
                .collect();
            dedupe.seed_prefetch(checked, Instant::now());
        });
        let _ = tokio::time::timeout(WORK_BOUND, work).await;
    }
}

/// Whether `call` asks again for an answer it was stubbed for (marked, so each stub counts once).
fn regretted(s: &mut State, agent: &str, call: &Call, fingerprint: &str) -> bool {
    let fresh = |r: &&mut Seen| r.stubbed && !r.regretted && r.fingerprint == fingerprint;
    let hit = match call {
        Call::Read { path, lines } => {
            s.reads.get_mut(&(agent.to_owned(), path.clone())).and_then(|seen| {
                seen.iter_mut().find(|r| fresh(r) && r.lines.0 < lines.1 && lines.0 < r.lines.1)
            })
        }
        Call::Shell { cwd, command, .. } => {
            s.shells.get_mut(&(agent.to_owned(), cwd.clone(), command.clone())).filter(|r| fresh(r))
        }
        Call::Search { cwd, key, .. } => {
            s.searches.get_mut(&(agent.to_owned(), cwd.clone(), key.clone())).filter(|r| fresh(r))
        }
    };
    hit.map(|r| r.regretted = true).is_some()
}

/// Whether `text` names `path` as a whole path (not the start of a longer name).
fn names(text: &str, path: &str) -> bool {
    !path.is_empty()
        && text.match_indices(path).any(|(at, _)| {
            !text
                .get(at.saturating_add(path.len())..)
                .unwrap_or("")
                .chars()
                .next()
                .is_some_and(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '.' | '/'))
        })
}

/// The file a `<persisted-output>` result was saved to.
pub(super) fn spill_path(text: &str) -> Option<&str> {
    let rest = text.trim_start().strip_prefix("<persisted-output>")?;
    let (_, after) = rest.split_once("Full output saved to: ")?;
    let path = after.split_whitespace().next()?;
    Path::new(path).is_absolute().then_some(path)
}

const MAX_SPILLS: usize = 256;

impl Dedupe {
    /// A tool result Claude Code saved to `path`.
    pub(super) fn spilled(&self, path: &str) {
        let Ok(mut s) = self.state.lock() else { return };
        s.counters.spills = s.counters.spills.saturating_add(1);
        if s.spill_paths.len() >= MAX_SPILLS {
            s.spill_paths.clear();
        }
        s.spill_paths.insert(path.to_owned());
    }

    /// Any call the hook saw (`input`, its PreToolUse input), before it is decided: one that
    /// names a spill file reads it back, and a Bash command naming a file whose Read was stubbed
    /// asks past that stub.
    pub(super) fn observe(&self, agent: &str, input: &Value) {
        let Some(args) = input.get("tool_input").and_then(Value::as_object) else { return };
        let Ok(mut guard) = self.state.lock() else { return };
        let s = &mut *guard;
        let texts: Vec<&str> = args.values().filter_map(Value::as_str).collect();
        if let Some(p) = s.spill_paths.iter().find(|p| texts.iter().any(|t| names(t, p))).cloned() {
            s.spill_paths.remove(&p);
            s.counters.spill_read_backs = s.counters.spill_read_backs.saturating_add(1);
        }
        if input.get("tool_name").and_then(Value::as_str) != Some("Bash") {
            return;
        }
        let Some(command) = args.get("command").and_then(Value::as_str) else { return };
        for ((a, path), seen) in s.reads.iter_mut() {
            if a != agent {
                continue;
            }
            let Some(r) = seen.iter_mut().find(|r| r.stubbed && !r.regretted) else { continue };
            if path.to_str().is_some_and(|p| names(command, p)) {
                r.regretted = true;
                s.counters.stub_regrets = s.counters.stub_regrets.saturating_add(1);
            }
        }
    }

    pub(super) fn has_pending(&self, use_id: &str) -> bool {
        self.state.lock().is_ok_and(|s| s.pending.contains_key(use_id))
    }
}

/// A Codex shell call the dedupe may answer (`codex_dedupe.rs`): Codex's PreToolUse and
/// PostToolUse payloads carry Claude's `tool_name` / `tool_input` / `cwd` shape, so the same
/// read-only list (`dedupe_shell.rs`) and fingerprint decide it. Only `Bash` qualifies; Codex
/// has no `Read`.
pub struct CodexShell(Call);

impl CodexShell {
    /// The call in a Codex hook `input`, when it is a shell command the dedupe may stub.
    pub fn of(input: &Value) -> Option<Self> {
        match Call::of(input)? {
            call @ Call::Shell { .. } => Some(Self(call)),
            // Codex has neither `Read` nor `Grep` / `Glob`.
            Call::Read { .. } | Call::Search { .. } => None,
        }
    }

    /// The call's identity: its folder and its command.
    pub fn key(&self) -> String {
        match &self.0 {
            Call::Shell { cwd, command, .. } => format!("{cwd}\0{command}"),
            Call::Read { path, .. } => path.display().to_string(),
            Call::Search { cwd, key, .. } => format!("{cwd}\0{key}"),
        }
    }

    /// What its answer depends on, stamped now; `None` when it cannot be taken.
    pub fn fingerprint(&self) -> Option<String> {
        self.0.fingerprint()
    }

    /// What the model reads instead of running it again, `ago` calls after the earlier run.
    pub fn stub(&self, ago: u64) -> String {
        stub(&self.0, ago)
    }
}

/// Whether the feature is on now, for the Codex hook and its launch (`codex_dedupe.rs`).
pub fn enabled_now() -> bool {
    enabled()
}

fn json_dotted_value<'a>(doc: &'a Value, path: &str) -> Option<&'a Value> {
    let mut cur = doc;
    for part in path.split('.') {
        cur = cur.get(part)?;
    }
    Some(cur)
}

#[cfg(feature = "test-support")]
pub fn run_call(
    d: &Dedupe,
    id: &str,
    agent: &str,
    input: &Value,
    text: &str,
    now: Instant,
) -> Result<Option<String>, &'static str> {
    let c = Call::of(input).ok_or("a call dedupe knows")?;
    let fp = c.fingerprint().ok_or("a fingerprint")?;
    let stub = d.decide(id, agent, c, fp, now);
    if stub.is_none() {
        d.result(id, false, text);
    }
    Ok(stub)
}
