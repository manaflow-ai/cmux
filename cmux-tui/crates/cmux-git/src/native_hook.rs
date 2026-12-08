//! Native pre-tool readiness checks. These wait for an existing sync, but do
//! not hold a lease through a tool running in another process.
use std::{io, path::PathBuf, time::Duration};

use serde_json::{Value, json};

pub const WAIT: Duration = Duration::from_secs(30);

/// Tools that only read the paths their input names: in a checkout still filling past its
/// head they go ahead once those paths are in place ([`crate::sync_barrier::wait_filled`]),
/// not the whole checkout. One that names no path reads the working folder whole.
const READ_ONLY: &[&str] = &["Read", "Glob", "Grep", "LS", "NotebookRead"];

pub fn wait(source: &str, event: &str, native: &Value, timeout: Duration) -> io::Result<()> {
    if !matches!(source, "claude" | "codex") || event != "PreToolUse" {
        return Ok(());
    }
    let (paths, read_only, shallow_listing) = tool_paths(native)?;
    let deadline = std::time::Instant::now() + timeout;
    if shallow_listing {
        let targets =
            if paths.len() > 1 { paths.get(1..).unwrap_or(&[]) } else { paths.as_slice() };
        for path in targets {
            crate::sync_barrier::wait_filled_shallow(
                path,
                deadline.saturating_duration_since(std::time::Instant::now()),
            )?;
        }
        return Ok(());
    }
    if read_only && paths.len() > 1 {
        // The working folder is where the paths resolve, not something the tool reads.
        for path in paths.iter().skip(1) {
            crate::sync_barrier::wait_filled(
                path,
                deadline.saturating_duration_since(std::time::Instant::now()),
            )?;
        }
        return Ok(());
    }
    for path in paths {
        crate::sync_barrier::wait_ready(
            &path,
            deadline.saturating_duration_since(std::time::Instant::now()),
        )?;
    }
    Ok(())
}

/// The partial folders ([`crate::sync_barrier::partial_within`]) a pre-tool call works in, its
/// working folder or a path its input names, each once with its note. Empty for a whole folder,
/// one never synced, or one an older machine left with no note.
pub fn partial_folders(native: &Value) -> Vec<(PathBuf, String)> {
    let Ok((paths, _, _)) = tool_paths(native) else { return Vec::new() };
    let mut found: Vec<(PathBuf, String)> = Vec::new();
    for path in paths {
        if let Some(partial) = crate::sync_barrier::partial_within(&path)
            && !found.iter().any(|(folder, _)| *folder == partial.0)
        {
            found.push(partial);
        }
    }
    found
}

/// The line an agent reads the first time it works in a partial `folder` with `note` (the
/// reason [`crate::sync_barrier::Sync::complete_partial`] kept). The note may end in a count of
/// the files missing (`source_missing 12`); with none the line names no count.
pub fn partial_line(folder: &std::path::Path, note: &str) -> String {
    let mut words = note.split_whitespace();
    let reason = words.next().unwrap_or("");
    let missing = words.next().and_then(|n| n.parse::<u64>().ok());
    let why = match reason {
        "source_missing" => "its source was deleted".to_owned(),
        other => format!("its copy ended short ({other})"),
    };
    let count = match missing {
        Some(1) => "; 1 file missing".to_owned(),
        Some(n) => format!("; {n} files missing"),
        None => String::new(),
    };
    format!(
        "this folder is partial: {why}{count} ({}). Files that landed are real; the rest are \
         absent until it is copied again.",
        folder.display()
    )
}

/// The paths a pre-tool call works in, its working folder first; whether the tool only reads
/// them ([`READ_ONLY`]); and whether it lists only their immediate entries (`LS`, a shallow Glob).
fn tool_paths(native: &Value) -> io::Result<(Vec<PathBuf>, bool, bool)> {
    let cwd = native
        .get("cwd")
        .or_else(|| native.get("working_directory"))
        .and_then(Value::as_str)
        .map(PathBuf::from)
        .map(Ok)
        .unwrap_or_else(std::env::current_dir)?;
    let cwd = if cwd.is_absolute() { cwd } else { std::env::current_dir()?.join(cwd) };
    let tool_name = native.get("tool_name").and_then(Value::as_str);
    let read_only = tool_name.is_some_and(|tool| READ_ONLY.contains(&tool));
    let mut paths = vec![cwd.clone()];
    let mut shallow_listing = tool_name == Some("LS");
    if let Some(input) = native.get("tool_input") {
        for key in ["file_path", "path", "cwd", "workdir", "working_directory", "notebook_path"] {
            if let Some(path) = input.get(key).and_then(Value::as_str) {
                let path = PathBuf::from(path);
                paths.push(if path.is_absolute() { path } else { cwd.join(path) });
            }
        }
        // A Glob reads only below its pattern's literal folders (`docs/cloud/**` reads
        // `docs/cloud`), in its `path` or the working folder. A non-recursive pattern whose
        // wildcard tail has no `/` and no `**` (e.g. `*`, `*.md`, `docs/*`) reads only the
        // resolved directory's immediate entries.
        if tool_name == Some("Glob")
            && let Some(pattern) = input.get("pattern").and_then(Value::as_str)
        {
            let literal = literal_folders(pattern);
            let is_shallow = glob_tail_is_shallow(pattern);
            if !literal.as_os_str().is_empty() {
                let base =
                    if paths.len() > 1 { paths.pop() } else { None }.unwrap_or_else(|| cwd.clone());
                paths.push(base.join(literal));
            }
            if is_shallow {
                shallow_listing = true;
            }
        }
    }
    Ok((paths, read_only, shallow_listing))
}

/// What a readiness check within its budget decided ([`check`]).
#[derive(Debug, PartialEq, Eq)]
pub enum Readiness {
    /// No marker, or every marker says ready: the tool may run.
    Ready,
    /// A marker says its sync still runs or failed (or the check failed otherwise): deny.
    NotReady(String),
    /// The budget ran out on a lock wait before any marker said anything: nothing is known
    /// to be syncing, so the caller lets the tool run rather than drop it.
    Undecided(String),
}

/// [`wait`], read as a [`Readiness`].
pub fn check(source: &str, event: &str, native: &Value, timeout: Duration) -> Readiness {
    match wait(source, event, native, timeout) {
        Ok(()) => Readiness::Ready,
        Err(error) if crate::sync_barrier::lock_wait_elapsed(&error) => {
            Readiness::Undecided(error.to_string())
        }
        Err(error) => Readiness::NotReady(error.to_string()),
    }
}

/// The leading components of a glob pattern that hold no glob character: `docs/cloud/*.md`
/// gives `docs/cloud`, `**/x` nothing. A pattern with none is a path itself.
fn literal_folders(pattern: &str) -> PathBuf {
    let mut literal = PathBuf::new();
    if pattern.starts_with('/') {
        literal.push("/");
    }
    for part in pattern.split('/').take_while(|part| !part.contains(['*', '?', '[', ']', '{', '}']))
    {
        if !part.is_empty() && part != "." {
            literal.push(part);
        }
    }
    literal
}

/// Whether the non-literal suffix of `pattern` matches only a single directory level (no `/` and
/// no `**` after the leading literal folder components).
fn glob_tail_is_shallow(pattern: &str) -> bool {
    let mut parts = pattern.split('/').filter(|part| !part.is_empty() && *part != ".");
    let Some(first_glob) = parts.find(|part| part.contains(['*', '?', '[', ']', '{', '}'])) else {
        return true;
    };
    !first_glob.contains("**") && parts.next().is_none()
}

pub fn denial(reason: &str) -> Value {
    json!({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": format!("Repository sync is not ready: {reason}. Retry after synchronization completes.")
    }})
}
