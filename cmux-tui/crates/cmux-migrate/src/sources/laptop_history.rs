//! Agent chat histories (Claude Code, Codex, Cursor) read for [`super::plan`].

use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};

use super::{MAX_HISTORY_FILES, editor_user_dirs, real, tilde, walk_files};
use crate::plan::{Agent, ChatRef};

/// Bytes read from the head of one history file to find its working folder.
const HISTORY_HEAD_BYTES: u64 = 1 << 20;

/// The working folders agent histories record, each with the chat that ran there.
#[derive(Clone, Debug, Default)]
pub(crate) struct History {
    /// (working folder, chat).
    chats: Vec<(PathBuf, ChatRef)>,
    /// Claude Code project folders by name, for the slug fallback.
    claude_folders: BTreeMap<String, PathBuf>,
}

fn real_cached(path: &Path, cache: &mut HashMap<PathBuf, PathBuf>) -> PathBuf {
    cache.entry(path.to_path_buf()).or_insert_with(|| real(path)).clone()
}

impl History {
    pub(crate) fn read(home: &Path) -> Self {
        let mut history = Self::default();
        let mut real_cache = HashMap::new();
        let mut line_buf = Vec::with_capacity(4096);
        history.read_claude(home, &mut real_cache, &mut line_buf);
        history.read_codex(home, &mut real_cache, &mut line_buf);
        history.read_cursor(home, &mut real_cache);
        history
    }

    pub(crate) fn folders(&self) -> Vec<PathBuf> {
        let set: BTreeSet<&PathBuf> = self.chats.iter().map(|(cwd, _)| cwd).collect();
        set.into_iter().cloned().collect()
    }

    fn read_claude(
        &mut self,
        home: &Path,
        cache: &mut HashMap<PathBuf, PathBuf>,
        buf: &mut Vec<u8>,
    ) {
        let Ok(entries) = fs::read_dir(home.join(".claude/projects")) else { return };
        for entry in entries.filter_map(Result::ok).take(MAX_HISTORY_FILES) {
            let folder = entry.path();
            let is_dir = entry.file_type().map_or_else(
                |_| folder.is_dir(),
                |t| t.is_dir() || (t.is_symlink() && folder.is_dir()),
            );
            if !is_dir {
                continue;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            self.claude_folders.insert(name, folder.clone());
            let mut transcripts: Vec<PathBuf> = fs::read_dir(&folder)
                .into_iter()
                .flatten()
                .filter_map(Result::ok)
                .map(|e| e.path())
                .filter(|p| p.extension().is_some_and(|x| x == "jsonl"))
                .collect();
            transcripts.sort();
            if let Some(cwd) = transcripts.iter().take(3).find_map(|t| head_cwd_buf(t, 50, buf)) {
                let chat = ChatRef { agent: Agent::Claude, path: tilde(home, &folder) };
                self.chats.push((real_cached(&cwd, cache), chat));
            }
        }
    }

    fn read_codex(
        &mut self,
        home: &Path,
        cache: &mut HashMap<PathBuf, PathBuf>,
        buf: &mut Vec<u8>,
    ) {
        let mut files = Vec::new();
        walk_files(&home.join(".codex/sessions"), 4, &mut files, MAX_HISTORY_FILES);
        for file in files.iter().filter(|f| f.extension().is_some_and(|x| x == "jsonl")) {
            if let Some(cwd) = head_cwd_buf(file, 1, buf) {
                let chat = ChatRef { agent: Agent::Codex, path: tilde(home, file) };
                self.chats.push((real_cached(&cwd, cache), chat));
            }
        }
    }

    fn read_cursor(&mut self, home: &Path, cache: &mut HashMap<PathBuf, PathBuf>) {
        #[derive(serde::Deserialize)]
        struct WorkspaceJson<'a> {
            #[serde(borrow)]
            folder: Option<Cow<'a, str>>,
        }
        for user in editor_user_dirs(home, "Cursor") {
            let Ok(entries) = fs::read_dir(user.join("workspaceStorage")) else { continue };
            for entry in entries.filter_map(Result::ok).take(MAX_HISTORY_FILES) {
                let entry_path = entry.path();
                let Ok(text) = fs::read_to_string(entry_path.join("workspace.json")) else {
                    continue;
                };
                let Ok(val) = serde_json::from_str::<WorkspaceJson<'_>>(&text) else { continue };
                let Some(path) = val.folder.as_deref().and_then(|f| f.strip_prefix("file://"))
                else {
                    continue;
                };
                let chat = ChatRef { agent: Agent::Cursor, path: tilde(home, &entry_path) };
                self.chats.push((real_cached(Path::new(&percent_decode(path)), cache), chat));
            }
        }
    }

    /// The chats that ran in `checkout` or a folder inside it, plus Claude Code's folder for the
    /// checkout's own path.
    pub(crate) fn chats_for(&self, home: &Path, checkout: &Path) -> Vec<ChatRef> {
        let mut chats: Vec<ChatRef> = self
            .chats
            .iter()
            .filter(|(cwd, _)| cwd.starts_with(checkout))
            .map(|(_, chat)| chat.clone())
            .collect();
        if let Some(folder) = self.claude_folders.get(&claude_slug(checkout)) {
            let chat = ChatRef { agent: Agent::Claude, path: tilde(home, folder) };
            if !chats.contains(&chat) {
                chats.push(chat);
            }
        }
        chats.sort_by(|a, b| (a.agent, &a.path).cmp(&(b.agent, &b.path)));
        chats.dedup();
        chats
    }
}

/// Claude Code's folder name for `path`: every character that is not an ASCII letter or digit
/// becomes `-` (the rule `cmux-conductor-import` links by).
pub fn claude_slug(path: &Path) -> String {
    path.to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

#[derive(serde::Deserialize)]
struct CwdPayload<'a> {
    #[serde(borrow)]
    cwd: Option<Cow<'a, str>>,
}

#[derive(serde::Deserialize)]
struct CwdLine<'a> {
    #[serde(borrow)]
    cwd: Option<Cow<'a, str>>,
    #[serde(borrow)]
    payload: Option<CwdPayload<'a>>,
}

/// The first `cwd` field in the first `lines` lines of a JSONL file (top level or in `payload`),
/// reading at most [`HISTORY_HEAD_BYTES`].
fn head_cwd_buf(file: &Path, lines: usize, buf: &mut Vec<u8>) -> Option<PathBuf> {
    let mut reader = BufReader::new(fs::File::open(file).ok()?.take(HISTORY_HEAD_BYTES));
    for _ in 0..lines {
        buf.clear();
        let n = reader.read_until(b'\n', buf).ok()?;
        if n == 0 {
            break;
        }
        // Fast skip: a valid JSON object line with a `cwd` field must contain `"cwd"`.
        if !buf.windows(5).any(|w| w == b"\"cwd\"") {
            continue;
        }
        let Ok(value) = serde_json::from_slice::<CwdLine<'_>>(buf) else { continue };
        let cwd = value.cwd.as_deref().or_else(|| value.payload.as_ref()?.cwd.as_deref());
        if let Some(cwd) = cwd.filter(|c| c.starts_with('/')) {
            return Some(PathBuf::from(cwd));
        }
    }
    None
}

pub(super) fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while let Some(&byte) = bytes.get(i) {
        if byte == b'%'
            && let Some(hex) = bytes.get(i.saturating_add(1)..i.saturating_add(3))
            && let Ok(hex) = std::str::from_utf8(hex)
            && let Ok(b) = u8::from_str_radix(hex, 16)
        {
            out.push(b);
            i = i.saturating_add(3);
        } else {
            out.push(byte);
            i = i.saturating_add(1);
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}
