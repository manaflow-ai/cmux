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
