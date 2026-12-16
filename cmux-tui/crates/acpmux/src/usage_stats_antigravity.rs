//! Antigravity (`agy`) main + subagent transcript accounting for `usage_stats.rs`.
//!
//! `agy` writes each conversation's live steps as JSON lines to
//! `<antigravity_store>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`
//! (compressed in place to `transcript.jsonl.zst` once closed and over a day old).
//!
//! - Model calls (`"type": "PLANNER_RESPONSE"`) carry `step_index`, `created_at` (RFC3339),
//!   `model`, `input_tokens` (uncached fresh input), `cache_read_tokens`, optional
//!   `cache_write_tokens` / `cache_creation_tokens`, and `output_tokens`.
//! - Subagent spawns appear in `"type": "GENERIC"` (`source == "MODEL"`, `status == "DONE"`)
//!   lines containing `"Created the following subagent:"` followed by a JSON object carrying
//!   `conversationId`. Each child's `transcript.jsonl` lives beside the parent under the same
//!   `brain/` folder, and its tokens, calls, cache reads, and spend roll up into the parent
//!   chat's buckets while leaving the parent's `context_tokens` untouched (`main = false`).

use super::{
    Class, Counts, DAY_MS, Key, LIVE_QUIET_MS, Models, Prices, Source, Tail, Tokens, Tracker,
    contains, field, flag, later, modified_ms, quick_timestamp, read_new,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};

/// Hard cap on tracked Antigravity subagent transcripts per parent chat.
const MAX_SUBAGENTS: usize = 1024;
/// Marker `agy` emits on a completed `invoke_subagent` `GENERIC` tool-result line.
const SPAWN_MARKER: &str = "Created the following subagent:";
/// Antigravity model effort suffixes stripped only when the full id misses the catalog.
const EFFORT_SUFFIXES: [&str; 8] =
    ["-low", "-medium", "-high", "-xhigh", "-extra", "-max", "-minimal", "-none"];

/// Builds [`Models`] from `catalog`, prioritizing first-party `anthropic/`, `openai/`, and
/// `google/` entries ahead of resellers.
pub(super) fn models_from_catalog(catalog: &crate::catalog::Catalog) -> Models {
    let mut models = Models::default();
    let resold = |key: &&String| {
        !(key.starts_with("anthropic/") || key.starts_with("openai/") || key.starts_with("google/"))
    };
    let mut keys: Vec<&String> = catalog.models.keys().collect();
    keys.sort_by_key(resold);
    for key in keys {
        let Some(info) = catalog.models.get(key.as_str()) else { continue };
        let Some((_, id)) = key.split_once('/') else { continue };
        let prices = info.cost.as_ref().and_then(|c| {
            Some(Prices {
                input: c.input?,
                output: c.output?,
                cache_read: c.cache_read.or(c.input)?,
                cache_write: c.cache_write.or(c.input)?,
            })
        });
        models.add(id, prices, info.context_window);
    }
    models
}

/// If a cut-off trailing partial line `rest` holds a counted record kind, returns the timestamp
/// at which coverage is lost (`quick_timestamp` / `quick_created_at`, else `written`).
pub(super) fn settled_lost_at(rest: &[u8], written: u64) -> Option<u64> {
    const COUNTED: [&[u8]; 5] =
        [b"assistant", b"compact", b"token_count", b"spawn_agent", b"PLANNER_RESPONSE"];
    COUNTED
        .iter()
        .any(|kind| contains(rest, kind))
        .then(|| quick_timestamp(rest).or_else(|| quick_created_at(rest)).unwrap_or(written))
}

/// Looks up `model` in `models` (the catalog map keyed by lowercase bare model id):
/// exact match after dropping `[...]` tags (`claude-opus-5-5[1m]`), else dropping a
/// `provider/` prefix (`google/gemini-4-neon`), else dropping an Antigravity effort suffix
/// (`gemini-4-neon-high` -> `gemini-4-neon`).
pub(super) fn model_lookup<'a>(
    models: &'a HashMap<String, (Option<Prices>, Option<u64>)>,
    model: &str,
) -> Option<&'a (Option<Prices>, Option<u64>)> {
    let id = model.split('[').next().unwrap_or(model).trim().to_ascii_lowercase();
    if let Some(entry) = models.get(&id) {
        return Some(entry);
    }
    let bare = id.rsplit_once('/').map_or(id.as_str(), |(_, b)| b);
    if bare != id
        && let Some(entry) = models.get(bare)
    {
        return Some(entry);
    }
    for suffix in EFFORT_SUFFIXES {
        if let Some(stripped) = bare.strip_suffix(suffix)
            && !stripped.is_empty()
            && let Some(entry) = models.get(stripped)
        {
            return Some(entry);
        }
    }
    None
}

/// Locates an Antigravity chat's main transcript (`transcript.jsonl` or `transcript.jsonl.zst`)
/// under its resolved Gemini/Antigravity store (`--gemini-dir`/`--app-data-dir`, `GEMINI_HOME`,
/// isolated `HOME`, else `~/.gemini`).
pub(super) fn locate(source: &Source, ext: &str) -> Option<PathBuf> {
    let sid = source.agent_session_id.as_str();
    if !is_plain_id(sid) {
        return None;
    }
    let file_name = format!("transcript{ext}");
    for store in candidate_stores(source) {
        let path =
            store.join("brain").join(sid).join(".system_generated").join("logs").join(&file_name);
        if path.is_file() {
            return Some(path);
        }
    }
    None
}

/// Ordered, deduplicated Antigravity store directories for `source`.
fn candidate_stores(source: &Source) -> Vec<PathBuf> {
    let argv = source.argv.as_deref().unwrap_or(&[]);
    let cli_gemini = flag(argv, "--gemini-dir").or_else(|| flag(argv, "--gemini_dir"));
    let cli_app_data = flag(argv, "--app-data-dir").or_else(|| flag(argv, "--app_data_dir"));

    let env_home = source
        .env
        .get("HOME")
        .filter(|v| !v.is_empty() && !v.contains('$'))
        .map(PathBuf::from)
        .filter(|p| p.is_absolute());
    let home_dir = env_home.clone().or_else(dirs::home_dir);

    let gemini_dir = if let Some(dir) = cli_gemini.filter(|v| !v.is_empty()) {
        let p = PathBuf::from(&dir);
        if p.is_absolute() { Some(p) } else { home_dir.as_ref().map(|h| h.join(p)) }
    } else if let Some(dir) =
        source.env.get("GEMINI_HOME").filter(|v| !v.is_empty() && !v.contains('$'))
    {
        Some(PathBuf::from(dir))
    } else if let Some(h) = env_home {
        Some(h.join(".gemini"))
    } else if let Some(dir) = std::env::var("GEMINI_HOME").ok().filter(|v| !v.is_empty()) {
        Some(PathBuf::from(dir))
    } else {
        dirs::home_dir().map(|h| h.join(".gemini"))
    };

    let Some(gemini_dir) = gemini_dir else {
        return Vec::new();
    };

    let app_data =
        cli_app_data.filter(|v| !v.is_empty()).unwrap_or_else(|| "antigravity-cli".to_owned());
    let primary = {
        let p = PathBuf::from(&app_data);
        if p.is_absolute() { p } else { gemini_dir.join(p) }
    };

    let mut stores = Vec::with_capacity(3);
    push_unique(&mut stores, primary);
    push_unique(&mut stores, gemini_dir.join("antigravity"));
    push_unique(&mut stores, gemini_dir);
    stores
}

fn push_unique(list: &mut Vec<PathBuf>, path: PathBuf) {
    if !list.contains(&path) {
        list.push(path);
    }
}

/// Fast zero-parse scan for `"created_at":"..."` near the front of an Antigravity JSONL record.
pub(super) fn quick_created_at(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b"\"created_at\":\"";
    let start = memchr::memmem::find(line, KEY)?;
    let rest = line.get(start..)?.strip_prefix(KEY)?;
    let len = memchr::memchr(b'"', rest)?;
    crate::clock_text::rfc3339_ms(std::str::from_utf8(rest.get(..len)?).ok()?)
}

/// Fast zero-parse scan for `"step_index":N` near the front of an Antigravity JSONL record.
fn quick_step_index(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b"\"step_index\":";
    let start = memchr::memmem::find(line, KEY)?;
    let rest = line.get(start..)?.strip_prefix(KEY)?;
    let trimmed = rest
        .iter()
        .position(|b| !b.is_ascii_whitespace())
        .and_then(|i| rest.get(i..))
        .unwrap_or(&[]);
    let digits = trimmed.iter().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 {
        return None;
    }
    std::str::from_utf8(trimmed.get(..digits)?).ok()?.parse::<u64>().ok()
}

fn created_at_ms(record: &Value) -> Option<u64> {
    record
        .get("created_at")
        .or_else(|| record.get("timestamp"))
        .and_then(Value::as_str)
        .and_then(crate::clock_text::rfc3339_ms)
}

/// Classifies one Antigravity `transcript.jsonl` record for usage accounting.
pub(super) fn classify_line(line: &[u8], main: bool, tail: &Tail) -> Class {
    let Ok(record) = serde_json::from_slice::<Value>(line) else {
        return Class::Lost { at: quick_created_at(line), key: Key::None };
    };
    if field(&record, "type").as_str() != Some("PLANNER_RESPONSE") {
        return Class::Uncountable;
    }
    let at = created_at_ms(&record);
    let status = field(&record, "status").as_str().unwrap_or("");
    let model = field(&record, "model").as_str().map(str::trim).unwrap_or("");
    let n = |k: &str| record.get(k).and_then(Value::as_u64);
    let input = n("input_tokens");
    let output = n("output_tokens");
    let cache_read = n("cache_read_tokens");
    let cache_write = n("cache_write_tokens").or_else(|| n("cache_creation_tokens"));

    if model.starts_with('<') {
        return Class::Uncountable;
    }
    let no_usage =
        input.is_none() && output.is_none() && cache_read.is_none() && cache_write.is_none();
    if no_usage
        && (model.is_empty()
            || matches!(
                status,
                "RUNNING" | "PENDING" | "ERROR" | "FAILED" | "CANCELLED" | "CANCELED"
            ))
    {
        return Class::Uncountable;
    }

    let key = n("step_index").map_or(Key::None, |idx| Key::Message(format!("step:{idx}")));
    if let Key::Message(id) = &key
        && tail.recent.iter().any(|seen| seen == id)
    {
        return Class::Duplicate;
    }
    let (Some(input), Some(output)) = (input, output) else {
        return Class::Lost { at, key };
    };
    let read = cache_read.unwrap_or(0);
    let write = cache_write.unwrap_or(0);
    let counts = Counts::Tokens(Tokens {
        model: (!model.is_empty()).then(|| model.to_owned()),
        input,
        output,
        cache_read: read,
        cache_write: write,
        cache_write_1h: 0,
        total: input.saturating_add(output).saturating_add(read).saturating_add(write),
        context: main.then_some(input.saturating_add(read).saturating_add(write)),
        window: None,
        key,
    });
    match at {
        Some(at) => Class::Counted { at, counts },
        None => Class::Lost { at: None, key: counts.key() },
    }
}

/// Extracts `(child_conversation_id, spawn_timestamp_ms)` from an Antigravity `invoke_subagent`
/// completion `GENERIC` line (`source == "MODEL"`, `status == "DONE"`, containing
/// `"Created the following subagent:"`).
pub(super) fn extract_spawned_child(line: &[u8]) -> Option<(String, Option<u64>)> {
    if !contains(line, SPAWN_MARKER.as_bytes()) {
        return None;
    }
    let record = serde_json::from_slice::<Value>(line).ok()?;
    if field(&record, "type").as_str() != Some("GENERIC")
        || field(&record, "status").as_str() != Some("DONE")
        || field(&record, "source").as_str() != Some("MODEL")
    {
        return None;
    }
    let content = field(&record, "content").as_str()?;
    let (_, after) = content.split_once(SPAWN_MARKER)?;
    let brace = after.find('{')?;
    let slice = after.get(brace..)?;
    let mut de = serde_json::Deserializer::from_str(slice).into_iter::<Value>();
    let obj = de.next()?.ok()?;
    let cid = obj
        .get("conversationId")
        .or_else(|| obj.get("conversation_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| is_plain_id(id))?;
    Some((cid.to_owned(), created_at_ms(&record)))
}

/// Returns `Some(true)` when a child line indicates a terminal step, `Some(false)` when it
/// indicates ongoing/resumed work, or `None` for unrecognized lines.
fn line_terminal_hint(line: &[u8]) -> Option<bool> {
    if contains(line, b"\"SYSTEM_MESSAGE\"") || contains(line, b"\"USER_INPUT\"") {
        return Some(false);
    }
    if contains(line, b"\"GENERIC\"") {
        return Some(false);
    }
    if !contains(line, b"\"PLANNER_RESPONSE\"") {
        return None;
    }
    let record = serde_json::from_slice::<Value>(line).ok()?;
    if field(&record, "type").as_str() != Some("PLANNER_RESPONSE") {
        return None;
    }
    let status = field(&record, "status").as_str().unwrap_or("");
    if matches!(status, "ERROR" | "FAILED" | "CANCELLED" | "CANCELED") {
        return Some(true);
    }
    let has_tools =
        record.get("tool_calls").and_then(Value::as_array).is_some_and(|calls| !calls.is_empty());
    Some(status == "DONE" && !has_tools)
}

/// Derives `<store>/brain` from `<store>/brain/<sid>/.system_generated/logs/transcript.jsonl`.
fn brain_dir_from_transcript(main: &Path) -> Option<PathBuf> {
    let logs = main.parent()?;
    let sys = logs.parent()?;
    let conv = sys.parent()?;
    let brain = conv.parent()?;
    (brain.file_name().and_then(|n| n.to_str()) == Some("brain")).then(|| brain.to_path_buf())
}

fn child_transcript_path(brain_dir: &Path, cid: &str) -> PathBuf {
    brain_dir.join(cid).join(".system_generated").join("logs").join("transcript.jsonl")
}

fn is_plain_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Catches an Antigravity `PLANNER_RESPONSE` whose type string was JSON-escaped (`\u...`),
/// making the day unknown rather than silently undercounting.
fn escaped_antigravity_kind(line: &[u8], tail: &mut Tail, now: u64) {
    let at = quick_created_at(line);
    if !contains(line, b"\\u") || at.is_some_and(|at| at.saturating_add(DAY_MS) <= now) {
        return;
    }
    let Ok(record) = serde_json::from_slice::<Value>(line) else { return };
    if field(&record, "type").as_str() == Some("PLANNER_RESPONSE") {
        tail.lose(created_at_ms(&record).unwrap_or(now));
    }
}

impl Tracker {
    /// Incremental refresh for an Antigravity chat's main transcript and all discovered child
    /// subagent transcripts.
    pub(super) fn refresh_antigravity(
        &mut self,
        tail: &mut Tail,
        source: &Source,
        limits: (u64, u64),
        now: u64,
        models: &Models,
    ) {
        let mut discovered: Vec<(String, Option<u64>)> = Vec::new();
        let read = read_new(tail, limits, now, |line, tail| {
            if let Some((cid, spawn_at)) = extract_spawned_child(line)
                && cid != source.agent_session_id
            {
                discovered.push((cid, spawn_at));
            }
            self.antigravity_line(line, tail, now, true, models);
        });
        if let Some(line) = self.old_context.take() {
            let class = classify_line(&line, true, &Tail::default());
            self.take(class, tail, now, models);
        }
        self.covered_since = tail.covered_since().filter(|_| read);
        let subagents = self.antigravity_subagents(
            &tail.path,
            &source.agent_session_id,
            discovered,
            limits,
            now,
            models,
        );
        self.covered_since = later(self.covered_since, subagents);
    }

    fn antigravity_line(
        &mut self,
        line: &[u8],
        tail: &mut Tail,
        now: u64,
        main: bool,
        models: &Models,
    ) {
        if !contains(line, b"\"PLANNER_RESPONSE\"") {
            return escaped_antigravity_kind(line, tail, now);
        }
        if let Some(at) = quick_created_at(line).filter(|at| at.saturating_add(DAY_MS) <= now) {
            let reply = contains(line, b"\"type\":\"PLANNER_RESPONSE\"")
                && contains(line, b"\"input_tokens\"")
                && !contains(line, b"\"model\":\"<");
            if reply && let Some(idx) = quick_step_index(line) {
                tail.remember(&Key::Message(format!("step:{idx}")));
            }
            if main && reply && at >= self.context_at {
                self.old_context = Some(line.to_vec());
            }
            return;
        }
        let class = classify_line(line, main, tail);
        self.take(class, tail, now, models);
    }

    /// Reads newly discovered and already-tracked Antigravity child subagent transcripts under the
    /// same `brain/` folder as `main`, rolling their spend, calls, and spawns into this tracker.
    fn antigravity_subagents(
        &mut self,
        main: &Path,
        parent_sid: &str,
        discovered: Vec<(String, Option<u64>)>,
        limits: (u64, u64),
        now: u64,
        models: &Models,
    ) -> Option<u64> {
        let Some(brain_dir) = brain_dir_from_transcript(main) else {
            return Some(0);
        };
        let mut queue: VecDeque<(PathBuf, Option<u64>)> = VecDeque::new();
        let mut seen: HashSet<PathBuf> = HashSet::new();
        for (cid, spawn_at) in discovered {
            if cid == parent_sid || !is_plain_id(&cid) {
                continue;
            }
            let path = child_transcript_path(&brain_dir, &cid);
            if seen.insert(path.clone()) {
                queue.push_back((path, spawn_at));
            }
        }
        let existing: Vec<PathBuf> =
            self.subagents.iter().filter(|(_, a)| !a.done).map(|(p, _)| p.clone()).collect();
        for path in existing {
            if seen.insert(path.clone()) {
                queue.push_back((path, None));
            }
        }

        let mut covered = Some(0);
        while let Some((path, spawn_at)) = queue.pop_front() {
            let existed = self.subagents.contains_key(&path);
            if !existed && self.subagents.len() >= MAX_SUBAGENTS {
                continue;
            }
            let mut agent = self.subagents.remove(&path).unwrap_or_default();
            if agent.done {
                agent.tail.forget_ids();
                self.subagents.insert(path, agent);
                continue;
            }
            if agent.tail.path.as_os_str().is_empty() {
                agent.tail.path = path.clone();
            }
            if !path.is_file() {
                let archived = path.with_extension("jsonl.zst");
                let archived_old = archived.is_file()
                    && modified_ms(&archived).is_some_and(|m| m.saturating_add(DAY_MS) <= now);
                if !agent.spawned
                    && let Some(at) = spawn_at.filter(|&at| at > 0)
                {
                    agent.spawned = true;
                    if let Some(b) = self.bucket(at, now) {
                        b.spawns = b.spawns.saturating_add(1);
                    }
                }
                if archived_old || spawn_at.is_some_and(|at| at.saturating_add(DAY_MS) <= now) {
                    agent.done = true;
                    agent.live = false;
                    agent.tail.forget_ids();
                } else {
                    agent.live = spawn_at.is_some_and(|at| at.saturating_add(LIVE_QUIET_MS) > now);
                }
                self.subagents.insert(path, agent);
                continue;
            }

            let modified = modified_ms(&path).unwrap_or(0);
            if agent.tail.offset == 0 && modified.saturating_add(DAY_MS) <= now {
                if !agent.spawned
                    && let Some(at) = spawn_at.or(Some(modified)).filter(|&at| at > 0)
                {
                    agent.spawned = true;
                    if let Some(b) = self.bucket(at, now) {
                        b.spawns = b.spawns.saturating_add(1);
                    }
                }
                agent.done = true;
                agent.live = false;
                self.subagents.insert(path, agent);
                continue;
            }

            let mut tail = std::mem::take(&mut agent.tail);
            let mut first_ts = None;
            let mut nested_spawns: Vec<(String, Option<u64>)> = Vec::new();
            let mut last_terminal: Option<bool> = None;
            let read = read_new(&mut tail, limits, now, |line, tail| {
                if first_ts.is_none() && !agent.spawned {
                    first_ts = quick_created_at(line).or_else(|| {
                        serde_json::from_slice::<Value>(line).ok().and_then(|r| created_at_ms(&r))
                    });
                }
                if let Some((cid, ts)) = extract_spawned_child(line)
                    && cid != parent_sid
                {
                    nested_spawns.push((cid, ts));
                }
                if let Some(term) = line_terminal_hint(line) {
                    last_terminal = Some(term);
                }
                self.antigravity_line(line, tail, now, false, models);
            });
            if !agent.spawned
                && let Some(at) = spawn_at.or(first_ts).or(Some(modified)).filter(|&at| at > 0)
            {
                agent.spawned = true;
                if let Some(b) = self.bucket(at, now) {
                    b.spawns = b.spawns.saturating_add(1);
                }
            }
            for (cid, ts) in nested_spawns {
                if is_plain_id(&cid) {
                    let child_path = child_transcript_path(&brain_dir, &cid);
                    if child_path != path && seen.insert(child_path.clone()) {
                        queue.push_back((child_path, ts));
                    }
                }
            }
            covered = later(covered, tail.covered_since().filter(|_| read));
            agent.tail = tail;
            agent.live = last_terminal.map_or(agent.live, |term| !term)
                && modified.saturating_add(LIVE_QUIET_MS) > now;
            agent.done = read && modified.saturating_add(DAY_MS) <= now;
            if agent.done {
                agent.tail.forget_ids();
            }
            self.subagents.insert(path, agent);
        }
        covered
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "usage_stats_antigravity_tests.rs"]
mod tests;
