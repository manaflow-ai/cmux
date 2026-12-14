//! Developer-only commands that launch local tooling.
//!
//! These commands are deliberately outside the resource grammar. They are
//! explicit, opt-in process launches and never discover or mutate a cmux
//! daemon on their own.

use cmux_process::Command;
use std::env;
use std::path::{Path, PathBuf};

use super::surface::Surface;

#[cfg(unix)]
mod faults;
#[cfg(unix)]
mod load;
#[cfg(unix)]
pub(super) use load::parent_gone;

const UI_LAYER_REPO_ENV: &str = "CMUX_UI_LAYER_REPO";

/// The branch a launcher whose script this checkout predates runs from (fresh_fallback).
const FRESH_BASE: &str = "feat-cmux-next";

/// A checkout launcher the curated `cmux` surface runs for a pair of words.
struct Launcher {
    words: [&'static str; 2],
    script: &'static str,
    /// Only a Debug or DEV cmux runs it.
    dev_only: bool,
    /// It opens windows, so only a Mac runs it.
    macos_only: bool,
    /// A checkout older than the script still runs it: from a worktree of origin's FRESH_BASE under that
    /// checkout's git dir, fetched now. `cmux ios verify` failed in a lane's stale checkout ("no
    /// scripts/ci/ios-verify.sh"; merge-flow lane, 2026-11-29), and its loop verifies a PR by number, so
    /// which checkout starts it does not matter.
    fresh_fallback: bool,
}

const LAUNCHERS: [Launcher; 3] = [
    Launcher {
        words: ["dev", "ui-host"],
        script: "Prototypes/UiLayerHost/launch.sh",
        dev_only: true,
        macos_only: true,
        fresh_fallback: false,
    },
    // The view shell: the UI in real windows on the mock host (Prototypes/ViewShell/README.md). It
    // reads nothing of the person's data but their theme, so any build may open it.
    Launcher {
        words: ["preview", "open"],
        script: "Prototypes/ViewShell/launch.sh",
        dev_only: false,
        macos_only: true,
        fresh_fallback: false,
    },
    // The iOS verify loop (scripts/ci/ios_verify.py): proves a pull request's affected iOS flows on its
    // head on the fleet's warm simulators and posts the proof the `cmux/ios-fast` gate needs. It drives
    // fleet Macs through cmux-ci, so it runs from any checkout, a Linux lane VM included.
    Launcher {
        words: ["ios", "verify"],
        script: "scripts/ci/ios-verify.sh",
        dev_only: false,
        macos_only: false,
        fresh_fallback: true,
    },
];

/// Handles `cmux dev ui-host`, `cmux preview open` and `cmux ios verify` before the normal daemon/resource parser.
///
/// The commands are available only through the curated `cmux` surface. A
/// `cmux-tui` invocation with the same words remains an ordinary usage error.
pub(super) fn run_if_requested(args: &[String], surface: Surface) -> Option<i32> {
    if surface != Surface::Cmux {
        return None;
    }
    // `cmux dev stress-mock`: hundreds of mock Codex chats in a tagged DEV app (stress_mock.rs).
    #[cfg(unix)]
    if let Some(code) = super::stress_mock::run_if_requested(args, surface) {
        return Some(code);
    }
    // The Dev Knobs' helpers (cmux-config `dev_knobs.rs`): `cmux dev load` holds CPU and memory
    // load for the app, `cmux dev faults` sets the daemon's injected faults. Hidden: not in help.
    #[cfg(unix)]
    if let Some(code) = load::run_if_requested(args).or_else(|| faults::run_if_requested(args)) {
        return Some(code);
    }
    LAUNCHERS.iter().find_map(|launcher| {
        requested_rest(args, launcher).map(|rest| run_launcher(launcher, rest))
    })
}

/// The words after the launcher's two words, when `args` start with them.
fn requested_rest<'a>(args: &'a [String], launcher: &Launcher) -> Option<&'a [String]> {
    let (head, rest) = args.split_at_checked(launcher.words.len())?;
    head.iter().map(String::as_str).eq(launcher.words).then_some(rest)
}

/// Whether `args` start a launcher (it runs a checkout's script before reading `--help`).
pub(super) fn is_requested(args: &[String]) -> bool {
    LAUNCHERS.iter().any(|launcher| requested_rest(args, launcher).is_some())
}

fn run_launcher(launcher: &Launcher, args: &[String]) -> i32 {
    let name = launcher.words.join(" ");
    if launcher.dev_only && !is_dev_build() {
        eprintln!(
            "cmux: `{name}` requires a Debug or DEV cmux build; it is unavailable in release builds"
        );
        return 1;
    }
    if launcher.macos_only && env::consts::OS != "macos" {
        eprintln!("cmux: `{name}` runs on a developer Mac; this host is not macOS");
        return 1;
    }

    let found = repository_root(launcher.script).or_else(|error| {
        if !launcher.fresh_fallback {
            return Err(error);
        }
        let current = env::current_dir().map_err(|_| error.clone())?;
        fresh_repository(&current, launcher.script).map_err(|fresh| format!("{error}; {fresh}"))
    });
    let repository = match found {
        Ok(path) => path,
        Err(error) => {
            eprintln!("cmux: `{name}`: {error}");
            return 1;
        }
    };
    let script = repository.join(launcher.script);
    let status =
        Command::new("/bin/bash").arg(&script).args(args).current_dir(&repository).status();
    match status {
        Ok(status) => status.code().unwrap_or(1),
        Err(error) => {
            eprintln!("cmux: `{name}` could not start the launcher: {error}");
            1
        }
    }
}

fn is_dev_build() -> bool {
    if cfg!(debug_assertions) {
        return true;
    }
    let executable = env::current_exe().ok();
    crate::app_identity::AppIdentity::detect(|key| env::var(key).ok(), executable.as_deref())
        .and_then(|identity| identity.bundle_id)
        .is_some_and(|bundle| crate::app_identity::is_debug_bundle(&bundle))
}

fn repository_root(script: &str) -> Result<PathBuf, String> {
    if let Some(value) = env::var_os(UI_LAYER_REPO_ENV) {
        let path = PathBuf::from(value);
        if !path.is_absolute() {
            return Err(format!("{UI_LAYER_REPO_ENV} must be an absolute checkout path"));
        }
        return validate_repository(path, script);
    }

    let current = env::current_dir()
        .map_err(|error| format!("cannot read the current directory: {error}"))?;
    current
        .ancestors()
        .find_map(|candidate| validate_repository(candidate.to_path_buf(), script).ok())
        .ok_or_else(|| {
            format!("run it from a cmux checkout or set {UI_LAYER_REPO_ENV} to the checkout path")
        })
}

/// A worktree of origin's FRESH_BASE holding `script`, made (or moved to the fetched tip) under the git dir of
/// the checkout `start` is in: the launcher's script for a checkout that predates it.
fn fresh_repository(start: &Path, script: &str) -> Result<PathBuf, String> {
    let git = |dir: &Path, args: &[&str]| -> Result<String, String> {
        let out = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .map_err(|error| format!("cannot run git: {error}"))?;
        if out.status.success() {
            Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
        } else {
            Err(format!(
                "git {} failed: {}",
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            ))
        }
    };
    let top = PathBuf::from(
        git(start, &["rev-parse", "--show-toplevel"])
            .map_err(|_| format!("{} is not in a git checkout", start.display()))?,
    );
    let tip = format!("origin/{FRESH_BASE}");
    // A failed fetch (offline) still runs from the last fetched tip when it holds the script.
    let fetched = git(&top, &["fetch", "-q", "--no-recurse-submodules", "origin", FRESH_BASE]);
    if git(&top, &["cat-file", "-e", &format!("{tip}:{script}")]).is_err() {
        return Err(match fetched {
            Err(error) => error,
            Ok(_) => format!("{tip} has no {script}"),
        });
    }
    let common =
        PathBuf::from(git(&top, &["rev-parse", "--path-format=absolute", "--git-common-dir"])?);
    let tree = common.join("cmux-launcher").join(FRESH_BASE);
    let _ = git(&top, &["worktree", "prune"]);
    if tree.join(".git").exists() {
        git(&tree, &["checkout", "-q", "--force", "--detach", &tip])?;
    } else {
        let path = tree.to_string_lossy().into_owned();
        git(&top, &["worktree", "add", "-q", "--force", "--detach", &path, &tip])?;
    }
    eprintln!("cmux: this checkout has no {script}; running it from {tip} in {}", tree.display());
    validate_repository(tree, script)
}

fn validate_repository(path: PathBuf, script: &str) -> Result<PathBuf, String> {
    if path.join(script).is_file() {
        Ok(path)
    } else {
        Err(format!("no {script} under {}", path.display()))
    }
}

#[cfg(test)]
#[path = "dev_tests.rs"]
mod tests;
