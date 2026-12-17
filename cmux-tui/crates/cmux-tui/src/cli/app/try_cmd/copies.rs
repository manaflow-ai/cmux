//! The copies `cmux try` made, and the checkout it runs them from, so a person needs neither a terminal
//! habit nor a clone of manaflow-ai/cmux:
//!
//! - `cmux try` with nothing after it lists the copies: what each one is (a PR, a commit, a working tree),
//!   how old, running or not, and the next commands.
//! - `cmux try stop [N|NAME|all]` quits copies and deletes them; once the last one is gone, the checkout
//!   `cmux try` keeps for itself goes too.
//! - `cmux try open N|NAME` brings a copy to the front (launching it when it is stopped).
//! - The engine checkout: $CMUX_APP_TRY_REPO, else the cmux checkout around this folder, else one `cmux try`
//!   keeps itself under ~/Library/Caches/cmux-next/app-try/repo: a shallow, blobless clone of feat-cmux-next with
//!   only scripts/ checked out (about 150 MB and a minute the first time, reused after), which fetches a PR's
//!   head with git as any checkout does.
//! - When the copy cannot take a change live (Swift), the build is requested on CI with the person's own
//!   `gh` login and waited for, instead of a command to copy.
//!
//! Leo, 2026-12-01: "this could all probably made more ergonomic", and "can't i test it against another
//! build/copy on my computer that may or may not already be running?"

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

use cmux_process::{Command as Process, Stdio};
use serde_json::{Value, json};

use super::super::super::{GlobalArgs, OutputMode};
use super::super::UsageError;
use super::{Command, resolve};

/// `cmux try` alone (or `list`), `stop [N|NAME|all]`, `open [N|NAME]` and `<target> --share`; `None` for
/// every other form, which try_cmd.rs parses.
pub(super) fn parse(rest: &[String]) -> Option<Result<Command, UsageError>> {
    let messages = super::messages();
    let words: Vec<&str> = rest.iter().map(String::as_str).collect();
    let picked = |which: Option<&&str>| which.map(|which| (*which).to_owned());
    match words.as_slice() {
        [] | ["list"] => return Some(Ok(Command::List)),
        ["stop"] | ["stop", _] if !words.get(1).is_some_and(|which| which.starts_with('-')) => {
            return Some(Ok(Command::Stop { which: picked(words.get(1)) }));
        }
        ["open"] | ["open", _] if !words.get(1).is_some_and(|which| which.starts_with('-')) => {
            return Some(Ok(Command::Open { which: picked(words.get(1)) }));
        }
        _ => {}
    }
    if !words.contains(&"--share") {
        return None;
    }
    let targets: Vec<&str> = words.into_iter().filter(|word| *word != "--share").collect();
    let unexpected = |value: &str| {
        UsageError::new(
            crate::localization::catalog()
                .app_control
                .unexpected_argument
                .replace("{value}", value),
        )
    };
    Some(match targets.as_slice() {
        [target] if resolve::classify(target).is_some() => {
            Ok(Command::Share { target: (*target).to_owned() })
        }
        [target] if !target.starts_with('-') => {
            Err(UsageError::new(messages.not_found.replace("{target}", target)))
        }
        [extra, ..] => Err(unexpected(extra)),
        [] => Err(UsageError::new(messages.usage)),
    })
}

/// Runs the commands [`parse`] makes; `None` for the others.
pub(super) fn run(global: &GlobalArgs, command: &Command) -> Option<i32> {
    Some(match command {
        Command::List => run_list(global),
        Command::Stop { which } => run_stop(global, which.as_deref()),
        Command::Open { which } => run_open(global, which.as_deref()),
        Command::Share { target } => run_share(global, target),
        _ => return None,
    })
}

/// The line `cmux try <target> --share` prints: what the other person pastes. A PR, branch or commit of
/// manaflow-ai/cmux needs no checkout on their side (the managed checkout below is theirs too).
pub(crate) fn share_line(target: &str) -> Option<String> {
    Some(match resolve::classify(target)? {
        resolve::Spec::Pull(number) => format!("cmux try {number}"),
        resolve::Spec::Commit(sha) => format!("cmux try {sha}"),
        resolve::Spec::Branch(branch) => format!("cmux try {}", super::copy::shell_word(&branch)),
    })
}

fn run_share(global: &GlobalArgs, target: &str) -> i32 {
    let messages = super::messages();
    let Some(line) = share_line(target) else {
        let text = messages.not_found.replace("{target}", target);
        return super::failure("try.not_found", &text, global.output);
    };
    if global.output == OutputMode::Human {
        // The line alone on stdout (`cmux try N --share | pbcopy`), the words on stderr.
        println!("{line}");
        eprintln!("{}", messages.share_hint);
        return 0;
    }
    super::super::super::wire::print_local_success(&json!({ "line": line }), global.output)
}

/// Where side-instance.sh keeps copies when CMUX_SIDE_ROOT names no other folder.
const SIDE_ROOT: &str = "Library/Application Support/cmux-side";
/// The checkout `cmux try` keeps for itself, under the home folder.
const MANAGED: &str = "Library/Caches/cmux-next/app-try/repo";
/// Overrides the repository the managed checkout clones (a test's local repository, a mirror).
pub(super) const GIT_URL_ENV: &str = "CMUX_APP_TRY_GIT_URL";
const GIT_URL: &str = "https://github.com/manaflow-ai/cmux.git";
/// How far back the managed clone's history goes: far enough for a PR's fork point on feat-cmux-next.
const SHALLOW_SINCE: &str = "30 days ago";

/// One copy beside the person's cmux.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SideCopy {
    pub name: String,
    pub app: PathBuf,
    pub running: bool,
    /// Seconds since it was made (its marker's age).
    pub age_s: Option<u64>,
}

impl SideCopy {
    /// What the copy holds, in words: `pr-N` is a PR, `sha-X` a commit, `try-...` a working tree.
    pub(crate) fn what(&self) -> String {
        describe(&self.name)
    }
}

/// `name`'s meaning, from the names `cmux try` gives its copies.
pub(crate) fn describe(name: &str) -> String {
    let messages = super::messages();
    if let Some(number) = name.strip_prefix("pr-").filter(|n| n.bytes().all(|b| b.is_ascii_digit()))
    {
        return messages.copy_what_pr.replace("{pr}", number);
    }
    if let Some(sha) = name.strip_prefix("sha-") {
        return messages.copy_what_commit.replace("{commit}", sha);
    }
    if name.starts_with("try-") {
        return messages.copy_what_tree.to_owned();
    }
    messages.copy_what_other.to_owned()
}

/// The folder side-instance.sh keeps copies in.
pub(crate) fn side_root(home: Option<&Path>) -> Option<PathBuf> {
    std::env::var_os("CMUX_SIDE_ROOT")
        .filter(|root| !root.is_empty())
        .map(PathBuf::from)
        .or_else(|| home.map(|home| home.join(SIDE_ROOT)))
}

fn home() -> Option<PathBuf> {
    std::env::var_os("HOME").filter(|home| !home.is_empty()).map(PathBuf::from)
}

/// Every whole copy under `root`, by name (one a make did not finish is left out).
pub(crate) fn list(root: &Path) -> Vec<SideCopy> {
    let Ok(entries) = std::fs::read_dir(root) else { return Vec::new() };
    let now = SystemTime::now();
    let mut copies: Vec<SideCopy> = entries
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let dir = entry.path();
            let marker_path = dir.join(".side-instance");
            let marker = std::fs::read_to_string(&marker_path).ok()?;
            let field = |key: &str| {
                marker
                    .lines()
                    .find_map(|line| line.strip_prefix(&format!("{key}=")))
                    .map(str::to_owned)
            };
            if marker.lines().any(|line| line == "state=making") {
                return None;
            }
            let app = PathBuf::from(field("app")?);
            let age_s = std::fs::metadata(&marker_path)
                .and_then(|meta| meta.modified())
                .ok()
                .and_then(|made| now.duration_since(made).ok())
                .map(|age| age.as_secs());
            let pid = std::fs::read_to_string(dir.join("pid")).ok();
            let running = pid
                .as_deref()
                .and_then(|pid| pid.trim().parse::<u32>().ok())
                .is_some_and(|pid| runs_from(pid, &app));
            Some(SideCopy {
                name: entry.file_name().to_string_lossy().into_owned(),
                app,
                running,
                age_s,
            })
        })
        .collect();
    copies.sort_by(|a, b| a.name.cmp(&b.name));
    copies
}

/// Whether process `pid` runs the executable inside `app`.
fn runs_from(pid: u32, app: &Path) -> bool {
    let Ok(output) = Process::new("ps").args(["-o", "comm=", "-p", &pid.to_string()]).output()
    else {
        return false;
    };
    let exe = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    !exe.is_empty() && exe.starts_with(&format!("{}/Contents/MacOS/", app.display()))
}

/// The copies `which` names: `all`, a PR number (`pr-N`), or a copy's name. With nothing named, the one copy
/// there is. `Err` says why none was picked.
pub(crate) fn select<'a>(
    copies: &'a [SideCopy],
    which: Option<&str>,
) -> Result<Vec<&'a SideCopy>, String> {
    let messages = super::messages();
    let names = || copies.iter().map(|copy| copy.name.as_str()).collect::<Vec<_>>().join(", ");
    match which.map(str::trim) {
        _ if copies.is_empty() => Err(messages.copies_none.to_owned()),
        None | Some("") if copies.len() == 1 => Ok(copies.iter().collect()),
        None | Some("") => Err(messages.copies_pick.replace("{names}", &names())),
        Some("all") => Ok(copies.iter().collect()),
        Some(word) => {
            let word = word.trim_start_matches('#');
            let wanted = if !word.is_empty() && word.bytes().all(|b| b.is_ascii_digit()) {
                format!("pr-{word}")
            } else {
                word.to_owned()
            };
            copies.iter().find(|copy| copy.name == wanted).map(|copy| vec![copy]).ok_or_else(|| {
                messages.copies_unknown.replace("{name}", word).replace("{names}", &names())
            })
        }
    }
}

/// How long ago, in words a person reads: `5 min`, `3 h`, `2 d`.
pub(crate) fn age_words(seconds: u64) -> String {
    match seconds {
        0..=89 => "1 min".to_owned(),
        90..=5399 => format!("{} min", (seconds + 30) / 60),
        5400..=129_599 => format!("{} h", (seconds + 1800) / 3600),
        _ => format!("{} d", (seconds + 43_200) / 86_400),
    }
}

/// The list as a person reads it.
pub(crate) fn list_text(copies: &[SideCopy]) -> String {
    let messages = super::messages();
    if copies.is_empty() {
        return messages.copies_empty.to_owned();
    }
    let mut text = messages.copies_header.to_owned();
    for copy in copies {
        let state =
            if copy.running { messages.copy_state_running } else { messages.copy_state_stopped };
        let age = copy.age_s.map(age_words).unwrap_or_else(|| "?".to_owned());
        text.push_str(&format!(
            "\n  {:<14} {:<26} {:<9} {}",
            copy.name,
            copy.what(),
            state,
            messages.copy_age.replace("{age}", &age)
        ));
    }
    let first = copies[0].name.strip_prefix("pr-").unwrap_or(&copies[0].name);
    text.push('\n');
    text.push_str(&messages.copies_next.replace("{one}", first));
    text
}

pub(crate) fn json_of(copies: &[SideCopy]) -> Value {
    json!({
        "copies": copies.iter().map(|copy| json!({
            "name": copy.name,
            "what": copy.what(),
            "app": copy.app,
            "running": copy.running,
            "age_s": copy.age_s,
        })).collect::<Vec<_>>()
    })
}

/// `cmux try` with nothing after it: the copies there are.
pub(super) fn run_list(global: &GlobalArgs) -> i32 {
    let copies = side_root(home().as_deref()).map(|root| list(&root)).unwrap_or_default();
    if global.output == OutputMode::Human {
        println!("{}", list_text(&copies));
        return 0;
    }
    super::super::super::wire::print_local_success(&json_of(&copies), global.output)
}

/// `cmux try stop [N|NAME|all]`: quits each copy named and deletes it; the last one gone takes the managed
/// checkout with it.
pub(super) fn run_stop(global: &GlobalArgs, which: Option<&str>) -> i32 {
    let messages = super::messages();
    let root = side_root(home().as_deref());
    let copies = root.as_deref().map(list).unwrap_or_default();
    let picked = match select(&copies, which) {
        Ok(picked) => picked,
        Err(why) => return super::failure("try.no_copy", &why, global.output),
    };
    let Some(repo) = engine_checkout(global.output) else {
        return super::failure("try.no_checkout", messages.copy_managed_failed, global.output);
    };
    let mut stopped = Vec::new();
    for copy in picked {
        let status = Process::new("python3")
            .arg(repo.join(super::copy::ENGINE))
            .args(["stop", "--side", &copy.name, "--remove"])
            .current_dir(&repo)
            .stdout(Stdio::null())
            .status();
        if !status.is_ok_and(|status| status.success()) {
            let text = messages.copy_stop_named_failed.replace("{side}", &copy.name);
            return super::failure("try.stop_failed", &text, global.output);
        }
        stopped.push(copy.name.clone());
    }
    let left = root.as_deref().map(list).unwrap_or_default();
    let cleaned = left.is_empty() && remove_managed();
    let mut text = messages.copies_stopped.replace("{names}", &stopped.join(", "));
    if cleaned {
        text.push('\n');
        text.push_str(messages.copies_cleaned);
    }
    if global.output == OutputMode::Human {
        println!("{text}");
        return 0;
    }
    super::super::super::wire::print_local_success(
        &json!({ "stopped": stopped, "cleaned": cleaned }),
        global.output,
    )
}

/// `cmux try open N|NAME`: the copy in front, launched first when it is stopped.
pub(super) fn run_open(global: &GlobalArgs, which: Option<&str>) -> i32 {
    let messages = super::messages();
    let copies = side_root(home().as_deref()).map(|root| list(&root)).unwrap_or_default();
    let copy = match select(&copies, which) {
        Ok(picked) if picked.len() == 1 => picked[0].clone(),
        Ok(_) => return super::failure("try.no_copy", messages.copies_open_one, global.output),
        Err(why) => return super::failure("try.no_copy", &why, global.output),
    };
    let opened = if copy.running {
        Process::new("open").arg("-a").arg(&copy.app).status().is_ok_and(|status| status.success())
    } else {
        match engine_checkout(global.output) {
            Some(repo) => Process::new("bash")
                .arg(repo.join("scripts/cmux-next/side-instance.sh"))
                .args(["launch", &copy.name, "--front"])
                .stdout(Stdio::null())
                .status()
                .is_ok_and(|status| status.success()),
            None => false,
        }
    };
    if !opened {
        let text = messages.copy_open_failed.replace("{side}", &copy.name);
        return super::failure("try.open_failed", &text, global.output);
    }
    let text = messages.copy_opened.replace("{side}", &copy.name).replace("{what}", &copy.what());
    if global.output == OutputMode::Human {
        println!("{text}");
        return 0;
    }
    super::super::super::wire::print_local_success(
        &json!({ "side": copy.name, "app": copy.app, "opened": true }),
        global.output,
    )
}

// ------------------------------------------------------------------ the engine checkout

/// The managed checkout's folder.
pub(crate) fn managed_dir(home: &Path) -> PathBuf {
    home.join(MANAGED)
}

/// The checkout whose scripts run the copies: $CMUX_APP_TRY_REPO's, the one around this folder, else the
/// managed one (made or brought to feat-cmux-next's tip here). `None` when none could be had.
pub(super) fn engine_checkout(output: OutputMode) -> Option<PathBuf> {
    super::copy::named_checkout().or_else(|| managed(output).ok())
}

/// The managed checkout, cloned the first time and brought to feat-cmux-next's tip after.
pub(super) fn managed(output: OutputMode) -> Result<PathBuf, String> {
    let home = home().ok_or("HOME is not set")?;
    let dir = managed_dir(&home);
    let url = std::env::var(GIT_URL_ENV)
        .ok()
        .filter(|url| !url.trim().is_empty())
        .unwrap_or_else(|| GIT_URL.to_owned());
    let say = |text: &str| {
        if output == OutputMode::Human {
            eprintln!("{text}");
        }
    };
    let git = |args: &[&str]| -> Result<(), String> {
        let result = Process::new("git")
            .args(args)
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .output()
            .map_err(|error| format!("git: {error}"))?;
        if result.status.success() {
            Ok(())
        } else {
            Err(String::from_utf8_lossy(&result.stderr).trim().to_owned())
        }
    };
    let engine = dir.join(super::copy::ENGINE);
    if engine.is_file() {
        // Bring the engine to the tip; a failure (offline) keeps the one there.
        let path = dir.to_string_lossy().into_owned();
        let _ = git(&[
            "-C",
            &path,
            "fetch",
            "-q",
            "--no-tags",
            "origin",
            "+refs/heads/feat-cmux-next:refs/remotes/origin/feat-cmux-next",
        ])
        .and_then(|()| {
            git(&["-C", &path, "checkout", "-q", "--detach", "refs/remotes/origin/feat-cmux-next"])
        });
        return Ok(dir);
    }
    say(super::messages().copy_managed_cloning);
    let _ = std::fs::remove_dir_all(&dir);
    if let Some(parent) = dir.parent() {
        std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    let path = dir.to_string_lossy().into_owned();
    let since = format!("--shallow-since={SHALLOW_SINCE}");
    git(&[
        "clone",
        "-q",
        "--filter=blob:none",
        "--no-checkout",
        "--single-branch",
        "--branch",
        "feat-cmux-next",
        &since,
        &url,
        &path,
    ])?;
    git(&["-C", &path, "sparse-checkout", "set", "--no-cone", "/scripts/"])?;
    git(&["-C", &path, "checkout", "-q", "feat-cmux-next"])?;
    if engine.is_file() {
        Ok(dir)
    } else {
        Err(format!("{} has no {}", dir.display(), super::copy::ENGINE))
    }
}

/// Deletes the managed checkout (the last copy is gone); whether there was one.
fn remove_managed() -> bool {
    let Some(home) = home() else { return false };
    let dir = managed_dir(&home);
    dir.is_dir() && std::fs::remove_dir_all(&dir).is_ok()
}

// ------------------------------------------------------------------ a build requested on CI

/// How long `cmux try` waits for a build it requested, and how often it looks.
const BUILD_WAIT: Duration = Duration::from_secs(45 * 60);
const BUILD_POLL: Duration = Duration::from_secs(30);

/// The `gh workflow run` argv (after `gh`) that builds and publishes `commit`'s whole Release app, which
/// `cmux try` then opens (cmux-tui/<sha>/mac-app.json, reload-build.yml with release and publish).
pub(crate) fn build_request_argv(commit: &str) -> Vec<String> {
    let short = commit.get(..12).unwrap_or(commit);
    [
        "workflow",
        "run",
        "reload-build.yml",
        "-R",
        super::resolve::REPO,
        "--ref",
        "feat-cmux-next",
        "-f",
        &format!("tag=try-{short}"),
        "-f",
        &format!("ref={commit}"),
        "-f",
        "release=true",
        "-f",
        "publish=true",
    ]
    .iter()
    .map(|word| (*word).to_owned())
    .collect()
}

/// The `gh` line a person runs when `cmux try` could not request the build itself.
pub(crate) fn build_request_line(commit: &str) -> String {
    let mut line = "gh".to_owned();
    for word in build_request_argv(commit) {
        line.push(' ');
        line.push_str(&super::copy::shell_word(&word));
    }
    line
}

/// Requests `commit`'s build on CI with the person's `gh` login and waits until `ready` says it is
/// published, saying how long so far. `Err` is why it could not (and the line to run instead).
pub(super) fn request_build_and_wait(
    commit: &str,
    output: OutputMode,
    ready: impl Fn() -> bool,
) -> Result<(), String> {
    let messages = super::messages();
    let line = build_request_line(commit);
    let requested = Process::new("gh")
        .args(build_request_argv(commit))
        .stdin(Stdio::null())
        .output()
        .map_err(|_| messages.build_request_no_gh.replace("{line}", &line))?;
    if !requested.status.success() {
        let why = String::from_utf8_lossy(&requested.stderr).trim().to_owned();
        return Err(messages.build_request_refused.replace("{why}", &why).replace("{line}", &line));
    }
    let started = Instant::now();
    let say = |text: String| {
        if output == OutputMode::Human {
            eprintln!("{text}");
        }
    };
    say(messages.build_requested.replace("{commit}", commit.get(..12).unwrap_or(commit)));
    while started.elapsed() < BUILD_WAIT {
        std::thread::sleep(BUILD_POLL);
        if ready() {
            return Ok(());
        }
        let minutes = (started.elapsed().as_secs() / 60).to_string();
        say(messages.build_waiting.replace("{minutes}", &minutes));
    }
    Err(messages.build_wait_timeout.replace("{line}", &line))
}

#[cfg(test)]
#[path = "copies_tests.rs"]
mod tests;
