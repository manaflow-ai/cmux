//! Antigravity (`agy`) main + subagent transcript accounting for `usage_stats.rs`.
//!
//! `agy` writes each conversation's steps to
//! `<store>/brain/<conversationId>/.system_generated/logs/transcript.jsonl` (or `.jsonl.zst`).
//! `PLANNER_RESPONSE` lines carry tokens and model; completed `MODEL` `GENERIC` lines carrying
//! `"Created the following subagent:"` name child `conversationId`s under the same `brain/` dir.

use super::{
    Class, Counts, DAY_MS, Key, LIVE_QUIET_MS, Models, Prices, Source, Subagent, Tail, Tokens,
    Tracker, contains, field, flag, later, modified_ms, quick_timestamp, read_new, timestamp,
};
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};

const MAX_SUBAGENTS: usize = 1024;
const SPAWN_MARKER: &str = "Created the following subagent:";
const EFFORT_SUFFIXES: [&str; 8] =
    ["-low", "-medium", "-high", "-xhigh", "-extra", "-max", "-minimal", "-none"];

/// Builds [`Models`] from `catalog`, prioritizing first-party `anthropic/`, `openai/`, `google/`.
pub(super) fn models_from_catalog(catalog: &crate::catalog::Catalog) -> Models {
    let mut models = Models::default();
    let resold = |k: &&String| {
        !(k.starts_with("anthropic/") || k.starts_with("openai/") || k.starts_with("google/"))
    };
    let mut keys: Vec<&String> = catalog.models.keys().collect();
    keys.sort_by_key_erased(resold);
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

/// Timestamp at which coverage is lost if a cut-off partial trailing line holds a counted record.
pub(super) fn settled_lost_at(rest: &[u8], written: u64) -> Option<u64> {
    const COUNTED: [&[u8]; 5] =
        [b"assistant", b"compact", b"token_count", b"spawn_agent", b"PLANNER_RESPONSE"];
    COUNTED
        .iter()
        .any(|kind| contains(rest, kind))
        .then(|| quick_timestamp(rest).or_else(|| quick_created_at(rest)).unwrap_or(written))
}

/// Looks up `model` in `models`: exact match after `[...]` tag, else bare id after `provider/`,
/// else stripping an Antigravity effort suffix (`gemini-4-neon-high` -> `gemini-4-neon`).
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
    EFFORT_SUFFIXES.iter().find_map(|suffix| {
        bare.strip_suffix(suffix).filter(|s| !s.is_empty()).and_then(|s| models.get(s))
    })
}

/// Locates `<store>/brain/<sid>/.system_generated/logs/transcript{ext}` for an Antigravity chat.
pub(super) fn locate(source: &Source, ext: &str) -> Option<PathBuf> {
    let sid = source.agent_session_id.as_str();
    if !is_plain_id(sid) {
        return None;
    }
    let file_name = format!("transcript{ext}");
    candidate_stores(source).into_iter().find_map(|store| {
        let p = store.join("brain").join(sid).join(".system_generated/logs").join(&file_name);
        p.is_file().then_some(p)
    })
}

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
    let Some(gemini_dir) = gemini_dir else { return Vec::new() };
    let app_data =
        cli_app_data.filter(|v| !v.is_empty()).unwrap_or_else(|| "antigravity-cli".into());
    let p = PathBuf::from(&app_data);
    let primary = if p.is_absolute() { p } else { gemini_dir.join(p) };
    let mut stores = Vec::with_capacity(3);
    for cand in [primary, gemini_dir.join("antigravity"), gemini_dir] {
        if !stores.contains(&cand) {
            stores.push(cand);
        }
    }
    stores
}

/// Fast zero-parse scan for `"created_at":"..."` near the front of an Antigravity JSONL record.
pub(super) fn quick_created_at(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b"\"created_at\":\"";
    let rest = line.get(memchr::memmem::find(line, KEY)?..)?.strip_prefix(KEY)?;
    let len = memchr::memchr(b'"', rest)?;
    crate::clock_text::rfc3339_ms(std::str::from_utf8(rest.get(..len)?).ok()?)
}

fn quick_step_index(line: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b"\"step_index\":";
    let rest = line.get(memchr::memmem::find(line, KEY)?..)?.strip_prefix(KEY)?;
    let pos = rest.iter().position(|b| !b.is_ascii_whitespace())?;
    let trimmed = rest.get(pos..)?;
    let digits = trimmed.iter().take_while(|b| b.is_ascii_digit()).count();
    (digits > 0).then(|| std::str::from_utf8(trimmed.get(..digits)?).ok()?.parse::<u64>().ok())?
}

/// Classifies one Antigravity `transcript.jsonl` record for usage accounting.
pub(super) fn classify_line(line: &[u8], main: bool, tail: &Tail) -> Class {
    let Ok(record) = serde_json::from_slice::<Value>(line) else {
        return Class::Lost { at: quick_created_at(line), key: Key::None };
    };
    if field(&record, "type").as_str() != Some("PLANNER_RESPONSE") {
        return Class::Uncountable;
    }
    let at = timestamp(&record);
    let status = field(&record, "status").as_str().unwrap_or("");
    let model = field(&record, "model").as_str().map(str::trim).unwrap_or("");
    let n = |k: &str| record.get(k).and_then(Value::as_u64);
    let (input, output) = (n("input_tokens"), n("output_tokens"));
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
    let (read, write) = (cache_read.unwrap_or(0), cache_write.unwrap_or(0));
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

/// Extracts `(child_conversation_id, spawn_timestamp_ms)` from a completed `MODEL` `GENERIC`
/// `invoke_subagent` tool-result line.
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
    let (_, after) = field(&record, "content").as_str()?.split_once(SPAWN_MARKER)?;
    let slice = after.get(after.find('{')?..)?;
    let obj = serde_json::Deserializer::from_str(slice).into_iter::<Value>().next()?.ok()?;
    let cid = obj
        .get("conversationId")
        .or_else(|| obj.get("conversation_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| is_plain_id(id))?;
    Some((cid.to_owned(), timestamp(&record)))
}

fn line_terminal_hint(line: &[u8]) -> Option<bool> {
    if contains(line, b"\"SYSTEM_MESSAGE\"")
        || contains(line, b"\"USER_INPUT\"")
        || contains(line, b"\"GENERIC\"")
    {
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
        record.get("tool_calls").and_then(Value::as_array).is_some_and(|c| !c.is_empty());
    Some(status == "DONE" && !has_tools)
}

fn brain_dir_from_transcript(main: &Path) -> Option<PathBuf> {
    let brain = main.parent()?.parent()?.parent()?.parent()?;
    (brain.file_name().and_then(|n| n.to_str()) == Some("brain")).then(|| brain.to_path_buf())
}

fn child_transcript_path(brain_dir: &Path, cid: &str) -> PathBuf {
    brain_dir.join(cid).join(".system_generated/logs/transcript.jsonl")
}

fn is_plain_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn escaped_antigravity_kind(line: &[u8], tail: &mut Tail, now: u64) {
    let at = quick_created_at(line);
    if !contains(line, b"\\u") || at.is_some_and(|at| at.saturating_add(DAY_MS) <= now) {
        return;
    }
    if let Ok(record) = serde_json::from_slice::<Value>(line)
        && field(&record, "type").as_str() == Some("PLANNER_RESPONSE")
    {
        tail.lose(timestamp(&record).unwrap_or(now));
    }
}

impl Tracker {
    /// Incremental refresh for an Antigravity chat's main transcript and discovered child subagents.
    pub(super) fn refresh_antigravity(
        &mut self,
        tail: &mut Tail,
        source: &Source,
        limits: (u64, u64),
        now: u64,
        models: &Models,
    ) {
        let mut discovered = Vec::new();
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

    fn note_subagent_spawn(&mut self, agent: &mut Subagent, at: Option<u64>, now: u64) {
        if !agent.spawned
            && let Some(at) = at.filter(|&at| at > 0)
        {
            agent.spawned = true;
            if let Some(b) = self.bucket(at, now) {
                b.spawns = b.spawns.saturating_add(1);
            }
        }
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

    fn antigravity_subagents(
        &mut self,
        main: &Path,
        parent_sid: &str,
        discovered: Vec<(String, Option<u64>)>,
        limits: (u64, u64),
        now: u64,
        models: &Models,
    ) -> Option<u64> {
        let Some(brain_dir) = brain_dir_from_transcript(main) else { return Some(0) };
        let mut queue: VecDeque<(PathBuf, Option<u64>)> = VecDeque::new();
        let mut seen: HashSet<PathBuf> = HashSet::new();
        for (cid, spawn_at) in discovered {
            if cid != parent_sid && is_plain_id(&cid) {
                let path = child_transcript_path(&brain_dir, &cid);
                if seen.insert(path.clone()) {
                    queue.push_back((path, spawn_at));
                }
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
            if !self.subagents.contains_key(&path) && self.subagents.len() >= MAX_SUBAGENTS {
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
                self.note_subagent_spawn(&mut agent, spawn_at, now);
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
                self.note_subagent_spawn(&mut agent, spawn_at.or(Some(modified)), now);
                agent.done = true;
                agent.live = false;
                self.subagents.insert(path, agent);
                continue;
            }
            let mut tail = std::mem::take(&mut agent.tail);
            let (mut first_ts, mut nested_spawns, mut last_terminal) = (None, Vec::new(), None);
            let read = read_new(&mut tail, limits, now, |line, tail| {
                if first_ts.is_none() && !agent.spawned {
                    first_ts = quick_created_at(line).or_else(|| {
                        serde_json::from_slice::<Value>(line).ok().and_then(|r| timestamp(&r))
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
            self.note_subagent_spawn(&mut agent, spawn_at.or(first_ts).or(Some(modified)), now);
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
