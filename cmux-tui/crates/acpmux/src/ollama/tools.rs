//! The Ollama agent's own tools: read, list and search files, write and edit them, run a command.
//! `agent.rs` asks the client before each call; nothing here runs unasked.

use anyhow::{Result, anyhow, bail};
use cmux_process::{Command, Stdio};
use serde_json::{Value, json};
use std::io::{BufRead as _, Read as _};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt as _};

const COMMAND_SECONDS: u64 = 120;
const COMMAND_SECONDS_MAX: u64 = 1800;
/// How often the wait for a command looks whether its turn was cancelled.
const CANCEL_LOOK: Duration = Duration::from_millis(100);
/// The most matches or names one call returns.
const MAX_HITS: usize = 200;
const MAX_LINE: usize = 500;
/// The most links one path goes through, as the system's own limit.
const MAX_LINKS: usize = 40;
/// The largest file a search or an edit reads.
const MAX_FILE: u64 = 10 * 1024 * 1024;

/// The tools as `/api/chat` takes them.
pub(super) fn definitions() -> Vec<Value> {
    let tool = |name: &str, what: &str, properties: Value, required: &[&str]| {
        json!({"type": "function", "function": {
            "name": name,
            "description": what,
            "parameters": {"type": "object", "properties": properties, "required": required},
        }})
    };
    let text = |what: &str| json!({"type": "string", "description": what});
    let number = |what: &str| json!({"type": "integer", "description": what});
    vec![
        tool(
            "read_file",
            "Read a text file.",
            json!({
                "path": text("The file"),
                "offset": number("First line to read, from 1"),
                "limit": number("How many lines to read"),
            }),
            &["path"],
        ),
        tool(
            "list_files",
            "List files under a folder, leaving out what .gitignore ignores.",
            json!({
                "path": text("The folder; default the working folder"),
                "glob": text("Only names that match, like *.rs or src/**/*.ts"),
            }),
            &[],
        ),
        tool(
            "search_files",
            "Search file contents with a regular expression. Returns path:line: text.",
            json!({
                "pattern": text("The regular expression"),
                "path": text("The file or folder; default the working folder"),
                "glob": text("Only files that match, like *.rs"),
            }),
            &["pattern"],
        ),
        tool(
            "edit_file",
            "Replace text in a file. old_text must match the file exactly and only once, unless \
             replace_all is true.",
            json!({
                "path": text("The file"),
                "old_text": text("The exact text to replace"),
                "new_text": text("The text to put in its place"),
                "replace_all": {"type": "boolean", "description": "Replace every match"},
            }),
            &["path", "old_text", "new_text"],
        ),
        tool(
            "write_file",
            "Create a file, or replace all of its content.",
            json!({"path": text("The file"), "content": text("Its whole content")}),
            &["path", "content"],
        ),
        tool(
            "run_command",
            "Run a shell command in the working folder and return its output.",
            json!({
                "command": text("The command"),
                "timeout_seconds": number("End it after this long; default 120"),
            }),
            &["command"],
        ),
    ]
}

/// A call read and checked, ready to be asked about and then run.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Call {
    Read {
        path: PathBuf,
        offset: usize,
        limit: usize,
    },
    List {
        path: PathBuf,
        glob: Option<String>,
    },
    Search {
        path: PathBuf,
        glob: Option<String>,
        pattern: String,
    },
    /// `old`: the file's text when the change was made up; `None` when there was no file.
    Write {
        path: PathBuf,
        old: Option<String>,
        new: String,
    },
    Run {
        command: String,
        seconds: u64,
    },
}

impl Call {
    /// Reads the call `name` with `arguments`; an error is worded for the model.
    pub fn read(name: &str, arguments: &Value, cwd: &Path) -> Result<Call> {
        let text = |key: &str| {
            arguments
                .get(key)
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("{name} needs {key}, a string"))
        };
        let optional =
            |key: &str| arguments.get(key).and_then(Value::as_str).filter(|v| !v.is_empty());
        // Small models write numbers as strings too.
        let number = |key: &str| {
            let value = arguments.get(key)?;
            value.as_u64().or_else(|| value.as_str()?.trim().parse().ok())
        };
        let count = |key: &str, default: usize| {
            number(key).and_then(|n| usize::try_from(n).ok()).unwrap_or(default)
        };
        let named = |key: &str| real(&at_home_or(cwd, text(key)?));
        let folder = || real(&at_home_or(cwd, optional("path").unwrap_or(".")));
        Ok(match name {
            "read_file" => Call::Read {
                path: named("path")?,
                offset: count("offset", 1).max(1),
                limit: count("limit", usize::MAX).max(1),
            },
            "list_files" => {
                Call::List { path: folder()?, glob: optional("glob").map(str::to_owned) }
            }
            "search_files" => Call::Search {
                path: folder()?,
                glob: optional("glob").map(str::to_owned),
                pattern: text("pattern")?.to_owned(),
            },
            "write_file" => {
                let path = named("path")?;
                let new = text("content")?.to_owned();
                Call::Write { old: existing(&path)?, path, new }
            }
            "edit_file" => {
                let path = named("path")?;
                let (from, to) = (text("old_text")?, text("new_text")?);
                let all = arguments.get("replace_all").and_then(Value::as_bool) == Some(true);
                let old =
                    existing(&path)?.ok_or_else(|| anyhow!("{} does not exist", path.display()))?;
                let new = replaced(&old, from, to, all)?;
                Call::Write { path, old: Some(old), new }
            }
            "run_command" => Call::Run {
                command: text("command")?.to_owned(),
                seconds: number("timeout_seconds")
                    .unwrap_or(COMMAND_SECONDS)
                    .clamp(1, COMMAND_SECONDS_MAX),
            },
            _ => bail!("there is no tool named {name}"),
        })
    }

    /// The file or folder the call opens; `None` for a command.
    pub fn path(&self) -> Option<&Path> {
        match self {
            Call::Read { path, .. }
            | Call::List { path, .. }
            | Call::Search { path, .. }
            | Call::Write { path, .. } => Some(path),
            Call::Run { .. } => None,
        }
    }

    /// The call as an ACP `toolCall`, which the client shows and its policy judges.
    pub fn shown(&self, cwd: &Path) -> Value {
        let name =
            |path: &Path| path.strip_prefix(cwd).unwrap_or(path).to_string_lossy().into_owned();
        let place = |path: &Path| json!([{"path": path}]);
        match self {
            Call::Read { path, .. } => json!({
                "title": format!("Read {}", name(path)), "kind": "read", "locations": place(path),
            }),
            Call::List { path, .. } => json!({
                "title": format!("List {}", if path == cwd { ".".into() } else { name(path) }),
                "kind": "search", "locations": place(path),
            }),
            Call::Search { path, pattern, .. } => json!({
                "title": format!("Search for {pattern}"), "kind": "search",
                "locations": place(path),
            }),
            Call::Write { path, old, new } => json!({
                "title": format!("{} {}", if old.is_some() { "Edit" } else { "Create" }, name(path)),
                "kind": "edit",
                "locations": place(path),
                "content": [{"type": "diff", "path": path, "oldText": old, "newText": new}],
            }),
            Call::Run { command, .. } => json!({"title": command, "kind": "execute"}),
        }
    }

    /// Runs the call; the text the model gets, at most about `room` bytes.
    pub async fn run(self, cwd: &Path, room: usize) -> Result<String> {
        if let Call::Run { command, seconds } = self {
            return run_command(&command, cwd, Duration::from_secs(seconds), room).await;
        }
        let cwd = cwd.to_owned();
        let stop = Arc::new(AtomicBool::new(false));
        let _ends = EndsWork(stop.clone());
        tokio::task::spawn_blocking(move || self.run_on_files(&cwd, room, &stop)).await?
    }

    fn run_on_files(self, cwd: &Path, room: usize, stop: &Arc<AtomicBool>) -> Result<String> {
        // What was shown and judged is what is opened, also when a link changed since.
        if let Some(path) = self.path()
            && real(path)? != path
        {
            bail!("{} leads somewhere else now, so it was not opened.", path.display());
        }
        match self {
            Call::Read { path, offset, limit } => read_lines(&path, offset, limit, room),
            Call::List { path, glob } => {
                let mut names = Vec::new();
                for file in files(&path, glob.as_deref(), stop)? {
                    if names.len() == MAX_HITS {
                        names.push(format!("[Only the first {MAX_HITS} are listed.]"));
                        break;
                    }
                    names.push(file.strip_prefix(cwd).unwrap_or(&file).display().to_string());
                }
                Ok(if names.is_empty() { "No files.".into() } else { names.join("\n") })
            }
            Call::Search { path, glob, pattern } => {
                search(&path, glob.as_deref(), &pattern, cwd, room, stop)
            }
            Call::Write { path, old, new } => {
                // The person approved this change to the text they were shown.
                if existing(&path)? != old {
                    bail!("{} changed since it was read. Read it again.", path.display());
                }
                if let Some(parent) = path.parent() {
                    std::fs::create_dir_all(parent)?;
                }
                cmux_config::fsio::publish(&path, &new)?;
                Ok(format!("Wrote {}.", path.display()))
            }
            Call::Run { .. } => bail!("a command does not run here"),
        }
    }
}

/// `path` as the model wrote it: absolute, under `~`, or under `cwd`.
fn at_home_or(cwd: &Path, path: &str) -> PathBuf {
    let home = path.strip_prefix("~/").and_then(|rest| Some(dirs::home_dir()?.join(rest)));
    home.unwrap_or_else(|| cwd.join(path))
}

/// Where `path` leads: no `.`, `..` or link left, so what is shown and judged is what is opened.
/// Unlike `canonicalize` it also follows a link to a file that is not there yet, which a write
/// would create.
pub(super) fn real(path: &Path) -> Result<PathBuf> {
    let own = |path: &Path| -> Vec<std::ffi::OsString> {
        path.components().rev().map(|part| part.as_os_str().to_owned()).collect()
    };
    let mut left = own(path);
    let mut out = PathBuf::new();
    let mut links = 0;
    while let Some(part) = left.pop() {
        match Path::new(&part).components().next() {
            None | Some(Component::CurDir) => {}
            Some(Component::ParentDir) => {
                out.pop();
            }
            Some(_) => {
                let at = out.join(&part);
                let Ok(target) = std::fs::read_link(&at) else {
                    out = at;
                    continue;
                };
                links += 1;
                if links > MAX_LINKS {
                    bail!("{} has too many links", path.display());
                }
                left.extend(own(&target));
            }
        }
    }
    Ok(out)
}

/// The text of the file at `path`; `None` when there is none.
fn existing(path: &Path) -> Result<Option<String>> {
    let at = path.display();
    match std::fs::metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => bail!("{at}: {e}"),
        Ok(meta) if !meta.is_file() => bail!("{at} is not a file"),
        Ok(meta) if meta.len() > MAX_FILE => bail!("{at} is too large to edit"),
        Ok(_) => {}
    }
    let bytes = std::fs::read(path).map_err(|e| anyhow!("{at}: {e}"))?;
    String::from_utf8(bytes).map(Some).map_err(|_| anyhow!("{at} is not a text file"))
}

fn replaced(old: &str, from: &str, to: &str, all: bool) -> Result<String> {
    if from.is_empty() {
        bail!("old_text is empty; use write_file to write a whole file");
    }
    match old.matches(from).count() {
        0 => bail!("old_text is not in the file. Read the file and copy the text exactly."),
        1 => Ok(old.replacen(from, to, 1)),
        _ if all => Ok(old.replace(from, to)),
        n => bail!("old_text is in the file {n} times. Give more of the text around it."),
    }
}

fn read_lines(path: &Path, offset: usize, limit: usize, room: usize) -> Result<String> {
    let at = path.display();
    // Looked at before it is opened: opening a named pipe waits for its writer.
    let meta = std::fs::metadata(path).map_err(|e| anyhow!("{at}: {e}"))?;
    if meta.is_dir() {
        bail!("{at} is a folder; use list_files");
    }
    if !meta.is_file() {
        bail!("{at} is not a file");
    }
    let file = std::fs::File::open(path).map_err(|e| anyhow!("{at}: {e}"))?;
    let mut reader = std::io::BufReader::new(file);
    let mut out = String::new();
    let mut line = Vec::new();
    let mut number = 0;
    loop {
        line.clear();
        // One line longer than the whole answer is cut, never read whole.
        let read = reader.by_ref().take(room as u64 + 1).read_until(b'\n', &mut line)?;
        if read == 0 {
            break;
        }
        if line.contains(&0) {
            bail!("{at} is not a text file");
        }
        number += 1;
        if number < offset {
            // The rest of a long line is that line still, not the next one.
            while !line.ends_with(b"\n") {
                line.clear();
                if reader.by_ref().take(room as u64 + 1).read_until(b'\n', &mut line)? == 0 {
                    break;
                }
            }
            continue;
        }
        if number - offset >= limit || out.len() + line.len() > room {
            let more = format!("[More follows. Read on with offset {number}.]");
            if out.is_empty() {
                out.push_str(&cut(&String::from_utf8_lossy(&line), room));
                out.push_str(&format!(
                    "\n[This line is longer than one read. Read on with offset {}.]",
                    number + 1
                ));
            } else {
                out.push_str(&more);
            }
            return Ok(out);
        }
        out.push_str(&String::from_utf8_lossy(&line));
    }
    Ok(match (out.is_empty(), number) {
        (false, _) => out,
        (true, 0) => "The file is empty.".into(),
        (true, _) => format!("The file has {number} lines."),
    })
}

/// The files under `path` in name order, without what git ignores, until `stop`.
fn files(
    path: &Path,
    glob: Option<&str>,
    stop: &Arc<AtomicBool>,
) -> Result<impl Iterator<Item = PathBuf> + use<>> {
    if !path.exists() {
        bail!("{} does not exist", path.display());
    }
    let mut walk = ignore::WalkBuilder::new(path);
    walk.sort_by_file_name(std::ffi::OsStr::cmp);
    walk.hidden(false).filter_entry(|entry| entry.file_name() != ".git");
    if let Some(glob) = glob {
        let mut only = ignore::overrides::OverrideBuilder::new(path);
        only.add(glob).map_err(|e| anyhow!("glob: {e}"))?;
        walk.overrides(only.build()?);
    }
    let stop = stop.clone();
    Ok(walk
        .build()
        .take_while(move |_| !stop.load(Ordering::Relaxed))
        .flatten()
        .filter(|entry| entry.file_type().is_some_and(|kind| kind.is_file()))
        .map(ignore::DirEntry::into_path))
}

fn search(
    path: &Path,
    glob: Option<&str>,
    pattern: &str,
    cwd: &Path,
    room: usize,
    stop: &Arc<AtomicBool>,
) -> Result<String> {
    let pattern = regex::Regex::new(pattern).map_err(|e| anyhow!("pattern: {e}"))?;
    let mut out = String::new();
    let mut hits = 0;
    for file in files(path, glob, stop)? {
        if std::fs::metadata(&file).map_or(true, |meta| meta.len() > MAX_FILE) {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(&file) else { continue };
        let name = file.strip_prefix(cwd).unwrap_or(&file).display().to_string();
        for (index, line) in text.lines().enumerate().filter(|(_, line)| pattern.is_match(line)) {
            if hits == MAX_HITS || out.len() > room {
                out.push_str("[More matches follow. Narrow the search.]");
                return Ok(out);
            }
            hits += 1;
            out.push_str(&format!("{name}:{}: {}\n", index + 1, cut(line.trim(), MAX_LINE)));
        }
    }
    Ok(if out.is_empty() { "No matches.".into() } else { out })
}

/// The first `most` bytes of `text`, at a character's edge.
pub(super) fn cut(text: &str, most: usize) -> String {
    text.get(..text.floor_char_boundary(most)).unwrap_or(text).to_owned()
}

/// `text` in at most about `most` bytes: its start and, three times as much, its end, with what is
/// between said to be left out.
pub(super) fn shorten(text: &str, most: usize) -> String {
    if text.len() <= most {
        return text.to_owned();
    }
    let head = cut(text, most / 4);
    let tail =
        text.get(text.ceil_char_boundary(text.len() - (most - most / 4))..).unwrap_or_default();
    let left = text.len() - head.len() - tail.len();
    format!("{head}\n[{left} bytes left out here]\n{tail}")
}

/// A command's output: its start and its end, which name what ran and how it ended.
#[derive(Default)]
struct Output {
    head: Vec<u8>,
    tail: std::collections::VecDeque<u8>,
    dropped: usize,
}

impl Output {
    fn push(&mut self, bytes: &[u8], room: usize) {
        let half = room / 2;
        let to_head = half.saturating_sub(self.head.len());
        let (head, tail) = bytes.split_at_checked(to_head).unwrap_or((bytes, &[]));
        self.head.extend_from_slice(head);
        self.tail.extend(tail);
        let over = self.tail.len().saturating_sub(half);
        self.tail.drain(..over);
        self.dropped += over;
    }

    fn text(&mut self) -> String {
        let mut text = String::from_utf8_lossy(&self.head).into_owned();
        if self.dropped > 0 {
            text.push_str(&format!("\n[{} bytes left out]\n", self.dropped));
        }
        text.push_str(&String::from_utf8_lossy(self.tail.make_contiguous()));
        crate::cli::cli_agent::strip_ansi(&text)
    }
}

/// Tells the thread that does a call's work to end it: a cancelled turn drops the call.
struct EndsWork(Arc<AtomicBool>);

impl Drop for EndsWork {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

async fn run_command(command: &str, cwd: &Path, most: Duration, room: usize) -> Result<String> {
    let (shell, flag) = if cfg!(windows) { ("cmd", "/C") } else { ("/bin/sh", "-c") };
    // Owned: whatever the command started in its group ends with it, and with this process.
    let mut child = Command::new(shell)
        .args([flag, command])
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn_owned()
        .map_err(|e| anyhow!("the command did not start: {e}"))?;
    let (Some(stdout), Some(stderr)) = (child.stdout.take(), child.stderr.take()) else {
        bail!("the command has no pipes");
    };
    let stdout = tokio::process::ChildStdout::from_std(stdout)?;
    let stderr = tokio::process::ChildStderr::from_std(stderr)?;
    let ended = Arc::new(AtomicBool::new(false));
    let ends = EndsWork(ended.clone());
    let mut waits = tokio::task::spawn_blocking(move || {
        let deadline = Instant::now() + most;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if child.exited_within(left.min(CANCEL_LOOK))? {
                return child.wait().map(Some);
            }
            if left.is_zero() || ended.load(Ordering::Relaxed) {
                return Ok(None);
            }
        }
    });
    let output = Mutex::new(Output::default());
    let mut read = std::pin::pin!(async {
        tokio::join!(collect(stdout, &output, room), collect(stderr, &output, room))
    });
    let mut all_read = false;
    let status = loop {
        tokio::select! {
            status = &mut waits => break status??,
            _ = &mut read, if !all_read => all_read = true,
        }
    };
    drop(ends);
    if !all_read {
        // timeout: a process that left the command's group can hold its pipes for good.
        let _ = tokio::time::timeout(Duration::from_secs(2), read).await;
    }
    let text = output.lock().unwrap_or_else(PoisonError::into_inner).text();
    let ended = match status {
        None => format!("[Ended after {} seconds.]", most.as_secs()),
        Some(status) => match status.code() {
            Some(0) if text.trim().is_empty() => "[No output.]".into(),
            Some(0) => return Ok(text),
            Some(code) => format!("[Exit code {code}.]"),
            None => "[Ended by a signal.]".into(),
        },
    };
    Ok(if text.trim().is_empty() { ended } else { format!("{}\n{ended}", text.trim_end()) })
}

async fn collect(mut pipe: impl AsyncRead + Unpin, output: &Mutex<Output>, room: usize) {
    let mut buffer = [0; 8192];
    while let Ok(read @ 1..) = pipe.read(&mut buffer).await {
        output
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(buffer.get(..read).unwrap_or_default(), room);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "tools_tests.rs"]
mod tests;
