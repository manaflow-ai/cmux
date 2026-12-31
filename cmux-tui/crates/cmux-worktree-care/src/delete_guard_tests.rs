use super::*;
use crate::store::care_tests::scratch;

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

#[test]
fn refuses_paths_outside_the_managed_folder() {
    let home = scratch("guard-outside");
    let managed = home.join("worktree");
    let outside = home.join("other/keep.txt");
    write(&managed.join("out/node_modules/pkg.js"), "build");
    write(&outside, "keep");
    assert!(check_delete(&managed.join("out/node_modules"), &managed, false).is_ok());
    let error = check_delete(&outside, &managed, false).unwrap_err();
    assert!(error.contains("outside managed folder"), "{error}");
    assert!(outside.exists());
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn refuses_agent_transcript_paths() {
    let home = scratch("guard-transcripts");
    let claude = home.join(".claude/projects/-p/session.jsonl");
    let codex = home.join(".codex/sessions/2026/01/02/rollout.jsonl");
    write(&claude, "{}");
    write(&codex, "{}");
    for path in [&claude, &codex] {
        let error = check_delete(path, &home, false).unwrap_err();
        assert!(error.contains("agent transcript"), "{error}");
        assert!(is_agent_transcript_path(path));
    }
    // Only the transcript family itself passes `allow_agent_transcripts`.
    assert!(check_delete(&claude, &home, true).is_ok());
    assert!(check_delete(&claude, &home.join(".claude/projects"), true).is_ok());
    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[test]
fn refuses_links_and_worktrees_inside_agent_folders() {
    let home = scratch("guard-links");
    let target = home.join("elsewhere/keep.txt");
    write(&target, "keep");
    let link = home.join("worktree/node_modules");
    std::fs::create_dir_all(link.parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(home.join("elsewhere"), &link).unwrap();
    let error = check_delete(&link, &home.join("worktree"), false).unwrap_err();
    assert!(error.contains("refusing to delete link"), "{error}");
    assert!(target.exists());

    let fake = home.join(".claude/projects/-p");
    write(&fake.join("session.jsonl"), "{}");
    let error = check_worktree(&fake).unwrap_err();
    assert!(error.contains("agent transcript"), "{error}");
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn transcript_marker_needs_the_full_two_folder_pair() {
    // The two-element window the guard matches on: both folder names, in order.
    for marked in [
        ".claude/projects",
        "/home/person/.claude/projects",
        "/tmp/agent-home/.claude/projects/-p/session.jsonl",
        ".codex/sessions",
        "/home/person/.codex/sessions/2026/01/02/rollout.jsonl",
    ] {
        assert!(is_agent_transcript_path(Path::new(marked)), "should mark {marked}");
    }
    for plain in [
        ".claude",
        "projects",
        ".codex",
        "sessions",
        ".claude/settings.json",
        ".claude/worktrees/feature",
        ".claude/foo/projects",
        "projects/.claude",
        ".codex/other",
        "codex/sessions",
        "claude/projects",
    ] {
        assert!(!is_agent_transcript_path(Path::new(plain)), "should not mark {plain}");
    }
}

#[test]
fn refuses_a_transcript_nested_several_levels_below_the_target() {
    let home = scratch("guard-nested-transcript");
    // The stale-parent shape from the review: the target's own path carries no
    // marker, while a transcript folder sits several levels below it.
    let parent = home.join("agent-home");
    let claude = parent.join("profiles/a/.claude/projects/-p/session.jsonl");
    let codex = parent.join("profiles/b/.codex/sessions/2026/01/02/rollout.jsonl");
    write(&claude, "{}");
    write(&codex, "{}");

    let error = check_delete(&parent, &home, false).unwrap_err();
    assert!(error.contains("agent transcript"), "{error}");
    // The guard refuses the whole parent; nothing below it may be removed.
    assert!(parent.exists());
    assert!(claude.exists());
    assert!(codex.exists());

    // A nested transcript protects a worktree folder the same way.
    let worktree = home.join("worktrees/ended");
    let nested = worktree.join("deep/.claude/projects/-p/session.jsonl");
    write(&nested, "{}");
    let error = check_worktree(&worktree).unwrap_err();
    assert!(error.contains("agent transcript"), "{error}");
    assert!(nested.exists());

    // The transcript family's own opt-in still applies to the transcript file.
    assert!(check_delete(&claude, &home, true).is_ok());
    let _ = std::fs::remove_dir_all(&home);
}

#[test]
fn a_plain_folder_without_transcripts_still_deletes() {
    let home = scratch("guard-plain-tree");
    let plain = home.join("agent-home");
    write(&plain.join("cache/blob.bin"), "data");
    write(&plain.join("profiles/a/settings.json"), "{}");
    // Agent configuration that is not a transcript folder is not protected.
    write(&plain.join("profiles/a/.claude/settings.json"), "{}");

    assert!(check_delete(&plain, &home, false).is_ok());
    std::fs::remove_dir_all(&plain).unwrap();
    assert!(!plain.exists());
    let _ = std::fs::remove_dir_all(&home);
}

#[cfg(unix)]
#[test]
fn an_unreadable_tree_keeps_the_target_when_the_scan_cannot_finish() {
    use std::os::unix::fs::PermissionsExt;
    let home = scratch("guard-denied-tree");
    let target = home.join("agent-home");
    let locked = target.join("locked");
    write(&locked.join("inside.txt"), "x");
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();

    let result = check_delete(&target, &home, false);

    // Restore access before asserting, so a failure cannot leak an unreadable dir.
    std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).unwrap();

    if unsafe { libc::geteuid() } == 0 {
        // Root bypasses the permission bits, so the scan reads the tree.
        assert!(result.is_ok(), "{result:?}");
    } else {
        let error = result.unwrap_err();
        assert!(error.contains("agent transcript"), "{error}");
        assert!(target.exists());
        assert!(locked.join("inside.txt").exists());
    }
    let _ = std::fs::remove_dir_all(&home);
}
