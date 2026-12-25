//! Pi: `<sessions dir>/--<encoded cwd>--/<time>_<uuid>.jsonl`, or flat in a
//! custom session dir (`--session-dir`, `PI_CODING_AGENT_SESSION_DIR`,
//! `sessionDir`). Line 1 is the session header in every format version
//! (v1 without `version`, v2 tree ids, v3 current); `message` and
//! `session_info` records keep their shape across them. `session_info`
//! renames (last wins, empty clears). Opening an old file migrates it in
//! place, which the stamp and head print see as a rewrite. v0.30.0 wrote
//! sessions into the agent dir itself; those strays are listed too.

use std::io;
use std::path::{Path, PathBuf};

use serde_json::Value;

use super::{PathRole, argv, files_one_level_down, role};
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use memchr::memmem;

use crate::lines::OpenedSession;
use crate::scan::FileRead;
use crate::stamp::{FileStamp, FileState};
use crate::text::{prompt_text, title_line};
use crate::time::parse_rfc3339_ms;

pub(super) fn list(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = files_one_level_down(root, |name| name.ends_with(".jsonl"))?;
    out.extend(jsonl_in(root));
    // Only a real Pi agent dir: a custom `.../sessions` root must not list
    // its parent folder.
    if root.file_name().is_some_and(|name| name == "sessions")
        && let Some(agent_dir) = root.parent()
        && (agent_dir.ends_with(".pi/agent") || agent_dir.ends_with(".coding-agent"))
    {
        out.extend(jsonl_in(agent_dir));
    }
    Ok(out)
}

fn jsonl_in(dir: &Path) -> Vec<PathBuf> {
    let Ok(children) = std::fs::read_dir(dir) else { return Vec::new() };
    children
        .flatten()
        .filter(|child| child.file_type().is_ok_and(|kind| kind.is_file()))
        .map(|child| child.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "jsonl"))
        .collect()
}

pub(super) fn read(
    path: &Path,
    stamp: FileStamp,
    prev: Option<&FileState>,
) -> io::Result<FileRead> {
    let mut session = OpenedSession::open_prefix(path, prev.is_some())?;
    let header = session
        .first_record()?
        .filter(|record| record.get("type").and_then(Value::as_str) == Some("session"));
    let Some(header) = header else {
        return Ok(FileRead {
            entry: None,
            state: FileState { stamp, offset: stamp.size, ..FileState::default() },
        });
    };
    let (from, mut tally) = session.resume_point(prev, &stamp);
    let message_finder = memmem::Finder::new(br#""type":"message""#);
    let info_finder = memmem::Finder::new(br#""type":"session_info""#);
    let offset = session.fold_from(from, |line| {
        if message_finder.find(line).is_some() {
            tally.messages += 1;
            if tally.first_prompt.is_none() {
                let record: Option<Value> = serde_json::from_slice(line).ok();
                let message = record.as_ref().and_then(|record| record.get("message"));
                if message.and_then(|message| message.get("role")).and_then(Value::as_str)
                    == Some("user")
                {
                    tally.first_prompt =
                        message.and_then(|message| message.get("content")).and_then(prompt_text);
                }
            }
        } else if info_finder.find(line).is_some()
            && let Ok(record) = serde_json::from_slice::<Value>(line)
        {
            tally.name = record.get("name").and_then(Value::as_str).and_then(title_line);
        }
    })?;
    let (title, title_source) = match (&tally.name, &tally.first_prompt) {
        (Some(name), _) => (Some(name.clone()), Some(TitleSource::Custom)),
        (None, Some(prompt)) => (Some(prompt.clone()), Some(TitleSource::Prompt)),
        (None, None) => (None, None),
    };
    let session_id = header.get("id").and_then(Value::as_str).map(str::to_owned);
    let entry = session_id.map(|session_id| ChatEntry {
        harness: AdapterKind::Pi,
        session_id,
        title,
        title_source,
        cwd: header
            .get("cwd")
            .and_then(Value::as_str)
            .filter(|cwd| !cwd.is_empty())
            .map(str::to_owned),
        created_ms: header.get("timestamp").and_then(Value::as_str).and_then(parse_rfc3339_ms),
        updated_ms: stamp.mtime_ms,
        message_count: Some(tally.messages),
        source_path: path.to_path_buf(),
        originator: None,
        archived: false,
        // The file path is exact and works from any folder.
        resume: Resume::Argv {
            argv: argv(&["pi", "--session", &path.display().to_string()]),
            cwd_needed: false,
        },
    });
    let state = session.folded_state(stamp, offset, tally);
    Ok(FileRead { entry, state })
}

pub(super) fn classify(parts: &[&str]) -> PathRole {
    let name = parts.last().copied().unwrap_or_default();
    role(matches!(parts.len(), 1 | 2) && name.ends_with(".jsonl"), false)
}
