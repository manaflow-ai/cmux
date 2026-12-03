//! `cmux app try ours/<name>`: our own branch's published Release app, beside the person's cmux.
//!
//! Leo (2026-12-02): "like we can make a branch on our own" / "we can just accumulate a stack of them". The
//! branches under `ours/` (`ours/next` is feat-cmux-next plus our held PRs) are tried next to
//! the NIGHTLY, never in its place: the in-place path (app_build.rs) would give the stack the NIGHTLY's own
//! identity, sessions and updates. Here the published app (`cmux-tui/<commit>/mac-app.json`, the same signed
//! file and zip the in-place path checks) is unpacked with its own identity, then made a side instance by the
//! checkout's `scripts/cmux-next/side-instance.sh` (its own bundle id, data, socket, daemon and settings, as
//! `cmux app try .` and a PR's copy are) and opened in front. The NIGHTLY is not touched; `cmux app try
//! ours/next` again replaces the copy with the branch's newer build.

use std::path::{Path, PathBuf};
use std::time::Instant;

use cmux_process::Command as Process;
use serde_json::json;

use super::super::super::{GlobalArgs, OutputMode};
use super::app_build::{self, AppPayload};
use super::live::{Phases, Store};

/// The branches tried beside the running app, never in its place.
pub(super) const BESIDE_PREFIX: &str = "ours/";
/// The side-instance tool in the checkout (copy.rs's engine runs it too).
pub(super) const SIDE_INSTANCE: &str = "scripts/cmux-next/side-instance.sh";

/// Whether `target` (the word `cmux app try` was given) only ever goes beside the running app (`--in-place`
/// is refused for it).
pub(super) fn always(target: &str) -> bool {
    target.starts_with(BESIDE_PREFIX) && target.len() > BESIDE_PREFIX.len()
}

/// Whether a try of `target` goes beside without `--beside` or `--in-place`: every branch does (a branch
/// is someone's work in progress, tried next to the person's own cmux), a PR or a commit keeps its path.
pub(super) fn by_default(target: &str, spec: &super::resolve::Spec) -> bool {
    always(target) || matches!(spec, super::resolve::Spec::Branch(_))
}

/// Why a beside try of `target` at `commit` stops: it has no published Release app.
pub(super) fn no_build(target: &str, commit: &str) -> String {
    let opt_out = if always(target) {
        format!("an {BESIDE_PREFIX} branch runs only beside your cmux, never in its place")
    } else {
        "--in-place tries it in place of this app instead".to_owned()
    };
    format!(
        "{target} ({commit}) has no published Release app to run beside your cmux (reload-build with release and publish); {opt_out}"
    )
}

/// The side instance's name for `target`: `ours/next` is `ours-next`, so each try of a branch replaces its own copy.
pub(super) fn side_name(target: &str) -> String {
    let mut slug = String::new();
    for c in target.to_ascii_lowercase().chars() {
        let c = if c.is_ascii_lowercase() || c.is_ascii_digit() { c } else { '-' };
        if !(c == '-' && slug.ends_with('-')) {
            slug.push(c);
        }
    }
    let slug: String = slug.trim_matches('-').chars().take(40).collect();
    let slug = slug.trim_end_matches('-').to_owned();
    if slug.is_empty() { "ours".to_owned() } else { slug }
}

/// The side instance's label for `target`: side-instance.sh takes letters, digits, spaces and `# . _ -`, so
/// every other character (the `/` of `ours/next`) becomes `-`.
pub(super) fn label_for(target: &str) -> String {
    let kept: String = target
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || " #._-".contains(c) { c } else { '-' })
        .collect();
    format!("cmux {kept}")
}

/// side-instance.sh's words for making the copy of `app` and opening it in front.
pub(super) fn make_args(side: &str, app: &Path, label: &str) -> Vec<String> {
    vec![
        "make".into(),
        side.into(),
        "--from".into(),
        app.to_string_lossy().into_owned(),
        "--label".into(),
        label.into(),
    ]
}

fn side_instance(repo: &Path, words: &[String]) -> Result<String, String> {
    let output = Process::new("bash")
        .arg(repo.join(SIDE_INSTANCE))
        .args(words)
        .current_dir(repo)
        .output()
        .map_err(|e| format!("{SIDE_INSTANCE}: {e}"))?;
    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_owned())
    } else {
        let err = String::from_utf8_lossy(&output.stderr);
        let tail: Vec<&str> = err.lines().rev().take(6).collect();
        Err(format!(
            "{SIDE_INSTANCE} {}: {}",
            words.first().map_or("", String::as_str),
            tail.into_iter().rev().collect::<Vec<_>>().join("; ")
        ))
    }
}

/// Puts `payload` (the published app of `commit`, which `target` resolved to) beside the running app and opens it.
pub(super) fn run(
    global: &GlobalArgs,
    store: &Store,
    target: &str,
    commit: &str,
    payload: &AppPayload,
    base: &str,
    dry_run: bool,
) -> i32 {
    let side = side_name(target);
    let label = label_for(target);
    let started = Instant::now();
    let Some(repo) = super::copy::pull_checkout() else {
        let text = format!(
            "cmux app try {target} runs beside your cmux through a cmux checkout's {SIDE_INSTANCE}: run it in one, or set {}",
            super::copy::REPO_ENV
        );
        return super::failure("try.no_checkout", &text, global.output);
    };
    let plan = format!(
        "Beside your cmux: {}'s Release build (CI run {}) as the side instance `{side}` (\"{label}\"), its own bundle id, data and socket; your cmux is not touched.",
        super::short(commit),
        if payload.run_id.is_empty() { "?" } else { payload.run_id.as_str() },
    );
    if dry_run {
        if global.output == OutputMode::Human {
            println!("{plan}");
            println!("{}", super::messages().dry_run);
            return 0;
        }
        let value = json!({ "path": "beside", "commit": commit, "side": side, "label": label, "run_id": payload.run_id });
        return super::super::super::wire::print_local_success(&value, global.output);
    }
    if global.output == OutputMode::Human {
        println!("{plan}");
    }
    let mut phases = Phases::default();
    let result = (|| -> Result<(PathBuf, String), String> {
        let (_root, app) = app_build::unpack(store, payload, base, &mut phases)?;
        let t = Instant::now();
        side_instance(&repo, &make_args(&side, &app, &label))?;
        phases.add("make", t);
        let t = Instant::now();
        side_instance(&repo, &["launch".into(), side.clone(), "--front".into()])?;
        phases.add("launch", t);
        let socket = side_instance(&repo, &["socket".into(), side.clone()]).unwrap_or_default();
        Ok((app, socket))
    })();
    match result {
        Ok((_app, socket)) => {
            let text = format!(
                "{label} ({}) runs beside your cmux in {:.0} s. Drive it: cmux --app-socket {} ...; quit and delete it: bash {} stop {side}",
                super::short(commit),
                started.elapsed().as_secs_f64(),
                if socket.is_empty() { "SOCKET" } else { socket.as_str() },
                repo.join(SIDE_INSTANCE).display(),
            );
            if global.output == OutputMode::Human {
                println!("{text}");
                return 0;
            }
            let value = json!({
                "path": "beside", "commit": commit, "side": side, "label": label, "socket": socket,
                "run_id": payload.run_id, "phases": phases.json(), "message": text,
            });
            super::super::super::wire::print_local_success(&value, global.output)
        }
        Err(error) => {
            let text = super::messages()
                .failed
                .replace("{commit}", super::short(commit))
                .replace("{error}", &error);
            super::failure("try.failed", &text, global.output)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_our_branches_always_go_beside() {
        assert!(always("ours/next"));
        assert!(always("ours/next-wip"));
        assert!(!always("ours/"));
        assert!(!always("feat-cmux-next"));
        assert!(!always("lane/ours/next"));
        assert!(!always("72473"));
    }

    #[test]
    fn a_branch_goes_beside_by_default_a_pr_or_commit_does_not() {
        use super::super::resolve::classify;
        let by = |t: &str| by_default(t, &classify(t).unwrap());
        assert!(by("ours/next"));
        assert!(by("feat-cmux-next"));
        assert!(by("lane/app-try"));
        assert!(!by("72473"));
        assert!(!by("#72473"));
        assert!(!by("b69f56c9ccbb"));
    }

    #[test]
    fn no_build_names_the_way_out() {
        assert!(no_build("ours/next", "abc1234").contains("only beside"));
        assert!(no_build("lane/x", "abc1234").contains("--in-place"));
    }

    #[test]
    fn a_branch_names_its_own_side_instance() {
        assert_eq!(side_name("ours/next"), "ours-next");
        assert_eq!(side_name("ours/next-wip"), "ours-next-wip");
        assert_eq!(side_name("ours//Odd_Name"), "ours-odd-name");
    }

    #[test]
    fn the_label_holds_only_what_side_instance_takes() {
        assert_eq!(label_for("ours/next"), "cmux ours-next");
        assert_eq!(label_for("lane/a+b"), "cmux lane-a-b");
        assert_eq!(label_for("#72473"), "cmux #72473");
        let ok = |c: char| c.is_ascii_alphanumeric() || " #._-".contains(c);
        assert!(label_for("feat/x:y@z").chars().all(ok));
    }

    #[test]
    fn the_copy_is_made_from_the_unpacked_build_with_its_label() {
        let words = make_args("ours-next", Path::new("/s/unpacked/cmux.app"), "cmux ours/next");
        assert_eq!(
            words,
            ["make", "ours-next", "--from", "/s/unpacked/cmux.app", "--label", "cmux ours/next"]
        );
    }
}
