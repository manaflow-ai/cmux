//! Crash-safe durable storage and in-memory full-text search index for agent sessions & transcripts.
//!
//! Layout under `<state_dir>/agents/`:
//! - `sessions.snapshot.json`: atomic compacted map of all `AgentSessionRecord`s.
//! - `sessions.journal.ndjson`: fsynced append-only WAL of session metadata mutations.
//! - `transcripts/<session_id>.ndjson`: fsynced append-only per-session `TranscriptEntry` stream.

use crate::adapter::{AgentEvent, AgentStartSpec, McpServerSpec, TranscriptEntry};
use cmuxd_proto::{AgentKind, AgentSessionId};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Write};
use std::path::{Path, PathBuf};

const SESSION_COMPACT_THRESHOLD: usize = 128;

/// Persisted metadata for an agent chat session (survives daemon restarts).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSessionRecord {
    pub session_id: AgentSessionId,
    pub kind: AgentKind,
    pub title: String,
    pub cwd: String,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
    #[serde(default)]
    pub external_session_id: Option<String>,
    #[serde(default)]
    pub workspace_id: Option<String>,
    #[serde(default)]
    pub mcp_servers: Vec<McpServerSpec>,
    #[serde(default)]
    pub sandbox_enabled: bool,
    #[serde(default)]
    pub archived: bool,
    pub created_at_ms: u64,
    pub updated_at_ms: u64,
    #[serde(default)]
    pub total_cost_usd: f64,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub last_preview: String,
    #[serde(default)]
    pub transcript_head_seq: u64,
}

impl AgentSessionRecord {
    pub fn from_spec(spec: &AgentStartSpec, now_ms: u64) -> Self {
        Self {
            session_id: spec.session_id.clone(),
            kind: spec.kind,
            title: spec.title.clone(),
            cwd: spec.cwd.clone(),
            command: spec.command.clone(),
            args: spec.args.clone(),
            model: spec.model.clone(),
            effort: spec.effort.clone(),
            permission_mode: spec.permission_mode.clone(),
            external_session_id: spec.external_session_id.clone(),
            workspace_id: spec.workspace_id.clone(),
            mcp_servers: spec.mcp_servers.clone(),
            sandbox_enabled: spec.sandbox_enabled,
            archived: false,
            created_at_ms: now_ms,
            updated_at_ms: now_ms,
            total_cost_usd: 0.0,
            input_tokens: 0,
            output_tokens: 0,
            last_preview: String::new(),
            transcript_head_seq: 0,
        }
    }

    pub fn to_start_spec(&self) -> AgentStartSpec {
        AgentStartSpec {
            session_id: self.session_id.clone(),
            kind: self.kind,
            title: self.title.clone(),
            cwd: self.cwd.clone(),
            command: self.command.clone(),
            args: self.args.clone(),
            env: Vec::new(),
            model: self.model.clone(),
            effort: self.effort.clone(),
            permission_mode: self.permission_mode.clone(),
            external_session_id: self.external_session_id.clone(),
            workspace_id: self.workspace_id.clone(),
            mcp_servers: self.mcp_servers.clone(),
            sandbox_enabled: self.sandbox_enabled,
        }
    }
}

/// Ranked full-text search hit across persisted chat titles, cwds, and transcripts.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatSearchHit {
    pub session_id: AgentSessionId,
    pub title: String,
    pub cwd: String,
    pub kind: AgentKind,
    pub updated_at_ms: u64,
    pub snippet: String,
    pub score: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum SessionWalOp {
    Upsert { record: Box<AgentSessionRecord> },
    Delete { session_id: AgentSessionId },
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct SessionsSnapshot {
    sessions: BTreeMap<AgentSessionId, AgentSessionRecord>,
}

/// Durable storage + live search index backing `AgentEngine`.
pub struct AgentStore {
    root: Option<PathBuf>,
    sessions: BTreeMap<AgentSessionId, AgentSessionRecord>,
    search_text: BTreeMap<AgentSessionId, String>,
    journal_file: Option<File>,
    uncompacted: usize,
}

impl AgentStore {
    pub fn in_memory() -> Self {
        Self {
            root: None,
            sessions: BTreeMap::new(),
            search_text: BTreeMap::new(),
            journal_file: None,
            uncompacted: 0,
        }
    }

    /// Open durable storage under `<state_dir>/agents` and load all sessions + transcripts.
    pub fn open(
        state_dir: &Path,
    ) -> io::Result<(Self, BTreeMap<AgentSessionId, Vec<TranscriptEntry>>)> {
        let root = state_dir.join("agents");
        let transcripts_dir = root.join("transcripts");
        fs::create_dir_all(&transcripts_dir)?;

        let snapshot_path = root.join("sessions.snapshot.json");
        let journal_path = root.join("sessions.journal.ndjson");

        let mut sessions = if snapshot_path.is_file() {
            let bytes = fs::read(&snapshot_path)?;
            if bytes.is_empty() {
                BTreeMap::new()
            } else {
                let snap: SessionsSnapshot = serde_json::from_slice(&bytes)
                    .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
                snap.sessions
            }
        } else {
            BTreeMap::new()
        };

        let mut uncompacted = 0usize;
        if journal_path.is_file() {
            let file = File::open(&journal_path)?;
            let (ops, torn) = read_ndjson_tolerant::<SessionWalOp, _>(BufReader::new(file))?;
            uncompacted = ops.len();
            for op in &ops {
                match op {
                    SessionWalOp::Upsert { record } => {
                        sessions.insert(record.session_id.clone(), (**record).clone());
                    }
                    SessionWalOp::Delete { session_id } => {
                        sessions.remove(session_id);
                    }
                }
            }
            if torn {
                rewrite_ndjson_atomic(&journal_path, &ops)?;
            }
        }

        let mut transcripts = BTreeMap::new();
        let mut search_text = BTreeMap::new();
        for (sid, rec) in &mut sessions {
            let tpath = transcript_path(&root, sid);
            let entries = if tpath.is_file() {
                let f = File::open(&tpath)?;
                let (entries, torn) =
                    read_ndjson_tolerant::<TranscriptEntry, _>(BufReader::new(f))?;
                if torn {
                    rewrite_ndjson_atomic(&tpath, &entries)?;
                }
                entries
            } else {
                Vec::new()
            };
            if let Some(last) = entries.last() {
                rec.transcript_head_seq = rec.transcript_head_seq.max(last.seq);
            }
            let mut corpus = String::new();
            for entry in &entries {
                append_event_text(&mut corpus, &entry.event);
            }
            search_text.insert(sid.clone(), corpus);
            transcripts.insert(sid.clone(), entries);
        }

        let journal_file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&journal_path)?;

        let store = Self {
            root: Some(root),
            sessions,
            search_text,
            journal_file: Some(journal_file),
            uncompacted,
        };
        Ok((store, transcripts))
    }

    pub fn sessions(&self) -> &BTreeMap<AgentSessionId, AgentSessionRecord> {
        &self.sessions
    }

    pub fn get(&self, id: &AgentSessionId) -> Option<&AgentSessionRecord> {
        self.sessions.get(id)
    }

    pub fn upsert_session(&mut self, record: AgentSessionRecord) -> io::Result<()> {
        let sid = record.session_id.clone();
        self.sessions.insert(sid.clone(), record.clone());
        self.search_text.entry(sid).or_default();
        self.append_wal(&SessionWalOp::Upsert {
            record: Box::new(record),
        })
    }

    pub fn delete_session(&mut self, id: &AgentSessionId) -> io::Result<bool> {
        let existed = self.sessions.remove(id).is_some();
        self.search_text.remove(id);
        if let Some(ref root) = self.root {
            let tpath = transcript_path(root, id);
            if tpath.is_file() {
                let _ = fs::remove_file(tpath);
            }
        }
        if existed {
            self.append_wal(&SessionWalOp::Delete {
                session_id: id.clone(),
            })?;
        }
        Ok(existed)
    }

    pub fn append_transcript(&mut self, entry: &TranscriptEntry) -> io::Result<()> {
        let corpus = self
            .search_text
            .entry(entry.session_id.clone())
            .or_default();
        append_event_text(corpus, &entry.event);

        if let Some(ref root) = self.root {
            let tpath = transcript_path(root, &entry.session_id);
            let mut f = OpenOptions::new().create(true).append(true).open(&tpath)?;
            let mut line = serde_json::to_vec(entry)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
            line.push(b'\n');
            f.write_all(&line)?;
            f.flush()?;
            f.sync_data()?;
        }
        Ok(())
    }

    pub fn compact(&mut self) -> io::Result<()> {
        let Some(ref root) = self.root else {
            return Ok(());
        };
        let snap = SessionsSnapshot {
            sessions: self.sessions.clone(),
        };
        let bytes = serde_json::to_vec(&snap)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
        atomic_write(&root.join("sessions.snapshot.json"), &bytes)?;

        let journal_path = root.join("sessions.journal.ndjson");
        let fresh = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&journal_path)?;
        fresh.sync_data()?;
        self.journal_file = Some(
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(&journal_path)?,
        );
        self.uncompacted = 0;
        Ok(())
    }

    /// Full-text search across session titles, working directories, and full transcripts.
    pub fn search(&self, query: &str, limit: usize) -> Vec<ChatSearchHit> {
        let terms: Vec<String> = query
            .split_whitespace()
            .map(|t| t.to_lowercase())
            .filter(|t| !t.is_empty())
            .collect();
        let cap = limit.clamp(1, 200);
        let mut hits = Vec::new();

        for (sid, rec) in &self.sessions {
            let title_lc = rec.title.to_lowercase();
            let cwd_lc = rec.cwd.to_lowercase();
            let body = self.search_text.get(sid).map(String::as_str).unwrap_or("");
            let body_lc = body.to_lowercase();

            if terms.is_empty() {
                hits.push(ChatSearchHit {
                    session_id: sid.clone(),
                    title: rec.title.clone(),
                    cwd: rec.cwd.clone(),
                    kind: rec.kind,
                    updated_at_ms: rec.updated_at_ms,
                    snippet: rec.last_preview.clone(),
                    score: 1,
                });
                continue;
            }

            let mut score = 0u32;
            let mut matched_all = true;
            for term in &terms {
                let mut term_hit = false;
                if title_lc.contains(term) {
                    score += 30;
                    term_hit = true;
                }
                if cwd_lc.contains(term) {
                    score += 15;
                    term_hit = true;
                }
                if body_lc.contains(term) {
                    score += 10;
                    term_hit = true;
                }
                if !term_hit {
                    matched_all = false;
                    break;
                }
            }
            if matched_all {
                let snippet = extract_snippet(body, &terms[0]).unwrap_or_else(|| {
                    if rec.last_preview.is_empty() {
                        rec.title.clone()
                    } else {
                        rec.last_preview.clone()
                    }
                });
                hits.push(ChatSearchHit {
                    session_id: sid.clone(),
                    title: rec.title.clone(),
                    cwd: rec.cwd.clone(),
                    kind: rec.kind,
                    updated_at_ms: rec.updated_at_ms,
                    snippet,
                    score,
                });
            }
        }

        hits.sort_by(|a, b| {
            b.score
                .cmp(&a.score)
                .then_with(|| b.updated_at_ms.cmp(&a.updated_at_ms))
        });
        hits.truncate(cap);
        hits
    }

    fn append_wal(&mut self, op: &SessionWalOp) -> io::Result<()> {
        if let Some(ref mut f) = self.journal_file {
            let mut line = serde_json::to_vec(op)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
            line.push(b'\n');
            f.write_all(&line)?;
            f.flush()?;
            f.sync_data()?;
            self.uncompacted += 1;
            if self.uncompacted >= SESSION_COMPACT_THRESHOLD {
                self.compact()?;
            }
        }
        Ok(())
    }
}

fn transcript_path(root: &Path, id: &AgentSessionId) -> PathBuf {
    let safe: String = id
        .as_str()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '_'
            }
        })
        .collect();
    root.join("transcripts").join(format!("{safe}.ndjson"))
}

fn append_event_text(buf: &mut String, ev: &AgentEvent) {
    match ev {
        AgentEvent::TurnStarted { prompt, .. } => {
            if !buf.is_empty() {
                buf.push('\n');
            }
            buf.push_str(prompt);
        }
        AgentEvent::TextDelta { text, .. } | AgentEvent::ThinkingDelta { text, .. } => {
            buf.push_str(text);
        }
        AgentEvent::TurnCompleted { summary, .. } if !summary.is_empty() => {
            buf.push('\n');
            buf.push_str(summary);
        }
        AgentEvent::ToolCallRequested { tool, .. } => {
            buf.push('\n');
            buf.push_str(tool);
        }
        AgentEvent::SessionError { message, .. } => {
            buf.push('\n');
            buf.push_str(message);
        }
        _ => {}
    }
}

fn extract_snippet(body: &str, needle_lc: &str) -> Option<String> {
    let lower = body.to_lowercase();
    let idx = lower.find(needle_lc)?;
    let start = body.floor_char_boundary(idx.saturating_sub(40));
    let end = body.ceil_char_boundary((idx + needle_lc.len() + 80).min(body.len()));
    Some(body[start..end].trim().replace('\n', " "))
}

fn read_ndjson_tolerant<T, R>(mut reader: R) -> io::Result<(Vec<T>, bool)>
where
    T: for<'de> Deserialize<'de>,
    R: BufRead,
{
    let mut raw_lines = Vec::new();
    let mut buf = Vec::new();
    loop {
        buf.clear();
        let n = reader.read_until(b'\n', &mut buf)?;
        if n == 0 {
            break;
        }
        let s = String::from_utf8_lossy(&buf).into_owned();
        if !s.trim().is_empty() {
            raw_lines.push(s);
        }
    }
    let total = raw_lines.len();
    let mut out = Vec::with_capacity(total);
    let mut torn = false;
    for (idx, line) in raw_lines.into_iter().enumerate() {
        match serde_json::from_str::<T>(line.trim()) {
            Ok(v) => out.push(v),
            Err(_) if idx + 1 == total => torn = true,
            Err(e) => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("corrupt agent store line {}: {e}", idx + 1),
                ));
            }
        }
    }
    Ok((out, torn))
}

fn rewrite_ndjson_atomic<T: Serialize>(path: &Path, items: &[T]) -> io::Result<()> {
    let mut buf = Vec::new();
    for item in items {
        let line = serde_json::to_vec(item)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
        buf.extend_from_slice(&line);
        buf.push(b'\n');
    }
    atomic_write(path, &buf)
}

fn atomic_write(target: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = target
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "target missing parent"))?;
    fs::create_dir_all(parent)?;
    let name = target
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("store");
    let tmp = parent.join(format!(".{name}.{}.tmp", std::process::id()));
    {
        let mut f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        f.sync_all()?;
    }
    #[cfg(windows)]
    if target.exists() {
        let _ = fs::remove_file(target);
    }
    fs::rename(&tmp, target)?;
    #[cfg(unix)]
    if let Ok(dir_f) = File::open(parent) {
        let _ = dir_f.sync_all();
    }
    Ok(())
}
