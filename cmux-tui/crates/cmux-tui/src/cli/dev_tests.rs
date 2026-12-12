use super::*;

fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_string()).collect()
}

#[test]
fn only_curated_surface_handles_ui_layer_command() {
    let args = strings(&["dev", "ui-host"]);
    assert!(is_requested(&args));
    assert!(run_if_requested(&args, Surface::CmuxTui).is_none());
}

#[test]
fn forwards_launcher_arguments() {
    assert!(is_requested(&strings(&["dev", "ui-host", "--watch"])));
    assert!(is_requested(&strings(&["preview", "open", "--size", "1280x800"])));
    assert!(!is_requested(&strings(&["preview"])));
    assert!(!is_requested(&strings(&["open", "preview"])));
    assert!(!is_requested(&strings(&["dev"])));
    assert!(!is_requested(&strings(&["ui-host", "dev"])));
    assert!(is_requested(&strings(&["ios", "verify", "--pr", "60152"])));
    assert!(!is_requested(&strings(&["ios"])));
}

#[test]
fn ios_verify_runs_off_macos_and_in_release_builds() {
    let launcher = LAUNCHERS.iter().find(|launcher| launcher.words == ["ios", "verify"]).unwrap();
    assert_eq!(launcher.script, "scripts/ci/ios-verify.sh");
    assert!(!launcher.dev_only);
    assert!(!launcher.macos_only);
    assert!(launcher.fallback_help.is_some());
}

fn git(dir: &std::path::Path, args: &[&str]) -> String {
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_AUTHOR_NAME", "t")
        .env("GIT_AUTHOR_EMAIL", "t@t")
        .env("GIT_COMMITTER_NAME", "t")
        .env("GIT_COMMITTER_EMAIL", "t@t")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

/// A checkout older than the script (merge-flow lane, 2026-11-29: a lane's stale checkout had no
/// scripts/ci/ios-verify.sh) runs it from a fetched worktree of origin's feat-cmux-next.
#[test]
fn a_checkout_older_than_the_script_runs_it_from_a_fresh_worktree() {
    let tmp = std::env::temp_dir().join(format!("cmux-dev-fresh-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).unwrap();
    let origin = tmp.join("origin.git");
    let origin_s = origin.to_string_lossy().into_owned();
    git(&tmp, &["init", "-q", "--bare", "-b", FRESH_BASE, &origin_s]);
    let old = tmp.join("old");
    git(&tmp, &["clone", "-q", &origin_s, &old.to_string_lossy()]);
    std::fs::write(old.join("README"), "old\n").unwrap();
    git(&old, &["add", "README"]);
    git(&old, &["commit", "-qm", "old"]);
    git(&old, &["push", "-q", "origin", &format!("HEAD:{FRESH_BASE}")]);
    let script = "scripts/ci/ios-verify.sh";
    assert!(fresh_repository(&old, script).is_err(), "origin has no script yet");
    let new = tmp.join("new");
    git(&tmp, &["clone", "-q", &origin_s, &new.to_string_lossy()]);
    std::fs::create_dir_all(new.join("scripts/ci")).unwrap();
    std::fs::write(new.join(script), "#!/bin/bash\n").unwrap();
    git(&new, &["add", "."]);
    git(&new, &["commit", "-qm", "script"]);
    git(&new, &["push", "-q", "origin", &format!("HEAD:{FRESH_BASE}")]);
    let tree = fresh_repository(&old, script).unwrap();
    assert!(tree.join(script).is_file());
    assert!(!old.join(script).exists(), "the old checkout itself is untouched");
    assert_eq!(fresh_repository(&old, script).unwrap(), tree, "the worktree is reused");
    let _ = std::fs::remove_dir_all(&tmp);
}
