//! `cmux ext dev [DIR] [--once] [--json]`: one validate, build, reload and
//! load check of an extension folder, then (without `--once`) the same on
//! every save until Ctrl-C, the daemon going away, or the folder going away.
//!
//! The daemon already loads and hot-reloads `<state>/apps/local/<name>`
//! (cmux-tui-core apps/local_reload.rs: only the changed app restarts, and a
//! script that does not load while its views are open is tried in a host of
//! its own and refused, the last good one staying live). `ext dev` adds no
//! loader: it copies the package's files into that folder (only files that
//! changed, each by an atomic rename, the manifest last), waits for the
//! daemon's own reload answer (`apps-changed` with `local-reload`, or
//! `apps-reload-failed`), then mounts the app's view once (`apps-mount`; a
//! preview mount when it is not installed) to learn whether the new script
//! loads and renders, and unmounts it. The daemon says where its local
//! folder is in `apps-list` (`local_dir`).
//!
//! Before each build it asks the daemon for its capability manifest's digest
//! (`apps-capabilities {brief}`) and, when the running cmux's typed global
//! differs from the project's `cmux-app.d.ts`, writes the live one there, so
//! the types the editor checks against are the API the daemon serves.

use std::collections::{BTreeMap, BTreeSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::{Sender, channel};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use notify::event::{AccessKind, AccessMode, EventKind};
use serde_json::{Value, json};

use super::daemon::{Daemon, Stop, Wake};
use super::{DevOptions, Field as _, exit};
use crate::cli::GlobalArgs;

/// Quiet time after the last file event before a reload starts: an editor's
/// save (write, rename, chmod) and a build tool's burst become one reload.
pub(super) const DEBOUNCE: Duration = Duration::from_millis(120);

/// How long one build may run (`--build-timeout SECS` changes it): a hung
/// build stops with a build error instead of holding the loop.
pub(super) const BUILD_TIMEOUT: Duration = Duration::from_secs(120);

/// How long the daemon may take to pick up a copied change: a hang breaker only, so a busy daemon's
/// slow pickup is waited for, not reported as a failed reload.
const PICKUP_DEADLINE: Duration = Duration::from_secs(30);

/// How long the load check may take (the daemon's own trial waits 5 s): a hang breaker only, as
/// `PICKUP_DEADLINE`.
const PROBE_DEADLINE: Duration = Duration::from_secs(30);

/// Package files copied per reload (a runaway folder costs no more).
const MAX_FILES: usize = 2_000;
const MAX_BYTES: u64 = 64 << 20;

/// Bytes hashed for the folder fingerprint (the loop guard), as the daemon's.
const MAX_HASHED_BYTES: u64 = 4 << 20;

/// The marker `ext dev` leaves in each folder it makes in the local apps
/// folder: a dot file, which the daemon's fingerprint skips. `ext remove`
/// and `--remove-on-exit` delete only folders that have it.
pub(super) const MARKER: &str = ".cmux-ext-dev.json";

/// The variables that mark an agent's process (acpmux, Claude Code, Codex,
/// OpenCode, pi, any `AI_AGENT`), as `chief::caller` reads them.
const AGENT_ENV: &[&str] = &[
    "ACPMUX_SESSION_ID",
    "CMUX_AGENT_SESSION",
    "CLAUDECODE",
    "CLAUDE_CODE_ENTRYPOINT",
    "CODEX_THREAD_ID",
    "CODEX_SANDBOX",
    "OPENCODE",
    "PI_CODING_AGENT",
    "AI_AGENT",
];

/// Whether `env` is an agent's (any [`AGENT_ENV`] variable set, non-empty).
pub(super) fn agent_caller_in(env: &dyn Fn(&str) -> Option<String>) -> bool {
    AGENT_ENV.iter().any(|key| env(key).is_some_and(|value| !value.trim().is_empty()))
}

/// Whether this process runs under an agent. Tests read none: their
/// defaults must not depend on who runs `cargo test`.
#[cfg(not(test))]
pub(super) fn agent_caller() -> bool {
    agent_caller_in(&|key| std::env::var(key).ok())
}

#[cfg(test)]
pub(super) fn agent_caller() -> bool {
    false
}

/// An agent's `ext dev` leaves nothing in the person's cmux by default (Leo,
/// 2026-12-05, on a demo app an agent's `ext dev` left in his NIGHTLY's
/// sidebar for three weeks: "this isn't supposed to be on by default right?
/// why am i seeing this"): no install card, and its copy goes when the loop
/// ends. An agent still installs on purpose (Leo: "well the whole point is
/// that you're still able to sometimes"): `--install` asks on the same card a
/// person gets and keeps the copy; `--keep` keeps a preview.
pub(super) fn agent_defaults(
    options: &mut DevOptions,
    said_keep: bool,
    said_install: bool,
    agent: bool,
) {
    if !agent {
        return;
    }
    if !said_install {
        options.install = false;
    }
    if !said_keep && !said_install {
        options.remove_on_exit = true;
    }
}

/// The line an agent's preview ends with, so the way to keep it is in front
/// of the agent that may need it.
pub(super) const AGENT_KEEP_HINT: &str = "previewed only; pass --install to keep it in this app";

/// Whether `apps-list` (`data`) records `app` as installed.
pub(super) fn installed_in(data: &Value, app: &str) -> bool {
    data.field("apps").as_array().into_iter().flatten().any(|row| {
        row.field("id").as_str() == Some(app) && row.field("installed").as_bool() == Some(true)
    })
}

/// The packer every sample and first-party app is built with, embedded so an
/// extension folder outside a cmux checkout builds the same way.
const PACK_TS: &str = include_str!("../../../../cmux-app-host/tools/pack.ts");

/// Writes the packer and the SDK into `dir`; returns the SDK entry for `CMUX_EXTENSION_SDK`.
pub(super) fn write_packer(dir: &Path) -> std::io::Result<PathBuf> {
    std::fs::write(dir.join("pack.ts"), PACK_TS)?;
    for (path, text) in super::scaffold::runtime_sdk_files() {
        let file = dir.join(path);
        if let Some(parent) = file.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::write(file, text)?;
    }
    // `cmux-extension-sdk/customize`: the types of what this build lets you customize,
    // written from the same schema `cmux customize schema` prints (not committed anywhere).
    let types = dir.join("sdk/src/generated/customize.ts");
    if let Some(parent) = types.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let schema = cmux_customize::schema::Schema::current();
    std::fs::write(types, cmux_customize::schema::typescript(&schema))?;
    Ok(dir.join("sdk/src/index.ts"))
}

/// One problem with file and position where known.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(super) struct Problem {
    pub file: Option<String>,
    pub line: Option<u64>,
    pub column: Option<u64>,
    /// A JSON pointer into the manifest (manifest problems).
    pub field: Option<String>,
    pub message: String,
}

impl Problem {
    pub(super) fn message(message: impl Into<String>) -> Self {
        Self { message: message.into(), ..Self::default() }
    }

    fn in_file(file: &str, message: impl Into<String>) -> Self {
        Self { file: Some(file.to_string()), message: message.into(), ..Self::default() }
    }

    fn to_json(&self) -> Value {
        json!({
            "file": self.file, "line": self.line, "column": self.column,
            "field": self.field, "message": self.message,
        })
    }

    /// `file:line:column: field: message`, the parts that are known.
    pub(super) fn text(&self) -> String {
        let mut place = self.file.clone().unwrap_or_default();
        for n in [self.line, self.column].into_iter().flatten() {
            place.push_str(&format!(":{n}"));
        }
        if let Some(field) = self.field.as_deref().filter(|f| !f.is_empty()) {
            place = if place.is_empty() { field.to_string() } else { format!("{place} {field}") };
        }
        if place.is_empty() { self.message.clone() } else { format!("{place}: {}", self.message) }
    }
}

/// The stage a reload reached.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Phase {
    Manifest,
    Build,
    Daemon,
    Reload,
    Load,
    Done,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Phase::Manifest => "manifest",
            Phase::Build => "build",
            Phase::Daemon => "daemon",
            Phase::Reload => "reload",
            Phase::Load => "load",
            Phase::Done => "done",
        }
    }

    fn exit_code(self) -> i32 {
        match self {
            Phase::Done => exit::OK,
            Phase::Manifest => exit::MANIFEST_INVALID,
            Phase::Build => exit::BUILD_FAILED,
            Phase::Daemon => exit::NO_DAEMON,
            Phase::Reload | Phase::Load => exit::LOAD_FAILED,
        }
    }
}

/// A validated extension folder.
#[derive(Debug, Clone)]
pub(super) struct Package {
    pub dir: PathBuf,
    pub manifest: Value,
    pub id: String,
    /// The folder name under the local apps folder (the id's name).
    pub name: String,
}

const V1: &str = "cmux-app.json";
const V2: &str = "cmux-app.v2.json";

/// Validates `dir` with the validator the daemon runs (`cmux-app-manifest`),
/// reading the manifest file the daemon reads for a local folder.
pub(super) fn load_package(dir: &Path) -> Result<Package, Vec<Problem>> {
    load_package_unbuilt(dir, false)
}

/// `load_package` before a build. When `builds` (the build will run and
/// writes the main script, `build_will_run`), a `runtime.main` that does
/// not exist yet is no error: a fresh clone has `src/main.ts` and no
/// `dist/` (examples gitignore it), and the build makes it. The full check,
/// `runtime.main` included, runs again after the build.
pub(super) fn load_package_unbuilt(dir: &Path, builds: bool) -> Result<Package, Vec<Problem>> {
    let manifest_file = if dir.join(V1).is_file() {
        V1
    } else if dir.join(V2).is_file() {
        V2
    } else {
        return Err(vec![Problem {
            file: Some(V1.into()),
            ..Problem::message(format!(
                "{} has no {V1} (cmux ext new NAME makes one)",
                dir.display()
            ))
        }]);
    };
    let report = cmux_app_manifest::validate_package_file(dir, manifest_file);
    let errors: Vec<Problem> = report
        .issues
        .iter()
        .filter(|issue| issue.severity == cmux_app_manifest::Severity::Error)
        .filter(|issue| !(builds && issue.path == "/runtime/main" && issue.code == "path.missing"))
        .map(|issue| Problem {
            file: Some(manifest_file.into()),
            field: Some(if issue.path.is_empty() { "/".into() } else { issue.path.clone() }),
            ..Problem::message(format!("{} ({})", issue.message, issue.code))
        })
        .collect();
    if !errors.is_empty() {
        return Err(errors);
    }
    let Some(manifest) = report.manifest else {
        return Err(vec![Problem::message(format!("{manifest_file} did not parse"))]);
    };
    let id = manifest.field("id").as_str().unwrap_or_default().to_string();
    let field = |message: String| Problem {
        file: Some(manifest_file.into()),
        field: Some("/id".into()),
        ..Problem::message(message)
    };
    // The daemon's local folder holds only `local/` apps (catalog.rs), `local/customize` only from
    // its own folder; a published `OWNER/NAME` (publish.rs) loads as `local/NAME`.
    let name = super::publish::dev_name(&id, &manifest).map_err(|message| vec![field(message)])?;
    if name == "customize" {
        return Err(vec![field(format!(
            "local/customize is your customize folder (~/.config/{}/customize), which cmux already reloads on save; pick another name",
            cmux_config::NEXT_DIR
        ))]);
    }
    Ok(Package { dir: dir.to_path_buf(), manifest, id: format!("local/{name}"), name })
}

/// How the folder is built.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum BuildPlan {
    /// `--build CMD`, run with `sh -c` in the folder.
    Command(String),
    /// `src/main.ts` packed into `dist/main.js` by the embedded packer.
    Pack(PathBuf),
    /// Nothing to build; `note` says why when a source was skipped.
    None { note: Option<String> },
}

/// The plan for `pkg`: `--build`, else the packer when the main script is
/// built from `src/main.ts` and `bun` is at `bun`, else nothing.
pub(super) fn build_plan(pkg: &Package, command: Option<&str>, bun: Option<&Path>) -> BuildPlan {
    plan_for(&pkg.dir, command, bun)
}

/// Whether `build_plan` will run a build for the folder `dir`: what lets
/// the check before it skip the main script the build writes.
pub(super) fn build_will_run(dir: &Path, command: Option<&str>, bun: Option<&Path>) -> bool {
    !matches!(plan_for(dir, command, bun), BuildPlan::None { .. })
}

fn plan_for(dir: &Path, command: Option<&str>, bun: Option<&Path>) -> BuildPlan {
    if let Some(command) = command {
        return BuildPlan::Command(command.to_string());
    }
    if !dir.join("src/main.ts").is_file() {
        return BuildPlan::None { note: None };
    }
    match bun {
        Some(bun) => BuildPlan::Pack(bun.to_path_buf()),
        None => BuildPlan::None {
            note: Some("bun is not on PATH: the main script is loaded as it is".into()),
        },
    }
}

/// Runs `plan`, stopped after `deadline`; the problems carry file:line from
/// the tool's output.
pub(super) fn build(
    pkg: &Package,
    plan: &BuildPlan,
    deadline: Duration,
) -> Result<(), Vec<Problem>> {
    let output = match plan {
        BuildPlan::None { .. } => return Ok(()),
        BuildPlan::Command(command) => {
            let mut sh = Command::new("sh");
            sh.arg("-c").arg(command).current_dir(&pkg.dir);
            run_bounded(sh, deadline)
        }
        BuildPlan::Pack(bun) => {
            let packer = tempfile::Builder::new()
                .prefix("cmux-ext-pack")
                .tempdir()
                .and_then(|dir| write_packer(dir.path()).map(|sdk| (dir, sdk)));
            let (packer, sdk) =
                packer.map_err(|e| vec![Problem::message(format!("packer: {e}"))])?;
            let mut pack = Command::new(bun);
            pack.arg(packer.path().join("pack.ts"))
                .arg(&pkg.dir)
                .current_dir(&pkg.dir)
                .env("CMUX_EXTENSION_SDK", sdk);
            run_bounded(pack, deadline)
        }
    };
    let output = match output {
        Ok(Some(output)) => output,
        Ok(None) => {
            return Err(vec![Problem::message(format!(
                "the build ran past {}s and was stopped (--build-timeout SECS allows longer)",
                deadline.as_secs()
            ))]);
        }
        Err(e) => return Err(vec![Problem::message(format!("the build did not start: {e}"))]),
    };
    if output.status.success() {
        return Ok(());
    }
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    Err(build_problems(&text, &pkg.dir))
}

/// One build step's output, or `None` when it ran past `deadline`: then its
/// process group (the step and anything it started) is killed. The step runs
/// in a group of its own, so nothing else is signalled.
fn run_bounded(
    mut command: Command,
    deadline: Duration,
) -> std::io::Result<Option<std::process::Output>> {
    use std::io::Read;
    use std::os::unix::process::CommandExt;
    use std::process::Stdio;
    use wait_timeout::ChildExt;

    command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).process_group(0);
    let mut child = command.spawn()?;
    // Both pipes drain while the step runs, so a chatty build never blocks
    // on a full pipe.
    let (sender, receiver) = channel::<(bool, Vec<u8>)>();
    let readers = [
        child.stdout.take().map(|p| (true, Box::new(p) as Box<dyn Read + Send>)),
        child.stderr.take().map(|p| (false, Box::new(p) as Box<dyn Read + Send>)),
    ];
    let mut pending = 0_u8;
    for (is_stdout, mut pipe) in readers.into_iter().flatten() {
        pending = pending.saturating_add(1);
        let sender = sender.clone();
        std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = pipe.read_to_end(&mut bytes);
            let _ = sender.send((is_stdout, bytes));
        });
    }
    drop(sender);
    let status = match child.wait_timeout(deadline)? {
        Some(status) => Some(status),
        None => {
            if let Ok(group) = libc::pid_t::try_from(child.id()) {
                // SAFETY: `group` is the process group this call made for
                // the child it spawned (`process_group(0)`).
                unsafe {
                    libc::killpg(group, libc::SIGKILL);
                }
            }
            let _ = child.kill();
            let _ = child.wait();
            None
        }
    };
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let started = Instant::now();
    while pending > 0 {
        // A process that left the group may hold a pipe open: wait a moment.
        let left = Duration::from_secs(2).saturating_sub(started.elapsed());
        let Ok((is_stdout, bytes)) = receiver.recv_timeout(left) else { break };
        if is_stdout {
            stdout = bytes;
        } else {
            stderr = bytes;
        }
        pending = pending.saturating_sub(1);
    }
    Ok(status.map(|status| std::process::Output { status, stdout, stderr }))
}

/// The build output's errors with their positions (`path:line[:column]`);
/// the output's last lines when it names none.
pub(super) fn build_problems(text: &str, dir: &Path) -> Vec<Problem> {
    let mut problems = Vec::new();
    let mut message: Option<String> = None;
    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(rest) =
            trimmed.strip_prefix("error:").or_else(|| trimmed.strip_prefix("Error:"))
        {
            message = Some(rest.trim().to_string());
        }
        if let Some((file, line_no, column, end)) = position(trimmed) {
            // `path:1:9: message` names its message after the position;
            // `at path:1:9` follows the `error:` line that names it.
            let rest = trimmed.get(end..).unwrap_or("").trim_start_matches(':').trim();
            let rest = rest.trim_start_matches("error:").trim();
            let rest = (!rest.is_empty()).then(|| rest.to_string());
            problems.push(Problem {
                file: Some(relative(&file, dir)),
                line: Some(line_no),
                column,
                field: None,
                message: rest.or_else(|| message.clone()).unwrap_or_else(|| "build error".into()),
            });
        }
    }
    if problems.is_empty() {
        let tail: Vec<&str> = text.lines().rev().take(20).collect();
        let tail: Vec<&str> = tail.into_iter().rev().collect();
        problems.push(Problem::message(if tail.is_empty() {
            "the build failed with no output".to_string()
        } else {
            tail.join("\n")
        }));
    }
    problems
}

/// The first `file.ext:line[:column]` in `text` (js, ts, mjs, json), and
/// where it ends in `text`.
pub(super) fn position(text: &str) -> Option<(String, u64, Option<u64>, usize)> {
    let pattern = regex::Regex::new(
        r"((?:[A-Za-z]:)?[A-Za-z0-9_./@~-]*\.(?:m?[jt]sx?|json)):(\d+)(?::(\d+))?",
    )
    .ok()?;
    let captures = pattern.captures(text)?;
    let file = captures.get(1)?.as_str().to_string();
    let line = captures.get(2)?.as_str().parse().ok()?;
    let column = captures.get(3).and_then(|c| c.as_str().parse().ok());
    Some((file, line, column, captures.get(0)?.end()))
}

fn relative(file: &str, dir: &Path) -> String {
    let path = Path::new(file);
    let canonical = dir.canonicalize().unwrap_or_else(|_| dir.to_path_buf());
    path.strip_prefix(dir)
        .or_else(|_| path.strip_prefix(&canonical))
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| file.to_string())
}

/// A load error (`init: main.js:2:12 SyntaxError ...`) as a problem.
pub(super) fn load_problem(reason: &str) -> Problem {
    let reason = reason.strip_prefix("init: ").unwrap_or(reason);
    match position(reason) {
        Some((file, line, column, _)) => Problem {
            file: Some(file),
            line: Some(line),
            column,
            field: None,
            message: reason.to_string(),
        },
        None => Problem::message(reason),
    }
}

/// Whether a name in the folder is skipped by the watch, the sync and the
/// fingerprint: dot files (editor swaps, the packer's wrapper), backups and
/// node_modules (the daemon's fingerprint skips the same).
pub(super) fn skipped(name: &str) -> bool {
    name.starts_with('.') || name.ends_with('~') || name == "node_modules"
}

/// Every file under `dir` (relative), skipped names left out.
fn walk(dir: &Path, rel: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir.join(rel)) else { return };
    let mut entries: Vec<_> = entries.flatten().collect();
    entries.sort_by_key(std::fs::DirEntry::file_name);
    for entry in entries {
        if out.len() > MAX_FILES {
            return;
        }
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if skipped(&name) {
            continue;
        }
        let path = rel.join(&*name);
        match entry.file_type() {
            Ok(kind) if kind.is_dir() => walk(dir, &path, out),
            // A link is listed too: `package_files` refuses it by name.
            Ok(kind) if kind.is_file() || kind.is_symlink() => out.push(path),
            _ => {}
        }
    }
}

/// The files the daemon needs: the manifest files, the manifest's `files`
/// (a folder entry is everything in it), its main script, catalog, icon and
/// strings. With no `files`, everything but the sources (`src/`, `*.ts`).
/// A symbolic link, or a path out of the folder, is refused by name: the
/// copy in the state folder holds the folder's own files only.
pub(super) fn package_files(pkg: &Package) -> Result<Vec<PathBuf>, Problem> {
    let mut set: BTreeSet<PathBuf> = BTreeSet::new();
    let mut refused: Option<Problem> = None;
    let mut add = |entry: &str| {
        let entry = entry.trim_end_matches('/');
        if let Some(problem) = outside_or_linked(&pkg.dir, Path::new(entry)) {
            refused.get_or_insert(problem);
            return;
        }
        let path = pkg.dir.join(entry);
        if path.is_dir() {
            let mut found = Vec::new();
            walk(&pkg.dir, Path::new(entry), &mut found);
            set.extend(found);
        } else if path.is_file() {
            set.insert(PathBuf::from(entry));
        }
    };
    for file in [V1, V2] {
        add(file);
    }
    let manifest = &pkg.manifest;
    match manifest.get("files").and_then(Value::as_array) {
        Some(files) => files.iter().filter_map(Value::as_str).for_each(&mut add),
        None => {
            let mut found = Vec::new();
            walk(&pkg.dir, Path::new(""), &mut found);
            for path in found {
                let source = path.starts_with("src")
                    || path.extension().is_some_and(|e| e == "ts" || e == "tsx");
                if !source {
                    add(&path.to_string_lossy());
                }
            }
        }
    }
    for pointer in ["/runtime/main", "/catalog", "/icon", "/strings"] {
        if let Some(entry) = manifest.pointer(pointer).and_then(Value::as_str) {
            add(entry);
        }
    }
    if let Some(problem) = refused {
        return Err(problem);
    }
    // A folder entry's walk lists links inside it.
    if let Some(problem) = set.iter().find_map(|rel| outside_or_linked(&pkg.dir, rel)) {
        return Err(problem);
    }
    Ok(set.into_iter().collect())
}

/// Why `rel` may not be copied from `dir`: it leaves the folder (absolute,
/// `..`), or it or a folder on its way is a symbolic link.
fn outside_or_linked(dir: &Path, rel: &Path) -> Option<Problem> {
    use std::path::Component;
    let mut at = dir.to_path_buf();
    for part in rel.components() {
        match part {
            Component::Normal(name) => at.push(name),
            Component::CurDir => continue,
            _ => {
                return Some(Problem::in_file(
                    &rel.to_string_lossy(),
                    "outside the extension folder; list files inside it",
                ));
            }
        }
        if std::fs::symlink_metadata(&at).is_ok_and(|meta| meta.file_type().is_symlink()) {
            return Some(Problem::in_file(
                &rel.to_string_lossy(),
                format!(
                    "a symbolic link (to {}); copy the file into the extension folder",
                    std::fs::read_link(&at).unwrap_or_default().display()
                ),
            ));
        }
    }
    None
}

/// Copies `pkg`'s files into `target`, changed files only, each written to a
/// dot file and renamed into place, the manifests last; removes files the
/// package no longer has. `Ok(true)` when anything changed.
pub(super) fn sync(pkg: &Package, target: &Path) -> Result<bool, Problem> {
    let io = |what: &str, path: &Path, e: std::io::Error| {
        Problem::message(format!("{what} {}: {e}", path.display()))
    };
    claim(pkg, target)?;
    let mut files = package_files(pkg)?;
    if files.len() > MAX_FILES {
        return Err(Problem::message(format!("the package has more than {MAX_FILES} files")));
    }
    // Manifests last: the daemon may read between two renames, and a new
    // manifest naming a script must not land before the script.
    files.sort_by_key(|path| path == Path::new(V1) || path == Path::new(V2));
    let mut changed = false;
    let mut total = 0u64;
    for rel in &files {
        let from = pkg.dir.join(rel);
        let bytes = std::fs::read(&from).map_err(|e| io("cannot read", &from, e))?;
        let bytes = super::publish::as_loaded(pkg, rel, bytes);
        total += bytes.len() as u64;
        if total > MAX_BYTES {
            return Err(Problem::message(format!("the package is over {} MiB", MAX_BYTES >> 20)));
        }
        let to = target.join(rel);
        if std::fs::read(&to).is_ok_and(|old| old == bytes) {
            continue;
        }
        let parent = to.parent().unwrap_or(target);
        std::fs::create_dir_all(parent).map_err(|e| io("cannot create", parent, e))?;
        let name = to.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let staged = parent.join(format!(".{name}.ext-dev-{}", std::process::id()));
        std::fs::write(&staged, &bytes).map_err(|e| io("cannot write", &staged, e))?;
        std::fs::rename(&staged, &to).map_err(|e| io("cannot write", &to, e))?;
        changed = true;
    }
    let keep: BTreeSet<&PathBuf> = files.iter().collect();
    let mut present = Vec::new();
    walk(target, Path::new(""), &mut present);
    for rel in present.iter().filter(|rel| !keep.contains(rel)) {
        let path = target.join(rel);
        std::fs::remove_file(&path).map_err(|e| io("cannot remove", &path, e))?;
        changed = true;
    }
    Ok(changed)
}

/// Makes `target` this folder's, or refuses one `ext dev` did not make (or
/// made for another folder). A copy `ext add` made (its marker records where it
/// came from) is not one being developed: this folder takes it over, and the
/// answer is the one line that says so and how to go back (cmux-power-mode
/// FEEDBACK.md 3: `ext shot` and `ext dev` refused an added extension's own
/// source folder until `ext remove`).
pub(super) fn claim(pkg: &Package, target: &Path) -> Result<Option<String>, Problem> {
    let source = pkg.dir.canonicalize().unwrap_or_else(|_| pkg.dir.clone());
    let marker = target.join(MARKER);
    let write_marker = || {
        let body = json!({ "source": source, "app": pkg.id }).to_string();
        std::fs::write(&marker, body)
            .map_err(|e| Problem::message(format!("cannot write {}: {e}", marker.display())))
    };
    if target.exists() {
        let Ok(raw) = std::fs::read(&marker) else {
            return Err(Problem::message(format!(
                "{} is already there and cmux ext dev did not make it; move it away or rename this extension's id",
                target.display()
            )));
        };
        let body = serde_json::from_slice::<Value>(&raw).ok();
        let owner = body.as_ref().and_then(|v| v.field("source").as_str()).map(PathBuf::from);
        if owner.as_deref() == Some(source.as_path()) {
            return Ok(None);
        }
        let added_from = body
            .as_ref()
            .map(|v| v.field("origin"))
            .filter(|origin| origin.is_object())
            .map(|origin| origin.field("url").as_str().unwrap_or("its repository").to_owned());
        if let Some(url) = added_from {
            write_marker()?;
            return Ok(Some(format!(
                "{id} was added from {url}; it now loads from {dir} (to go back: cmux ext remove {id}, then cmux ext add {url})",
                id = pkg.id,
                dir = source.display(),
            )));
        }
        return Err(Problem::message(format!(
            "{} is being developed from {}; stop that one, or `cmux ext remove {}` first",
            pkg.id,
            owner.map(|p| p.display().to_string()).unwrap_or_else(|| "another folder".into()),
            pkg.id
        )));
    }
    std::fs::create_dir_all(target)
        .map_err(|e| Problem::message(format!("cannot create {}: {e}", target.display())))?;
    write_marker()?;
    Ok(None)
}

/// Removes a folder `ext dev` made (it has the marker); `Ok(false)` when
/// there is none.
pub(super) fn remove_made_folder(target: &Path) -> Result<bool, String> {
    if !target.exists() {
        return Ok(false);
    }
    if !target.join(MARKER).is_file() {
        return Err(format!(
            "{} was not made by cmux ext dev; remove the app with `cmux apps remove`",
            target.display()
        ));
    }
    std::fs::remove_dir_all(target)
        .map_err(|e| format!("cannot remove {}: {e}", target.display()))?;
    Ok(true)
}

/// The contents of every file under `dir` (skipped names left out), hashed:
/// a burst that leaves this unchanged since the last reload (the build's own
/// output, a save of the same text) reloads nothing.
pub(super) fn fingerprint(dir: &Path) -> u64 {
    let mut files = Vec::new();
    walk(dir, Path::new(""), &mut files);
    let mut hasher = DefaultHasher::new();
    let mut budget = MAX_HASHED_BYTES;
    for rel in files {
        let path = dir.join(&rel);
        let Ok(meta) = std::fs::metadata(&path) else { continue };
        (&rel, meta.len()).hash(&mut hasher);
        match budget.checked_sub(meta.len()) {
            Some(rest) => {
                budget = rest;
                std::fs::read(&path).unwrap_or_default().hash(&mut hasher);
            }
            None => meta.modified().ok().hash(&mut hasher),
        }
    }
    hasher.finish()
}

/// The typed app global in an extension folder (`cmux ext new` writes it).
pub(super) const TYPES_FILE: &str = "cmux-app.d.ts";

/// Writes `types` to `dir/cmux-app.d.ts` when the folder uses the types (the
/// file is there, or a `src/` folder) and the text differs; by an atomic
/// rename. `Ok(true)` when it wrote.
pub(super) fn write_types(dir: &Path, types: &str) -> std::io::Result<bool> {
    let path = dir.join(TYPES_FILE);
    let current = std::fs::read_to_string(&path).ok();
    if current.is_none() && !dir.join("src").is_dir() {
        return Ok(false);
    }
    if current.as_deref() == Some(types) {
        return Ok(false);
    }
    // A dot name: the watch and the fingerprint skip it.
    let staged = dir.join(format!(".{TYPES_FILE}.cmux-ext-dev"));
    std::fs::write(&staged, types)?;
    std::fs::rename(&staged, &path)?;
    Ok(true)
}

/// The page Cmd-T draws, from the settings file the app reads
/// (`tabs.newTabApp`, `tabs.nativeNewTabPage`; Swift `NewTabAppSetting`).
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct NewTabPick {
    /// The app named in `tabs.newTabApp`; None when unset.
    pub app: Option<String>,
    /// `tabs.nativeNewTabPage` is on: that page never draws an extension.
    pub native: bool,
}

impl NewTabPick {
    /// The pick in the settings file (`cmux_config::config_path`); a missing
    /// or unreadable file is the defaults: cmux's own page.
    pub(super) fn read() -> Self {
        std::fs::read_to_string(cmux_config::config_path())
            .map_or_else(|_| Self::default(), |t| Self::of(&t))
    }

    pub(super) fn of(text: &str) -> Self {
        let Ok(root) = cmux_config::jsonc::parse(text) else { return Self::default() };
        let at = |key: &str| cmux_config::value::value_at(&root, &["tabs", key]).cloned();
        Self {
            app: at("newTabApp").and_then(|v| v.as_str().map(str::to_owned)),
            native: at("nativeNewTabPage").and_then(|v| v.as_bool()) == Some(true),
        }
    }

    /// Why `id`'s New Tab page is not the one Cmd-T draws, with the step that
    /// makes it so; None when it is.
    pub(super) fn not_shown(&self, id: &str) -> Option<String> {
        if self.native {
            return Some(format!(
                "the native New Tab page is on, which draws no extension: cmux settings set tabs.nativeNewTabPage false{}",
                if self.app.as_deref() == Some(id) {
                    String::new()
                } else {
                    format!(" and cmux settings set tabs.newTabApp {id}")
                }
            ));
        }
        match self.app.as_deref() {
            Some(app) if app == id => None,
            Some(app) => {
                Some(format!("tabs.newTabApp names {app}: cmux settings set tabs.newTabApp {id}"))
            }
            None => Some(format!(
                "tabs.newTabApp is unset, so cmux draws its own page: cmux settings set tabs.newTabApp {id}"
            )),
        }
    }
}

/// Where each contribution shows, from the manifest. `shown` is the app's
/// record (installed, on, not hidden); a New Tab view also needs the
/// person's pick (`new_tab`), so it is never reported as shown without it.
pub(super) fn placements(
    manifest: &Value,
    id: &str,
    shown: bool,
    new_tab: &NewTabPick,
) -> Vec<Value> {
    let Some(implements) = manifest.get("implements").and_then(Value::as_object) else {
        return Vec::new();
    };
    implements
        .iter()
        .map(|(interface, entry)| {
            let place = match interface.as_str() {
                "cmux.section/1" => {
                    match entry.pointer("/options/defaultRegion").and_then(Value::as_str) {
                        Some(region) => format!("sidebar, {region} region"),
                        None => "sidebar".into(),
                    }
                }
                "cmux.session.info.section/1" => "the agent pane's Session Info".into(),
                "cmux.pane/1" => "a tab (Open in the Command Palette)".into(),
                "cmux.newtab/1" => {
                    "over the New Tab composer, once you pick it (cmux settings set tabs.newTabApp <id>)"
                        .into()
                }
                "cmux.widget/1" => "a widget the person adds from Edit Widgets > Add Widget (New Tab page or sidebar)".into(),
                "cmux.sidebar.rows/1" => "workspace rows in the sidebar".into(),
                "cmux.composer.command/1" => "the agent chat composer's / menu".into(),
                "cmux.composer.mention/1" => "the agent chat composer's @ completions".into(),
                "cmux.composer.chip/1" => "the agent chat composer's context chips".into(),
                "cmux.chat.widget/1" => {
                    match entry.pointer("/options/tools").and_then(Value::as_array) {
                        Some(tools) if !tools.is_empty() => format!(
                            "the agent chat, under tool calls named {}",
                            tools.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", ")
                        ),
                        _ => "the agent chat, for widget parts that name this extension".into(),
                    }
                }
                other => other.to_string(),
            };
            let held = (interface == "cmux.newtab/1").then(|| new_tab.not_shown(id)).flatten();
            json!({ "interface": interface, "where": place, "shown": shown && held.is_none(), "why": held })
        })
        .collect()
}

/// The web panes (`render: web`) of `manifest` as the daemon hosts them: its
/// record's `web_pages`. A page the manifest declares that the daemon does
/// not list is a load problem (a daemon older than web panes, or a page its
/// rules refused), so `--once` fails instead of reporting a pane that never
/// opens.
pub(super) fn web_check(manifest: &Value, record: Option<&Value>) -> Result<Vec<Value>, Problem> {
    let served: Vec<Value> = record
        .and_then(|r| r.get("web_pages"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    for page in cmux_app_manifest::web_pages(manifest) {
        if !served.iter().any(|s| s.field("interface").as_str() == Some(page.interface.as_str())) {
            return Err(Problem {
                field: Some(format!("/implements/{}/web", page.interface.replace('/', "~1"))),
                ..Problem::message(format!(
                    "cmux does not host the web page of {} ({}/{}); run `cmux version` to compare the CLI and the daemon",
                    page.interface, page.root, page.entry
                ))
            });
        }
    }
    Ok(served)
}

/// The context the load check mounts `interface` with: a widget mounts as a tile of its default
/// size in the first place it goes (the daemon builds the rest of its context); anything else
/// renders with no context.
pub(super) fn probe_context(manifest: &Value, interface: &str) -> Value {
    if interface != "cmux.widget/1" {
        return json!({});
    }
    let options = manifest.pointer("/implements/cmux.widget~11/options");
    let sizes: Vec<&str> = options
        .and_then(|o| o.get("sizes"))
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let default = options
        .and_then(|o| o.get("defaultSize"))
        .and_then(Value::as_str)
        .or_else(|| sizes.first().copied())
        .unwrap_or("small");
    // The place first (New Tab unless the widget goes only in the sidebar), then a size it takes:
    // the sidebar holds small and medium.
    let newtab = widget_in_newtab(options);
    let (place, size) = if newtab {
        ("newtab", default)
    } else if default != "large" {
        ("sidebar", default)
    } else {
        ("sidebar", sizes.iter().copied().find(|s| *s != "large").unwrap_or("small"))
    };
    json!({ "place": place, "size": size, "instance": "ext-dev-probe" })
}

/// Whether a widget's options let it go on the New Tab page (no `places`: it does).
fn widget_in_newtab(options: Option<&Value>) -> bool {
    let places = options.and_then(|o| o.get("places")).and_then(Value::as_array);
    places.is_none_or(|list| list.iter().any(|p| p == "newtab"))
}

/// Every size a widget declares (`options.sizes`; none: the probe's one) with a context a
/// place takes it in: `ext shot --record` renders each, so review checks them all. A size no
/// place holds (large, for a sidebar-only widget) is left out.
pub(super) fn widget_sizes(manifest: &Value) -> Vec<(String, Value)> {
    let options = manifest.pointer("/implements/cmux.widget~11/options");
    let declared: Vec<String> = options
        .and_then(|o| o.get("sizes"))
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_string).collect())
        .unwrap_or_default();
    if declared.is_empty() {
        let context = probe_context(manifest, "cmux.widget/1");
        let size = context.get("size").and_then(Value::as_str).unwrap_or("small").to_string();
        return vec![(size, context)];
    }
    let newtab = widget_in_newtab(options);
    let mut out: Vec<(String, Value)> = Vec::new();
    for size in declared {
        if out.iter().any(|(seen, _)| *seen == size) {
            continue;
        }
        let place = if newtab {
            "newtab"
        } else if size != "large" {
            "sidebar"
        } else {
            continue;
        };
        let context = json!({ "place": place, "size": size, "instance": "ext-dev-probe" });
        out.push((size, context));
    }
    out
}

/// The interfaces that draw a view (a scene): the load check mounts these first.
const VIEWS: [&str; 5] = [
    "cmux.section/1",
    "cmux.pane/1",
    "cmux.session.info.section/1",
    "cmux.newtab/1",
    "cmux.widget/1",
];

/// The interface the load check mounts: a view that renders with no context, else any
/// export (an opener, a mention) so its script still loads.
pub(super) fn probe_interface(manifest: &Value) -> Option<String> {
    let implements = manifest.get("implements")?.as_object()?;
    let has_export = |name: &str| implements.get(name).and_then(|e| e.get("export")).is_some();
    view_interface(manifest).or_else(|| implements.keys().find(|name| has_export(name)).cloned())
}

/// The view interface the extension draws, or `None` when it draws no view (an opener, a
/// command): only a drawn view has scenes to record and check.
pub(super) fn view_interface(manifest: &Value) -> Option<String> {
    let implements = manifest.get("implements")?.as_object()?;
    let has_export = |name: &str| implements.get(name).and_then(|e| e.get("export")).is_some();
    VIEWS.iter().find(|name| has_export(name)).map(|name| name.to_string())
}

/// One reload's result (`--once --json` prints it).
#[derive(Debug, Clone)]
pub(super) struct Outcome {
    pub phase: Phase,
    pub errors: Vec<Problem>,
    pub app: Option<String>,
    pub folder: Option<PathBuf>,
    pub build: Option<&'static str>,
    pub build_note: Option<String>,
    pub build_ms: Option<u128>,
    pub reload_ms: Option<u128>,
    pub changed: bool,
    pub installed: Option<bool>,
    pub placed: Vec<Value>,
    pub probe: Option<String>,
    /// The outline of the probe's first scene (`scene.rs`): what the view rendered.
    pub scene: Vec<String>,
    /// The design check of that scene (`design.rs`): warnings, never a failed load.
    pub design: Vec<super::design::Finding>,
    /// The scenes' ops as the probe drew them, each by its name in a recorded file
    /// (`cmux.widget/1 small` for a widget, the interface for the rest): what
    /// `ext shot --record` writes to `preview/scenes.json`. The first is the probe's;
    /// with [`Session::every_size`] a widget's other declared sizes follow.
    pub recorded: Vec<(String, Value)>,
    pub logs: Vec<Value>,
    pub next: Option<String>,
    /// The line that says this folder took over a copy `ext add` made ([`claim`]).
    pub switched: Option<String>,
    /// `ext shot --no-reload`: the running instance, not reloaded ([`Session::running`]).
    pub live: bool,
    /// Ctrl-C ended the reload.
    pub interrupted: bool,
    /// `cmux-app.d.ts` was rewritten from the running cmux (API version).
    pub types_updated: Option<String>,
    /// The web panes (`render: web`) the daemon hosts for the app (its
    /// record's `web_pages`): `{interface, root, entry, symbol}` each.
    pub web: Vec<Value>,
}

impl Outcome {
    pub(super) fn new(phase: Phase) -> Self {
        Self {
            phase,
            errors: Vec::new(),
            app: None,
            folder: None,
            build: None,
            build_note: None,
            build_ms: None,
            reload_ms: None,
            changed: false,
            installed: None,
            placed: Vec::new(),
            probe: None,
            scene: Vec::new(),
            design: Vec::new(),
            recorded: Vec::new(),
            logs: Vec::new(),
            next: None,
            switched: None,
            live: false,
            interrupted: false,
            types_updated: None,
            web: Vec::new(),
        }
    }

    pub(super) fn failed(mut self, phase: Phase, errors: Vec<Problem>) -> Self {
        self.phase = phase;
        self.errors = errors;
        self
    }

    pub(super) fn ok(&self) -> bool {
        self.phase == Phase::Done
    }

    /// The exit code: the phase that failed, or 130 after Ctrl-C.
    pub(super) fn exit_code(&self) -> i32 {
        if self.interrupted { exit::INTERRUPTED } else { self.phase.exit_code() }
    }

    pub(super) fn to_json(&self, dir: &Path) -> Value {
        json!({
            "ok": self.ok(),
            "phase": self.phase.name(),
            "exitCode": self.exit_code(),
            "app": self.app,
            "dir": dir,
            "installedAt": self.folder,
            "errors": self.errors.iter().map(Problem::to_json).collect::<Vec<_>>(),
            "build": self.build,
            "buildNote": self.build_note,
            "buildMs": self.build_ms,
            "reloadMs": self.reload_ms,
            "changed": self.changed,
            "installed": self.installed,
            "placed": self.placed,
            "probe": self.probe,
            "scene": self.scene,
            "design": self.design.iter().map(super::design::Finding::to_json).collect::<Vec<_>>(),
            "logs": self.logs,
            "next": self.next,
            "switched": self.switched,
            "live": self.live,
            "typesUpdated": self.types_updated,
            "web": self.web,
        })
    }

    /// The one line `ext dev` prints for a reload, after the line that says this folder took
    /// over an added copy, when it did.
    pub(super) fn line(&self) -> String {
        match &self.switched {
            Some(switched) => format!("{switched}\n{}", self.reload_line()),
            None => self.reload_line(),
        }
    }

    fn reload_line(&self) -> String {
        let errors = || {
            let mut text = String::new();
            for problem in &self.errors {
                text.push_str("\n  ");
                text.push_str(&problem.text().replace('\n', "\n  "));
            }
            text
        };
        match self.phase {
            Phase::Done if self.live => {
                let mut line = "the running instance, not reloaded (its live state)".to_string();
                if self.installed == Some(false) {
                    line.push_str(", a preview (not installed)");
                }
                line
            }
            Phase::Done if !self.changed && self.reload_ms.is_none() => {
                "no change to the files cmux loads".into()
            }
            Phase::Done => {
                let mut line = match self.reload_ms {
                    Some(ms) => format!("reloaded in {ms} ms"),
                    None => "reloaded".into(),
                };
                if let Some(ms) = self.build_ms {
                    line.push_str(&format!(" (build {ms} ms)"));
                }
                if self.installed == Some(false) {
                    line.push_str(", as a preview (not installed)");
                }
                if !self.web.is_empty() {
                    let count = self.web.len();
                    line.push_str(&format!(
                        "; {count} web pane{} reloads in place",
                        if count == 1 { "" } else { "s" }
                    ));
                }
                if let Some(version) = &self.types_updated {
                    line.push_str(&format!("; {TYPES_FILE} now matches this cmux (API {version})"));
                }
                if !self.design.is_empty() {
                    let count = self.design.len();
                    line.push_str(&format!(
                        "; {count} design warning{}:",
                        if count == 1 { "" } else { "s" }
                    ));
                    for text in super::design::lines(&self.design) {
                        line.push_str("\n  ");
                        line.push_str(&text.replace('\n', "\n  "));
                    }
                }
                line
            }
            Phase::Manifest => format!("manifest invalid:{}", errors()),
            Phase::Build => format!("build failed:{}", errors()),
            Phase::Daemon => format!("cmux is not reachable:{}", errors()),
            Phase::Reload => format!("not reloaded:{}", errors()),
            Phase::Load => {
                format!("load failed (the last good version stays live):{}", errors())
            }
        }
    }
}

/// The loop's state across reloads.
pub(super) struct Session {
    pub dir: PathBuf,
    pub build: Option<String>,
    pub bun: Option<PathBuf>,
    pub build_timeout: Duration,
    pub daemon: Daemon,
    local_dir: Option<PathBuf>,
    followed: BTreeSet<String>,
    probes: u64,
    /// The last reload's folder and id (for the exit message).
    pub last: Option<(String, PathBuf)>,
    /// The folder's fingerprint right after the last build: what that
    /// reload loaded (its own build output included).
    pub built_print: Option<u64>,
    /// The daemon's types digest the project's `cmux-app.d.ts` was last
    /// checked against: the whole manifest is fetched only when it moves.
    types_digest: Option<String>,
    /// Render a widget at each declared size, not only the probe's (`ext shot --record`).
    pub every_size: bool,
}

impl Session {
    pub(super) fn new(dir: PathBuf, options: &DevOptions, daemon: Daemon) -> Self {
        Self {
            dir,
            build: options.build.clone(),
            bun: options.bun.clone(),
            build_timeout: options.build_timeout,
            daemon,
            local_dir: None,
            followed: BTreeSet::new(),
            probes: 0,
            last: None,
            built_print: None,
            types_digest: None,
            every_size: options.every_size,
        }
    }

    /// Hot reload of the API itself: when the running cmux's typed global
    /// (`apps-capabilities`) differs from the project's `cmux-app.d.ts`,
    /// writes the live one. Checked on start and whenever the daemon's
    /// digest moves; an older daemon without the manifest changes nothing.
    /// Returns the API version when it wrote the file.
    fn refresh_types(&mut self) -> Option<String> {
        let brief =
            self.daemon.call(json!({ "cmd": "apps-capabilities", "brief": true })).ok()?.ok()?;
        let digest = brief.field("typesDigest").as_str()?.to_string();
        if self.types_digest.as_deref() == Some(digest.as_str()) {
            return None;
        }
        let manifest = self.daemon.call(json!({ "cmd": "apps-capabilities" })).ok()?.ok()?;
        let types = manifest.field("types").as_str()?;
        let version = manifest.field("apiVersion").as_str().unwrap_or_default().to_string();
        let wrote = write_types(&self.dir, types).ok()?;
        self.types_digest = Some(digest);
        wrote.then_some(version)
    }

    /// Validate, build, copy, wait for the daemon's reload, check the load.
    /// `probe_unchanged`: check the load even when no file changed
    /// (`--once`, and the first reload).
    pub(super) fn reload(&mut self, probe_unchanged: bool) -> Outcome {
        let mut outcome = Outcome::new(Phase::Manifest);
        self.built_print = None;
        // A fresh clone has no built main script yet: the build makes it, and
        // the full check below runs after the build.
        let builds = build_will_run(&self.dir, self.build.as_deref(), self.bun.as_deref());
        let pkg = match load_package_unbuilt(&self.dir, builds) {
            Ok(pkg) => pkg,
            Err(errors) => return outcome.failed(Phase::Manifest, errors),
        };
        outcome.app = Some(pkg.id.clone());
        // Before the build, so the build checks against the live API and the
        // fingerprint below includes the rewritten file (no second reload).
        outcome.types_updated = self.refresh_types();
        let plan = build_plan(&pkg, self.build.as_deref(), self.bun.as_deref());
        outcome.build = match &plan {
            BuildPlan::Command(_) => Some("command"),
            BuildPlan::Pack(_) => Some("pack"),
            BuildPlan::None { note } => {
                outcome.build_note = note.clone();
                None
            }
        };
        let started = Instant::now();
        if let Err(errors) = build(&pkg, &plan, self.build_timeout) {
            return outcome.failed(Phase::Build, errors);
        }
        if outcome.build.is_some() {
            outcome.build_ms = Some(started.elapsed().as_millis());
        }
        // The build may have rewritten the manifest or the script.
        let pkg = match load_package(&self.dir) {
            Ok(pkg) => pkg,
            Err(errors) => return outcome.failed(Phase::Manifest, errors),
        };
        self.built_print = Some(fingerprint(&self.dir));
        let gone = |mut outcome: Outcome, stop: Stop| {
            let message = match stop {
                Stop::Gone => "the cmux daemon closed the connection",
                Stop::Interrupted => "interrupted",
                Stop::Timeout => "the cmux daemon did not answer",
            };
            outcome.interrupted = stop == Stop::Interrupted;
            outcome.failed(Phase::Daemon, vec![Problem::message(message)])
        };
        let (local_dir, record) = match self.list(&pkg.id) {
            Ok(found) => found,
            Err(Ok(message)) => {
                return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
            }
            Err(Err(stop)) => return gone(outcome, stop),
        };
        if let Err(stop) = self.follow(&pkg.id) {
            return gone(outcome, stop);
        }
        let target = local_dir.join(&pkg.name);
        outcome.folder = Some(target.clone());
        self.last = Some((pkg.id.clone(), target.clone()));
        if let Some(stop) = self.daemon.drain() {
            return gone(outcome, stop);
        }
        let _ = self.daemon.take_logs();
        let synced = Instant::now();
        outcome.switched = match claim(&pkg, &target) {
            Ok(switched) => switched,
            Err(problem) => return outcome.failed(Phase::Reload, vec![problem]),
        };
        outcome.changed = match sync(&pkg, &target) {
            Ok(changed) => changed,
            Err(problem) => return outcome.failed(Phase::Reload, vec![problem]),
        };
        if outcome.changed {
            match self.pickup(&pkg.id, &target) {
                Ok(Ok(())) => {}
                Ok(Err(problem)) => {
                    outcome.logs = self.daemon.take_logs();
                    return outcome.failed(Phase::Load, vec![problem]);
                }
                Err(Stop::Timeout) => {
                    return outcome.failed(
                        Phase::Reload,
                        vec![Problem::message(format!(
                            "cmux did not reload {} within {} s (is this the daemon the app uses?)",
                            pkg.id,
                            PICKUP_DEADLINE.as_secs()
                        ))],
                    );
                }
                Err(stop) => return gone(outcome, stop),
            }
        }
        // The install state now (the reload may have changed the record).
        let record = match self.list(&pkg.id) {
            Ok((_, record)) => record,
            Err(_) => record,
        };
        let installed =
            record.as_ref().is_some_and(|r| r.field("installed").as_bool() == Some(true));
        // Turned off in Settings > Apps: only an installed app can be. An app never installed
        // answers `enabled: false` (the daemon's absent record, mirror.rs `absent`), and it
        // still mounts as a preview (hosts.rs `mount_as`), so its probe draws the scene.
        let enabled = !installed
            || record.as_ref().is_none_or(|r| r.field("enabled").as_bool() != Some(false));
        let hidden = record.as_ref().is_some_and(|r| r.field("hidden").as_bool() == Some(true));
        outcome.installed = Some(installed);
        let new_tab = NewTabPick::read();
        outcome.placed =
            placements(&pkg.manifest, &pkg.id, installed && enabled && !hidden, &new_tab);
        let new_tab_held =
            outcome.placed.iter().find_map(|p| p.field("why").as_str().map(str::to_owned));
        match web_check(&pkg.manifest, record.as_ref()) {
            Ok(web) => outcome.web = web,
            Err(problem) => return outcome.failed(Phase::Load, vec![problem]),
        }
        if !installed {
            outcome.next = Some(format!(
                "cmux apps install {}   (shows a card in cmux; until then it loads as a preview)",
                pkg.id
            ));
        } else if !enabled {
            outcome.next = Some(format!("{} is turned off in Settings > Apps", pkg.id));
        } else if let Some(why) = new_tab_held {
            outcome.next = Some(format!("not your New Tab page yet: {why}"));
        }
        if outcome.changed || probe_unchanged {
            outcome.probe = probe_interface(&pkg.manifest);
            if let Some(interface) = outcome.probe.clone().filter(|_| enabled) {
                let base = probe_context(&pkg.manifest, &interface);
                let name = match base.get("size").and_then(Value::as_str) {
                    Some(size) => format!("{interface} {size}"),
                    None => interface.clone(),
                };
                match self.probe(&pkg.id, &interface, base, !installed) {
                    Ok(Ok(ops)) => {
                        outcome.scene = super::scene::outline(&[&ops]);
                        if VIEWS.contains(&interface.as_str()) {
                            outcome.recorded = vec![(name, ops.clone())];
                        }
                        let (system, problem) = super::design_system::System::load(&pkg.dir);
                        outcome.design = problem
                            .into_iter()
                            .chain(super::design::check_in(
                                &[&ops],
                                super::design::Surface::of(&interface),
                                &system,
                            ))
                            .collect();
                    }
                    Ok(Err(problem)) => {
                        outcome.logs = self.daemon.take_logs();
                        return outcome.failed(Phase::Load, vec![problem]);
                    }
                    Err(Stop::Timeout) => {
                        return outcome.failed(
                            Phase::Load,
                            vec![Problem::message(format!(
                                "{interface} did not render within {} s",
                                PROBE_DEADLINE.as_secs()
                            ))],
                        );
                    }
                    Err(stop) => return gone(outcome, stop),
                }
                // `ext shot --record`: a widget's other declared sizes too, so review checks
                // each size a person can pick, not only the probe's.
                if self.every_size && interface == "cmux.widget/1" {
                    for (size, context) in widget_sizes(&pkg.manifest) {
                        let name = format!("{interface} {size}");
                        if outcome.recorded.iter().any(|(seen, _)| *seen == name) {
                            continue;
                        }
                        match self.probe(&pkg.id, &interface, context, !installed) {
                            Ok(Ok(ops)) => outcome.recorded.push((name, ops)),
                            Ok(Err(problem)) => {
                                outcome.logs = self.daemon.take_logs();
                                let text = format!("at size {size}: {}", problem.text());
                                return outcome.failed(Phase::Load, vec![Problem::message(text)]);
                            }
                            Err(Stop::Timeout) => {
                                return outcome.failed(
                                    Phase::Load,
                                    vec![Problem::message(format!(
                                        "{interface} at size {size} did not render within {} s",
                                        PROBE_DEADLINE.as_secs()
                                    ))],
                                );
                            }
                            Err(stop) => return gone(outcome, stop),
                        }
                    }
                }
            }
            outcome.reload_ms = Some(synced.elapsed().as_millis());
        }
        outcome.logs = self.daemon.take_logs();
        outcome.phase = Phase::Done;
        outcome
    }

    /// The running instance as it is, for `ext shot --no-reload`: no build, no copy, no reload
    /// and no probe, so a view keeps its live state (a counter mid-combo). The outcome has the
    /// install state and placements a picture needs; an extension cmux has not loaded is an
    /// error that says to shoot it with a reload.
    pub(super) fn running(&mut self) -> Outcome {
        let mut outcome = Outcome::new(Phase::Manifest);
        let builds = build_will_run(&self.dir, self.build.as_deref(), self.bun.as_deref());
        let pkg = match load_package_unbuilt(&self.dir, builds) {
            Ok(pkg) => pkg,
            Err(errors) => return outcome.failed(Phase::Manifest, errors),
        };
        outcome.app = Some(pkg.id.clone());
        let record = match self.list(&pkg.id) {
            Ok((local_dir, record)) => {
                outcome.folder = Some(local_dir.join(&pkg.name));
                record
            }
            Err(Ok(message)) => {
                return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
            }
            Err(Err(_)) => {
                return outcome.failed(
                    Phase::Daemon,
                    vec![Problem::message("the cmux daemon did not answer")],
                );
            }
        };
        let Some(record) = record else {
            return outcome.failed(
                Phase::Reload,
                vec![Problem::message(format!(
                    "cmux is not running {}: shoot it once without --no-reload (cmux ext shot), which loads it",
                    pkg.id
                ))],
            );
        };
        let installed = record.field("installed").as_bool() == Some(true);
        let enabled = !installed || record.field("enabled").as_bool() != Some(false);
        let hidden = record.field("hidden").as_bool() == Some(true);
        outcome.installed = Some(installed);
        outcome.placed = placements(
            &pkg.manifest,
            &pkg.id,
            installed && enabled && !hidden,
            &NewTabPick::read(),
        );
        if !installed {
            outcome.next = Some(format!(
                "cmux apps install {}   (shows a card in cmux; until then it loads as a preview)",
                pkg.id
            ));
        } else if !enabled {
            outcome.next = Some(format!("{} is turned off in Settings > Apps", pkg.id));
        }
        outcome.live = true;
        outcome.phase = Phase::Done;
        outcome
    }

    /// `apps-list`: the daemon's local folder and the app's record. The
    /// outer error is a message (`Ok`) or a stop (`Err`).
    fn list(&mut self, id: &str) -> Result<(PathBuf, Option<Value>), Result<String, Stop>> {
        let data = self.daemon.call(json!({ "cmd": "apps-list" })).map_err(Err)?.map_err(Ok)?;
        let local_dir = match (&self.local_dir, data.field("local_dir").as_str()) {
            (_, Some(dir)) => PathBuf::from(dir),
            (Some(dir), None) => dir.clone(),
            (None, None) => {
                return Err(Ok(format!(
                    "the running daemon does not say where it loads local apps from (it is older than cmux ext dev, or has no state folder); restart it with this cmux: {}",
                    super::super::fix_command::restart_routed_daemon()
                )));
            }
        };
        self.local_dir = Some(local_dir.clone());
        let record = data
            .field("apps")
            .as_array()
            .into_iter()
            .flatten()
            .find(|row| row.field("id").as_str() == Some(id))
            .cloned();
        Ok((local_dir, record))
    }

    /// Streams the app's log lines (and the supervisor's, which name a
    /// local folder the daemon refused).
    fn follow(&mut self, id: &str) -> Result<(), Stop> {
        for app in [id, "cmux/supervisor"] {
            if self.followed.contains(app) {
                continue;
            }
            // A daemon that refuses a follow still reloads; logs are extra.
            let _ = self.daemon.call(json!({ "cmd": "apps-logs", "app": app, "follow": true }))?;
            self.followed.insert(app.to_string());
        }
        Ok(())
    }

    /// Waits for the daemon's answer to a copied change: its reload of the
    /// app, its refusal of the saved script (an open view keeps the last
    /// good one), or its refusal of the folder. It asks for the reload
    /// (`apps-reload-local`) instead of waiting on the daemon's file watch,
    /// whose events a loaded Mac delivers seconds late (ask-7fc19bd861): the
    /// pass's events come before its reply, so a reply with none for this
    /// app means the daemon already had these files. A daemon that does not
    /// know the request still reloads on its watch, waited for as before.
    fn pickup(&mut self, id: &str, target: &Path) -> Result<Result<(), Problem>, Stop> {
        let folder = target.display().to_string();
        // It names the folder, so the pass reads only it (an older daemon reads all).
        let asked =
            self.daemon.send(json!({ "cmd": "apps-reload-local", "folders": [&folder] }))?;
        self.daemon.wait(Instant::now() + PICKUP_DEADLINE, |value| {
            if value.get("id").and_then(Value::as_str) == Some(asked.as_str()) {
                if value.field("ok").as_bool() != Some(true) {
                    return None;
                }
                let data = value.field("data");
                if data.field("safeMode").as_bool() == Some(true) {
                    return Some(Err(Problem::message(
                        "cmux is in safe mode: it reloads no extension until safe mode ends",
                    )));
                }
                let refused =
                    data.field("rejected").as_array().into_iter().flatten().find_map(|r| {
                        (r.field("dir").as_str() == Some(folder.as_str()))
                            .then(|| r.field("issue").as_str().unwrap_or("refused").to_owned())
                    });
                return Some(match refused {
                    Some(issue) => {
                        Err(Problem { file: Some(V1.into()), ..Problem::message(issue) })
                    }
                    None => Ok(()),
                });
            }
            let event = value.get("event").and_then(Value::as_str)?;
            let app = value.get("app").and_then(Value::as_str);
            match event {
                "apps-changed"
                    if app == Some(id)
                        && value.field("transaction").as_str() == Some("local-reload") =>
                {
                    Some(Ok(()))
                }
                "apps-reload-failed" if app == Some(id) => {
                    Some(Err(load_problem(value.field("reason").as_str().unwrap_or(""))))
                }
                "apps-log" if app == Some("cmux/supervisor") => {
                    let message = value.field("message").as_str().unwrap_or("");
                    let issue = message.strip_prefix(&folder)?.strip_prefix(": ")?;
                    Some(Err(Problem { file: Some(V1.into()), ..Problem::message(issue) }))
                }
                _ => None,
            }
        })
    }

    /// Mounts `interface` once and waits for its first scene (loaded: its op
    /// batch) or its failure (the load error); then unmounts it.
    fn probe(
        &mut self,
        id: &str,
        interface: &str,
        mut context: Value,
        preview: bool,
    ) -> Result<Result<Value, Problem>, Stop> {
        self.probes += 1;
        let mount_id = format!("ext-dev-probe-{}-{}", std::process::id(), self.probes);
        if preview {
            context.set("preview", json!(true));
        }
        let request = self.daemon.send(json!({
            "cmd": "apps-mount", "app": id, "interface": interface,
            "mount_id": mount_id, "context": context,
        }))?;
        let result = self.daemon.wait(Instant::now() + PROBE_DEADLINE, |value| {
            if value.get("id").and_then(Value::as_str) == Some(request.as_str()) {
                if value.field("ok").as_bool() == Some(true) {
                    return None;
                }
                let message = value.field("error").as_str().unwrap_or("the mount was refused");
                return Some(Err(Problem::message(message.to_string())));
            }
            if value.field("mount_id").as_str() != Some(mount_id.as_str()) {
                return None;
            }
            match value.field("event").as_str()? {
                "apps-scene" => Some(Ok(value.field("ops").clone())),
                // A widget whose render throws stays mounted and goes stale (let it crash):
                // the probe reports its error rather than waiting out the deadline.
                "apps-widget-health" if value.field("stale").as_bool() == Some(true) => {
                    Some(Err(load_problem(value.field("reason").as_str().unwrap_or(""))))
                }
                "apps-mount-failed" => {
                    Some(Err(load_problem(value.field("reason").as_str().unwrap_or(""))))
                }
                _ => None,
            }
        });
        // A failed mount is gone already; the daemon answers that unmount
        // with an error, which changes nothing.
        let _ = self.daemon.call(json!({ "cmd": "apps-unmount", "mount_id": mount_id }));
        result
    }
}

/// The folder watch: one notify watcher whose events (changes only, skipped
/// names left out) wake the loop. No timer and no poll.
pub(super) fn watch(
    dir: &Path,
    sender: Sender<Wake>,
) -> notify::Result<notify::RecommendedWatcher> {
    use notify::Watcher as _;
    let roots: Vec<PathBuf> =
        [Some(dir.to_path_buf()), dir.canonicalize().ok()].into_iter().flatten().collect();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        if relevant(&event, &roots) {
            let _ = sender.send(Wake::Files);
        }
    })?;
    watcher.watch(dir, notify::RecursiveMode::Recursive)?;
    Ok(watcher)
}

/// Whether a watch event can mean a change to the extension's files: not a
/// read (inotify reports every open, and a reload reads the folder), not a
/// skipped name. A lost-events report counts.
pub(super) fn relevant(event: &notify::Result<notify::Event>, roots: &[PathBuf]) -> bool {
    let Ok(event) = event else { return true };
    if event.need_rescan() {
        return true;
    }
    match event.kind {
        EventKind::Access(AccessKind::Close(AccessMode::Write)) => {}
        EventKind::Access(_) => return false,
        _ => {}
    }
    event.paths.iter().any(|path| {
        let rel = roots.iter().find_map(|root| path.strip_prefix(root).ok());
        match rel {
            Some(rel) => !rel.components().any(|c| skipped(&c.as_os_str().to_string_lossy())),
            None => false,
        }
    })
}

/// The JSON fields of an extension row for `ext list`.
pub(super) fn list_rows(data: &Value) -> Vec<Value> {
    data.field("apps")
        .as_array()
        .into_iter()
        .flatten()
        .filter(|row| row.field("id").as_str().is_some_and(|id| id.starts_with("local/")))
        .map(|row| {
            // Where `ext add` got it (its link), when it did.
            let from = row
                .field("bundle_dir")
                .as_str()
                .and_then(|folder| super::share::recorded_origin(Path::new(folder)))
                .map(|origin| origin.field("link").clone())
                .unwrap_or(Value::Null);
            json!({
                "from": from,
                "app": row.field("id"), "version": row.field("version"),
                "installed": row.field("installed"), "enabled": row.field("enabled"),
                "available": row.field("available"), "folder": row.field("bundle_dir"),
            })
        })
        .collect()
}

/// Groups `ext list` rows by app for the table.
pub(super) fn list_table(rows: &[Value]) -> String {
    let mut by_app: BTreeMap<String, &Value> = BTreeMap::new();
    for row in rows {
        by_app.insert(row.field("app").as_str().unwrap_or("").to_string(), row);
    }
    let width = by_app.keys().map(String::len).max().unwrap_or(3).max(3);
    let mut out = format!("{:width$}  {:9}  {:10}  FOLDER\n", "APP", "VERSION", "STATE");
    for (app, row) in by_app {
        let state = if row.field("installed").as_bool() != Some(true) {
            "preview"
        } else if row.field("enabled").as_bool() == Some(false) {
            "off"
        } else {
            "installed"
        };
        out.push_str(&format!(
            "{app:width$}  {:9}  {state:10}  {}",
            row.field("version").as_str().unwrap_or(""),
            row.field("folder").as_str().unwrap_or("")
        ));
        if let Some(link) = row.field("from").as_str() {
            out.push_str(&format!("  from {link}"));
        }
        out.push('\n');
    }
    out
}

/// Ctrl-C wakes the loop (the CLI's signal handlers are installed at start).
pub(super) fn arm_interrupt(sender: Sender<Wake>) {
    let _ = std::thread::Builder::new().name("cmux-ext-interrupt".into()).spawn(move || {
        crate::wait_for_shutdown_signal();
        let _ = sender.send(Wake::Interrupt);
    });
}

/// `bun` on PATH.
pub(super) fn find_bun() -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path).map(|dir| dir.join("bun")).find(|bun| bun.is_file())
}

/// `ext dev --once`: one reload, its result printed; the exit code says how
/// it ended.
pub(super) fn run_once(global: &GlobalArgs, options: &DevOptions, json_out: bool) -> i32 {
    let dir = options.dir.clone();
    let outcome = once(global, options, true);
    if json_out {
        println!("{}", outcome.to_json(&dir));
    } else {
        println!("{}", outcome.line());
        if let Some(next) = &outcome.next {
            println!("next: {next}");
        }
    }
    outcome.exit_code()
}

/// The reload behind `run_once` (tests read it directly, with no Ctrl-C
/// watch: with no signal handler installed it would wake at once).
pub(super) fn once(global: &GlobalArgs, options: &DevOptions, interrupts: bool) -> Outcome {
    if options.headless {
        return super::headless::once(options);
    }
    // A broken manifest or build needs no daemon to report. The main script
    // the build will write is checked after the build (`Session::reload`).
    let builds = build_will_run(&options.dir, options.build.as_deref(), options.bun.as_deref());
    if let Err(errors) = load_package_unbuilt(&options.dir, builds) {
        return Outcome::new(Phase::Manifest).failed(Phase::Manifest, errors);
    }
    let (sender, wakes) = channel();
    if interrupts {
        arm_interrupt(sender.clone());
    }
    let daemon = match Daemon::connect(global, sender, wakes) {
        Ok(daemon) => daemon,
        Err(message) => {
            let mut outcome = Outcome::new(Phase::Daemon);
            let Ok(pkg) = load_package_unbuilt(&options.dir, builds) else {
                return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
            };
            outcome.app = Some(pkg.id.clone());
            // With no daemon the build still runs: a broken build is the
            // first thing to fix, and it says so with its own exit code.
            let plan = build_plan(&pkg, options.build.as_deref(), options.bun.as_deref());
            if let Err(errors) = build(&pkg, &plan, options.build_timeout) {
                return outcome.failed(Phase::Build, errors);
            }
            return outcome.failed(Phase::Daemon, vec![Problem::message(message)]);
        }
    };
    Session::new(options.dir.clone(), options, daemon).reload(true)
}

/// [`Session::running`] with its own daemon connection: `ext shot --no-reload`.
pub(super) fn running(global: &GlobalArgs, options: &DevOptions) -> Outcome {
    let (sender, wakes) = channel();
    match Daemon::connect(global, sender, wakes) {
        Ok(daemon) => Session::new(options.dir.clone(), options, daemon).running(),
        Err(message) => {
            Outcome::new(Phase::Daemon).failed(Phase::Daemon, vec![Problem::message(message)])
        }
    }
}

/// The debounce after a file event: DEBOUNCE of quiet after the last one (a
/// deadline only while file events come; log lines and other daemon events
/// do not hold the reload back). Returns why the loop stops when a wake said
/// so, else `None`: one reload is due.
pub(super) fn settle(daemon: &mut Daemon) -> Option<(&'static str, i32)> {
    let mut quiet_at = Instant::now() + DEBOUNCE;
    loop {
        let left = quiet_at.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return None;
        }
        match daemon.next_wake_within(left) {
            None => return None,
            Some(Wake::Files) => quiet_at = Instant::now() + DEBOUNCE,
            Some(Wake::Interrupt) => return Some(("stopped", exit::OK)),
            Some(Wake::DaemonGone) => return Some(("the cmux daemon went away", exit::NO_DAEMON)),
            Some(Wake::Installed(installed)) => super::daemon::print_installed(installed),
            Some(Wake::Daemon(_)) => {}
        }
    }
}

/// `ext dev` without `--once`: reload, then reload on every save.
pub(super) fn run_watch(
    global: &GlobalArgs,
    options: &DevOptions,
    install_argv: Vec<String>,
) -> i32 {
    let dir = options.dir.clone();
    let (sender, wakes) = channel();
    arm_interrupt(sender.clone());
    let _watcher = match watch(&dir, sender.clone()) {
        Ok(watcher) => watcher,
        Err(error) => {
            eprintln!("cmux: cannot watch {}: {error}", dir.display());
            return exit::LOAD_FAILED;
        }
    };
    let daemon = match Daemon::connect(global, sender.clone(), wakes) {
        Ok(daemon) => daemon,
        Err(message) => {
            eprintln!("cmux: {message}");
            return exit::NO_DAEMON;
        }
    };
    let mut session = Session::new(dir.clone(), options, daemon);
    session.daemon.echo_logs = true;
    println!("cmux ext dev: watching {} (Ctrl-C stops)", dir.display());
    let first = session.reload(true);
    println!("{}", first.line());
    if first.interrupted {
        return exit::OK;
    }
    if first.phase == Phase::Daemon {
        return exit::NO_DAEMON;
    }
    if first.installed == Some(false) && options.install {
        if let Some(app) = &first.app {
            ask_install(app, install_argv, sender.clone());
        }
    } else if let Some(next) = &first.next {
        println!("next: {next}");
    }
    let mut print = session.built_print.unwrap_or_else(|| fingerprint(&dir));
    if session.daemon.files_changed {
        let _ = sender.send(Wake::Files);
    }
    let code = loop {
        let stop = match session.daemon.next_wake() {
            None | Some(Wake::DaemonGone) => Some(("the cmux daemon went away", exit::NO_DAEMON)),
            Some(Wake::Interrupt) => Some(("stopped", exit::OK)),
            Some(Wake::Installed(installed)) => {
                super::daemon::print_installed(installed);
                None
            }
            Some(Wake::Daemon(_)) => None,
            Some(Wake::Files) => {
                let mut stop = settle(&mut session.daemon);
                if stop.is_none() && !dir.is_dir() {
                    stop = Some(("the extension folder is gone", exit::OK));
                }
                if stop.is_none() && fingerprint(&dir) != print {
                    session.daemon.files_changed = false;
                    let outcome = session.reload(false);
                    println!("{}", outcome.line());
                    if outcome.interrupted {
                        stop = Some(("stopped", exit::OK));
                    } else if outcome.phase == Phase::Daemon {
                        stop = Some(("the cmux daemon went away", exit::NO_DAEMON));
                    }
                    // What this reload loaded, its build's own output
                    // included; a save during the reload differs from it
                    // and reloads again.
                    print = session.built_print.unwrap_or_else(|| fingerprint(&dir));
                    if session.daemon.files_changed {
                        let _ = sender.send(Wake::Files);
                    }
                }
                stop
            }
        };
        if let Some((why, code)) = stop {
            println!("{why}");
            break code;
        }
    };
    if let Some((app, folder)) = &session.last {
        if options.remove_on_exit {
            match remove_made_folder(folder) {
                Ok(_) => println!(
                    "{app} is removed from cmux (its copy in {} is deleted)",
                    folder.display()
                ),
                Err(message) => eprintln!("cmux: {message}"),
            }
            if !options.install && agent_caller() {
                println!("{app}: {AGENT_KEEP_HINT}");
            }
        } else {
            println!("{app} stays in cmux (`cmux ext remove {app}` removes it)");
        }
    }
    code
}

/// Asks the person to install `app` with the existing consent flow
/// (`cmux apps install`, a card in cmux), in a child that may wait for them;
/// its end wakes the loop.
fn ask_install(app: &str, mut argv: Vec<String>, sender: Sender<Wake>) {
    let Ok(exe) = std::env::current_exe() else { return };
    argv.extend(["apps".into(), "install".into(), app.into()]);
    println!("asking you to install {app} in cmux (until then it loads as a preview)");
    let child = Command::new(exe)
        .args(argv)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .spawn();
    let Ok(mut child) = child else { return };
    let _ = std::thread::Builder::new().name("cmux-ext-install".into()).spawn(move || {
        let installed = child.wait().is_ok_and(|status| status.success());
        let _ = sender.send(Wake::Installed(installed));
    });
}
