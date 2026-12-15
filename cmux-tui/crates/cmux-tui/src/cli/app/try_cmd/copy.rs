//! `cmux app try .`: copy your nightly and swap your working tree into the copy.
//!
//! Leo (2026-11-18): "people should not need to get dev builds. Stop using dev builds when you can just
//! swap the code into the app. ... just copy your nightly and swap the code into that copy". And: "clone your
//! existing thing, or just have a sort of golden copy of your thing, and then the code comes in, and then I know
//! afterwards I can just get the code out, or I can delete that copy."
//!
//! The golden copy is the installed NIGHTLY when the tree goes into it with no build. When it does not (the nightly
//! lags feat-cmux-next, and the commits since it move the app FFI pin or Swift the tree's daemon needs), the
//! engine takes the nearest published build that does: a newer NIGHTLY, a tip DEV build, or a finished fleet build
//! at the tree's merge base, downloaded once and cached (`hot-verify.py run --pick`, `golden` for the dry run), and
//! says which and why. `--from APP` names the golden copy itself and nothing is picked. Each `cmux app try .` makes a
//! fresh APFS clone of it beside everything else (its own bundle id, data, socket, daemon and settings: the person's cmux is
//! never touched), puts the checkout's web (a dev server, so later saves show live) and Rust (published tree
//! build, else a local cargo build) in, and leaves it running. `--extract` keeps the code that went in (a
//! branch and a patch), `--stop` quits and deletes the clone.
//!
//! The work is the checkout's own `scripts/cmux-next/hot-verify.py run|extract|stop` (with
//! side-instance.sh): the tree being tried brings the scripts. This file names the clone, routes, and prints.
//!
//! A pull request goes the same way: `cmux app try N` when CI has no build of its head (an open PR has
//! none), or `cmux app try N --from APP|--extract|--stop`. hot-verify.py's `pr:N` source fetches the
//! PR's head with git (`refs/pull/N/head`, no GitHub token) into a cmux checkout ($CMUX_APP_TRY_REPO, else
//! the one around this folder), which also brings the engine; the copy is the side instance `pr-N`, the
//! one scripts/cmux-next/try-pr.sh N makes.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use cmux_json::JsonGet as _;
use cmux_process::Command as Process;
use serde_json::{Value, json};

use super::super::super::{GlobalArgs, OutputMode};

/// The golden copy when no `--from` names one.
pub(super) const DEFAULT_FROM: &str = "/Applications/cmux NIGHTLY.app";
/// The engine in the checkout being tried.
pub(super) const ENGINE: &str = "scripts/cmux-next/hot-verify.py";
/// hot-verify.py's "the change needs a build" exit.
const NEEDS_BUILD: i32 = 3;
/// The cmux checkout a pull request's copy runs from, when none is around this folder.
pub(super) const REPO_ENV: &str = "CMUX_APP_TRY_REPO";

/// What goes into the copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Source {
    /// A working tree: the checkout around this path.
    Tree(PathBuf),
    /// A pull request's head, fetched with git.
    Pull(u64),
    /// A commit (full sha), fetched with git: a branch or commit with no build of its own.
    Commit(String),
}

/// One source, routed: the checkout whose engine runs (and whose git holds the change), hot-verify.py's
/// `--source`, the copy's side-instance name and label, and the word `cmux app try` takes it by again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Job {
    pub repo: PathBuf,
    pub source: OsString,
    pub side: String,
    pub label: String,
    pub arg: String,
    pub pull: Option<u64>,
}

impl Job {
    /// Checkout `tree`'s working tree, in the copy `side_name(tree)`.
    pub(super) fn tree(tree: &Path) -> Self {
        let mut source = OsString::from("dir:");
        source.push(tree);
        let side = side_name(tree);
        Self {
            repo: tree.to_path_buf(),
            source,
            label: format!("cmux {side}"),
            side,
            arg: shell_word(&tree.to_string_lossy()),
            pull: None,
        }
    }

    /// Pull request `number`, run by checkout `repo`, in the copy `pr-N` (try-pr.sh's name for it).
    pub(super) fn pull(number: u64, repo: &Path) -> Self {
        Self {
            repo: repo.to_path_buf(),
            source: format!("pr:{number}").into(),
            side: format!("pr-{number}"),
            label: format!("cmux PR #{number}"),
            arg: number.to_string(),
            pull: Some(number),
        }
    }

    /// Commit `sha` (full; a branch's head resolves to one), run by checkout `repo`, in the copy
    /// `sha-<12 hex>`.
    pub(super) fn commit(sha: &str, repo: &Path) -> Self {
        let short = sha.get(..12).unwrap_or(sha);
        Self {
            repo: repo.to_path_buf(),
            source: format!("sha:{sha}").into(),
            side: format!("sha-{short}"),
            label: format!("cmux {short}"),
            arg: sha.to_owned(),
            pull: None,
        }
    }
}

/// What `cmux app try .` does with the clone.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Action {
    /// A fresh clone of the golden copy, the working tree swapped in, launched.
    Run,
    /// Keep the code that went in: a branch and a patch.
    Extract,
    /// Quit the clone and delete it.
    Stop,
}

/// A word that names a working tree rather than a PR, branch or commit: `dir:PATH`, `.`, `..`, or a path
/// starting `./`, `../`, `/` or `~/` (no branch name starts that way: resolve::classify refuses them).
pub(super) fn dir_target(word: &str, home: Option<&Path>) -> Option<PathBuf> {
    if let Some(path) = word.strip_prefix("dir:") {
        return (!path.is_empty()).then(|| PathBuf::from(path));
    }
    if let Some(rest) = word.strip_prefix("~/") {
        return home.map(|home| home.join(rest));
    }
    let pathish = matches!(word, "." | "..")
        || ["./", "../", "/"].iter().any(|prefix| word.starts_with(prefix));
    pathish.then(|| PathBuf::from(word))
}

/// The clone's side-instance name for checkout `tree`: `try-<folder>-<hash of the path>`, stable, so each run
/// in one checkout replaces its own clone and two checkouts never share one.
pub(super) fn side_name(tree: &Path) -> String {
    let folder =
        tree.file_name().map(|name| name.to_string_lossy().to_lowercase()).unwrap_or_default();
    let mut slug = String::new();
    for c in folder.chars() {
        let c = if c.is_ascii_lowercase() || c.is_ascii_digit() { c } else { '-' };
        if !(c == '-' && slug.ends_with('-')) {
            slug.push(c);
        }
    }
    let mut slug: String = slug.trim_matches('-').chars().take(28).collect();
    while slug.ends_with('-') {
        slug.pop();
    }
    if slug.is_empty() {
        slug.push_str("tree");
    }
    // FNV-1a over the path's bytes: the same checkout always gets the same name, on every build.
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in tree.as_os_str().as_encoded_bytes() {
        hash = (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3);
    }
    format!("try-{slug}-{:06x}", hash & 0xff_ffff)
}

/// hot-verify.py's arguments for `action` on `job` (dry run: its plan of the change against the golden copy).
/// `pick`: no `--from` was given, so when `from` (the installed NIGHTLY) needs a build for the change, the
/// engine picks the nearest published build that does not (`golden` is that pick, planned only).
pub(super) fn engine_args(
    action: Action,
    job: &Job,
    from: &Path,
    dry_run: bool,
    pick: bool,
) -> Vec<OsString> {
    let side = || OsString::from(&job.side);
    let words: Vec<OsString> = match (action, dry_run) {
        (Action::Run, true) => vec![
            if pick { "golden" } else { "plan" }.into(),
            "--source".into(),
            job.source.clone(),
            "--app".into(),
            from.into(),
            "--repo".into(),
            job.repo.clone().into(),
        ],
        (Action::Run, false) => vec![
            "run".into(),
            "--source".into(),
            job.source.clone(),
            "--app".into(),
            from.into(),
            "--repo".into(),
            job.repo.clone().into(),
            "--side".into(),
            side(),
            "--label".into(),
            OsString::from(&job.label),
        ]
        .into_iter()
        .chain(pick.then(|| "--pick".into()))
        .collect(),
        (Action::Extract, _) => vec!["extract".into(), "--side".into(), side()],
        (Action::Stop, _) => vec!["stop".into(), "--side".into(), side(), "--remove".into()],
    };
    let mut argv = vec![job.repo.join(ENGINE).into_os_string()];
    argv.extend(words);
    argv
}

fn messages() -> &'static crate::localization::TryMessages {
    super::messages()
}

/// Runs `cmux app try <tree|PR> [--from APP] [--extract|--stop] [--dry-run]`.
pub(super) fn run(
    global: &GlobalArgs,
    source: &Source,
    from: Option<&Path>,
    action: Action,
    dry_run: bool,
) -> i32 {
    let messages = messages();
    let job = match source {
        Source::Pull(number) if !cfg!(target_os = "macos") => {
            return elsewhere_pull(global, *number);
        }
        Source::Commit(_) if !cfg!(target_os = "macos") => {
            return super::failure("try.no_mac", messages.copy_elsewhere, global.output);
        }
        // No checkout needed: the one around this folder or $CMUX_APP_TRY_REPO's, else the one `cmux try`
        // keeps itself (copies.rs).
        Source::Pull(number) => match engine_repo(global) {
            Ok(repo) => Job::pull(*number, &repo),
            Err(code) => return code,
        },
        Source::Commit(sha) => match engine_repo(global) {
            Ok(repo) => Job::commit(sha, &repo),
            Err(code) => return code,
        },
        Source::Tree(tree) => match checkout(tree) {
            Some(tree) => Job::tree(&tree),
            None => {
                return super::failure("try.no_checkout", messages.copy_no_checkout, global.output);
            }
        },
    };
    if !cfg!(target_os = "macos") {
        return elsewhere(global, &job.repo);
    }
    let pick = from.is_none();
    let from = from.map_or_else(|| PathBuf::from(DEFAULT_FROM), Path::to_path_buf);
    if action == Action::Run && !from.join("Contents/Info.plist").is_file() {
        let text = messages.copy_no_app.replace("{app}", &from.to_string_lossy());
        return super::failure("try.no_app", &text, global.output);
    }
    let side = job.side.as_str();
    if action == Action::Run && !dry_run {
        super::side::reap_expired_best_effort();
    }
    let mut process = Process::new("python3");
    process.args(engine_args(action, &job, &from, dry_run, pick)).current_dir(&job.repo);
    if let Some(path) =
        super::super::live::tool_path(std::env::var_os("PATH"), std::env::var_os("HOME"))
    {
        process.env("PATH", path);
    }
    if dry_run {
        // The plan alone, as hot-verify.py prints it.
        return match process.status() {
            Ok(status) => status.code().unwrap_or(1),
            Err(error) => cannot_run(global, &error.to_string()),
        };
    }
    // Its log goes to this terminal as it runs; its last stdout line is the result.
    process.stderr(cmux_process::Stdio::inherit());
    let output = match process.output() {
        Ok(output) => output,
        Err(error) => return cannot_run(global, &error.to_string()),
    };
    let code = output.status.code().unwrap_or(1);
    let result = String::from_utf8_lossy(&output.stdout)
        .lines()
        .rev()
        .find_map(|line| serde_json::from_str::<Value>(line).ok())
        .unwrap_or(Value::Null);
    let tree_arg = job.arg.as_str();
    match action {
        Action::Stop => {
            if code != 0 {
                return super::failure("try.stop_failed", messages.copy_stop_failed, global.output);
            }
            let text = messages.copy_stopped.replace("{side}", side);
            report(global, &json!({ "side": side, "stopped": true }), &text)
        }
        Action::Extract => {
            if code != 0 || result.is_null() {
                let text = messages.copy_nothing_to_extract.replace("{tree}", tree_arg);
                return super::failure("try.nothing_to_extract", &text, global.output);
            }
            let text = messages
                .copy_extracted
                .replace("{branch}", result.get_str("branch").unwrap_or_default())
                .replace("{patch}", result.get_str("patch").unwrap_or_default())
                .replace("{count}", &result.get_array("files").len().to_string())
                .replace("{tree}", tree_arg);
            report(global, &result, &text)
        }
        Action::Run if code == NEEDS_BUILD => needs_build(global, &job, &result),
        Action::Run if code == 0 && !result.is_null() => {
            super::side::spawn_watchdog(side);
            // The golden copy the engine took (`from` in its result), which `--pick` may have moved off the NIGHTLY.
            let from = result.get_str("from").map_or_else(|| from.clone(), PathBuf::from);
            let mut result = result;
            if result.get("side").is_none()
                && let Some(map) = result.as_object_mut()
            {
                map.insert("side".to_owned(), json!(job.side));
            }
            let text = running(&result, &from, tree_arg);
            report(global, &result, &text)
        }
        Action::Run => {
            let errors = result
                .get_array("errors")
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join("; ");
            let text = messages.copy_failed.replace("{error}", &errors);
            super::super::super::wire::print_local_error(
                &json!({ "code": "try.copy_failed", "message": text, "result": result }),
                global.output,
                1,
            )
        }
    }
}

fn report(global: &GlobalArgs, value: &Value, text: &str) -> i32 {
    if global.output == OutputMode::Human {
        println!("{text}");
        return 0;
    }
    super::super::super::wire::print_local_success(value, global.output)
}

fn cannot_run(global: &GlobalArgs, error: &str) -> i32 {
    let text = messages().copy_cannot_run.replace("{error}", error);
    super::failure("try.cannot_run", &text, global.output)
}

/// The checkout a PR's or commit's copy runs from: one named or around this folder, else the managed one
/// (copies.rs), made here the first time. `Err` is the exit code of the failure it printed.
fn engine_repo(global: &GlobalArgs) -> Result<PathBuf, i32> {
    if let Some(repo) = named_checkout() {
        return Ok(repo);
    }
    super::copies::managed(global.output).map_err(|error| {
        let text = messages().copy_managed_failed_why.replace("{error}", &error);
        super::failure("try.no_checkout", &text, global.output)
    })
}

/// The checkout a pull request's copy runs from: $CMUX_APP_TRY_REPO's, else the one around this folder.
pub(super) fn named_checkout() -> Option<PathBuf> {
    std::env::var_os(REPO_ENV)
        .filter(|repo| !repo.is_empty())
        .and_then(|repo| checkout(Path::new(&repo)))
        .or_else(|| checkout(Path::new(".")))
}

/// The pull-request copy path's historical name, kept for the app-try path.
pub(super) fn pull_checkout() -> Option<PathBuf> {
    named_checkout()
}

/// The checkout around `path` that carries the engine.
fn checkout(path: &Path) -> Option<PathBuf> {
    let output = Process::new("git")
        .arg("-C")
        .arg(path)
        .args(["rev-parse", "--show-toplevel"])
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    let tree = PathBuf::from(String::from_utf8_lossy(&output.stdout).trim());
    let tree = tree.canonicalize().unwrap_or(tree);
    tree.join(ENGINE).is_file().then_some(tree)
}

/// The failure text when no checkout was found: `generic`, led by what is wrong with $CMUX_APP_TRY_REPO
/// when it is set, so a stale value is named instead of asked for again (2026-12-07: one named a
/// worktree whose `.git` pointed at a deleted temporary clone, and the refusal said "set
/// CMUX_APP_TRY_REPO").
pub(super) fn no_checkout_text(generic: String) -> String {
    match repo_env_problem() {
        Some(problem) => format!("{problem}; {generic}"),
        None => generic,
    }
}

/// Why $CMUX_APP_TRY_REPO, when set, names no checkout a copy can run from; None when unset or usable.
fn repo_env_problem() -> Option<String> {
    let value = std::env::var_os(REPO_ENV).filter(|repo| !repo.is_empty())?;
    let path = Path::new(&value);
    checkout(path).is_none().then(|| checkout_problem(path))
}

/// Why `path`, the value of $CMUX_APP_TRY_REPO, is not a checkout that carries the engine.
pub(super) fn checkout_problem(path: &Path) -> String {
    let named = format!("{REPO_ENV}={}", path.display());
    if !path.exists() {
        return format!("{named} does not exist");
    }
    if !path.is_dir() {
        return format!("{named} is not a directory");
    }
    if let Some(missing) = dangling_gitfile(path) {
        return format!(
            "{named} is not a git checkout (its .git points at missing {})",
            missing.display()
        );
    }
    match Process::new("git").arg("-C").arg(path).args(["rev-parse", "--show-toplevel"]).output() {
        Ok(output) if output.status.success() => {
            let tree = String::from_utf8_lossy(&output.stdout).trim().to_owned();
            format!(
                "{named} is a git checkout ({tree}) without {ENGINE}: an old or sparse checkout, or not manaflow-ai/cmux"
            )
        }
        Ok(output) => {
            let stderr = String::from_utf8_lossy(&output.stderr);
            let error = stderr.lines().next().unwrap_or("").trim();
            let error = if error.is_empty() { "git rev-parse failed" } else { error };
            format!("{named} is not a git checkout ({error})")
        }
        Err(error) => format!("{named} could not be checked: git did not run ({error})"),
    }
}

/// The directory a `.git` file's `gitdir:` line names, when it is gone: a linked worktree whose
/// repository was deleted.
fn dangling_gitfile(path: &Path) -> Option<PathBuf> {
    let text = std::fs::read_to_string(path.join(".git")).ok()?;
    let target = text.lines().find_map(|line| line.strip_prefix("gitdir:"))?.trim();
    let target = path.join(target);
    (!target.exists()).then_some(target)
}

/// The human summary of a run that went in.
pub(super) fn running(result: &Value, from: &Path, tree_arg: &str) -> String {
    let messages = messages();
    let applied = result.get("applied");
    let mut layers = Vec::new();
    if let Some(web) = applied.and_then(|applied| applied.get("web")) {
        layers.push(if web.get_str("how") == Some("dev server") {
            messages.copy_layer_web_live
        } else {
            messages.copy_layer_web
        });
    }
    if applied.and_then(|applied| applied.get("rust")).is_some() {
        layers.push(messages.copy_layer_rust);
    }
    let layers =
        if layers.is_empty() { messages.copy_no_layers.to_owned() } else { layers.join(", ") };
    let socket = result.get_str("socket").unwrap_or_default();
    let golden = golden_line(result);
    let seconds = result
        .get("edit_to_live_s")
        .and_then(Value::as_f64)
        .map(|s| format!("{s:.1}"))
        .unwrap_or_else(|| "0".to_owned());
    let text = messages
        .copy_running
        .replace("{from}", &from.to_string_lossy())
        .replace("{copy}", result.get_str("copy").unwrap_or_default())
        .replace("{socket}", &shell_word(socket))
        .replace("{layers}", &layers)
        .replace("{seconds}", &seconds)
        .replace("{side}", result.get_str("side").unwrap_or(tree_arg))
        .replace("{tree}", tree_arg);
    match golden {
        Some(line) => format!("{line}\n{text}"),
        None => text,
    }
}

/// Which golden copy the engine took and why, when it took another build than the installed NIGHTLY.
pub(super) fn golden_line(result: &Value) -> Option<String> {
    let golden = result.get("golden")?;
    if golden.get_str("kind").is_none_or(|kind| kind == "installed") {
        return None;
    }
    Some(messages().copy_golden.replace("{why}", golden.get_str("why").unwrap_or_default()))
}

/// A change a copy of the NIGHTLY cannot take: why, and the build that can, which never runs on this Mac.
/// Hook: when the Swift binary swap (the app's executable and frameworks put into the copy and re-sealed)
/// lands, the Swift reasons route there before the dev build is offered.
fn needs_build(global: &GlobalArgs, job: &Job, result: &Value) -> i32 {
    // A PR's head is the plan's (GitHub already has it); a tree's is its HEAD.
    let head = job
        .pull
        .and_then(|_| result.pointer("/plan/head").and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_else(|| head_of(&job.repo));
    let name = match job.pull {
        Some(number) => format!("#{number}"),
        None => job.repo.to_string_lossy().into_owned(),
    };
    let mut text = needs_build_text(result, &head, &job.side, &name);
    // A PR's or commit's head: CI builds it on request (the person's `gh` login), and the try goes on once
    // it is published, rather than leaving a command to copy (Leo, 2026-12-01: "this could all probably
    // made more ergonomic"). A working tree's own changes are not on GitHub, so it keeps the line.
    let requestable = job.pull.is_some() || job.source.to_string_lossy().starts_with("sha:");
    if requestable && head.len() == 40 {
        if global.output == OutputMode::Human {
            eprintln!("{text}");
        }
        let base = super::live::files_base();
        let ready = || matches!(super::app_build::read(&head, &base), Ok(Some(_)));
        match super::copies::request_build_and_wait(&head, global.output, ready) {
            Ok(()) => {
                if global.output == OutputMode::Human {
                    println!(
                        "{}",
                        messages().build_ready.replace("{commit}", head.get(..12).unwrap_or(&head))
                    );
                }
                return super::run_try(global, &head, false, None, false, super::TryVia::default());
            }
            Err(why) => {
                text = why;
            }
        }
    }
    super::super::super::wire::print_local_error(
        &json!({ "code": "try.needs_build", "message": text, "plan": result.get("plan") }),
        global.output,
        NEEDS_BUILD,
    )
}

pub(super) fn needs_build_text(result: &Value, head: &str, side: &str, tree: &str) -> String {
    let messages = messages();
    let mut text = messages.copy_needs_build.replace("{tree}", tree);
    let tried =
        result.get("golden").map(|golden| golden.get_array("tried").len()).unwrap_or_default();
    if tried > 1 {
        text.push(' ');
        text.push_str(&messages.copy_golden_none.replace("{count}", &(tried - 1).to_string()));
    }
    let build = result.get("plan").and_then(|plan| plan.get("build")).and_then(Value::as_object);
    let mut swift = false;
    for (why, paths) in build.into_iter().flatten() {
        swift |= why.starts_with("Swift");
        let paths = paths.as_array().map(Vec::as_slice).unwrap_or_default();
        let mut shown =
            paths.iter().filter_map(Value::as_str).take(5).collect::<Vec<_>>().join(", ");
        if paths.len() > 5 {
            shown.push_str(", ...");
        }
        text.push_str(&format!("\n  - {why}: {shown}"));
    }
    if swift {
        text.push('\n');
        text.push_str(messages.copy_swift);
    }
    text.push('\n');
    text.push_str(&messages.copy_dev_build.replace("{head}", head).replace("{side}", side));
    text
}

fn head_of(tree: &Path) -> String {
    git_line(tree, &["rev-parse", "HEAD"]).unwrap_or_else(|| "HEAD".to_owned())
}

fn git_line(tree: &Path, args: &[&str]) -> Option<String> {
    let output = Process::new("git").arg("-C").arg(tree).args(args).output().ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

/// Not a Mac (a Linux agent host, a lane VM): no app to copy here. Says the fleet route, whether the tree
/// must be pushed first, and prints the plan of the tree (no app: against its merge base).
fn elsewhere(global: &GlobalArgs, tree: &Path) -> i32 {
    let messages = messages();
    let dirty = git_line(tree, &["status", "--porcelain"]).is_some_and(|out| !out.is_empty());
    let ahead = git_line(tree, &["rev-list", "--count", "@{upstream}..HEAD"])
        .and_then(|count| count.parse::<u32>().ok());
    let mut text = messages.copy_elsewhere.to_owned();
    if let Some(why) = unpushed(dirty, ahead) {
        text.push('\n');
        text.push_str(why);
    }
    if global.output != OutputMode::Human {
        return super::super::super::wire::print_local_error(
            &json!({ "code": "try.no_mac", "message": text }),
            global.output,
            2,
        );
    }
    println!("{text}");
    let _ = Process::new("python3")
        .arg(tree.join(ENGINE))
        .args(["plan", "--source"])
        .arg({
            let mut source = OsString::from("dir:");
            source.push(tree);
            source
        })
        .args(["--app", "/nonexistent/hot-verify-no-app", "--repo"])
        .arg(tree)
        .current_dir(tree)
        .status();
    2
}

/// Not a Mac, for a pull request: the fleet route, which needs nothing pushed.
fn elsewhere_pull(global: &GlobalArgs, number: u64) -> i32 {
    let text = messages().copy_elsewhere_pull.replace("{pr}", &number.to_string());
    if global.output != OutputMode::Human {
        return super::super::super::wire::print_local_error(
            &json!({ "code": "try.no_mac", "message": text }),
            global.output,
            2,
        );
    }
    println!("{text}");
    2
}

/// Why the tree must be pushed before the fleet can see it, if it must.
pub(super) fn unpushed(dirty: bool, ahead: Option<u32>) -> Option<&'static str> {
    let messages = messages();
    if dirty {
        return Some(messages.copy_push_uncommitted);
    }
    match ahead {
        None => Some(messages.copy_push_no_upstream),
        Some(0) => None,
        Some(_) => Some(messages.copy_push_ahead),
    }
}

/// `word` as one shell word (single-quoted when it needs it).
pub(super) fn shell_word(word: &str) -> String {
    if !word.is_empty()
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"/._-+:@%,=".contains(&b))
    {
        return word.to_owned();
    }
    format!("'{}'", word.replace('\'', r"'\''"))
}
