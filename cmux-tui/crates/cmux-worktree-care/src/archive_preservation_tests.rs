use super::*;
use crate::store::care_tests::scratch;
use std::cell::RefCell;

#[test]
fn trim_checks_each_output_before_deleting_it() {
    let root = scratch("trim-preservation");
    for name in ["first", "protected"] {
        std::fs::create_dir_all(root.join(name)).unwrap();
        std::fs::write(root.join(name).join("keep.txt"), "local data").unwrap();
    }
    let facts =
        Facts { build_output: vec!["first/".into(), "protected/".into()], ..Facts::default() };
    let worktree = Worktree {
        path: root.clone(),
        branch: None,
        head: None,
        locked: false,
        prunable: false,
        facts: Ok(facts.clone()),
    };
    let checked = RefCell::new(Vec::new());
    let preserve = |path: &Path| {
        checked.borrow_mut().push(path.to_path_buf());
        assert!(path.join("keep.txt").exists());
        if path == root.join("protected") { Err("protected descendant".into()) } else { Ok(()) }
    };
    let error = trim_guarded(&worktree, &facts, &|| Ok(Vec::new()), &preserve).unwrap_err();
    assert!(error.contains("protected descendant"));
    assert_eq!(*checked.borrow(), vec![root.join("first"), root.join("protected")]);
    assert!(!root.join("first").exists());
    assert_eq!(std::fs::read_to_string(root.join("protected/keep.txt")).unwrap(), "local data");
}

#[test]
fn trim_leaves_agent_transcripts_outside_the_worktree() {
    let home = scratch("trim-transcripts");
    let transcript = home.join(".claude/projects/-p/session.jsonl");
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, "{\"message\":\"keep\"}\n").unwrap();
    let path = home.join("worktrees/app");
    std::fs::create_dir_all(path.join("node_modules/pkg")).unwrap();
    std::fs::write(path.join("node_modules/pkg/index.js"), "build").unwrap();
    let facts =
        Facts { build_output: vec!["node_modules/".into()], ..Facts::default() };
    let worktree = Worktree {
        path: path.clone(),
        branch: None,
        head: None,
        locked: false,
        prunable: false,
        facts: Ok(facts.clone()),
    };
    trim_guarded(&worktree, &facts, &|| Ok(Vec::new()), &|_| Ok(())).unwrap();
    assert!(!path.join("node_modules").exists());
    assert!(path.exists());
    assert_eq!(
        std::fs::read_to_string(&transcript).unwrap(),
        "{\"message\":\"keep\"}\n"
    );
}

fn git(root: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0"])
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(["-c", "core.hooksPath=/dev/null"])
        .args(args)
        .current_dir(root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

#[test]
fn preservation_refusal_after_archival_keeps_worktree_and_discards_archive() {
    let root = scratch("reclaim-preservation");
    let main = root.join("main");
    std::fs::create_dir_all(&main).unwrap();
    git(&main, &["init", "-q", "-b", "main"]);
    std::fs::write(main.join("data"), "original").unwrap();
    git(&main, &["add", "data"]);
    git(&main, &["commit", "-qm", "initial"]);
    let path = root.join("worktree");
    git(&main, &["worktree", "add", "-q", "-b", "local", path.to_str().unwrap()]);
    std::fs::write(path.join("data"), "uncommitted").unwrap();
    let store = Store::open(root.join("store")).unwrap();
    let memo = std::sync::Arc::new(crate::inventory::FinishedMemo::load(store.finished_path()));
    let repo = crate::inventory::scan_with_memo(&main.join(".git"), &[], memo).unwrap();
    let worktree = repo.worktrees.iter().find(|wt| wt.path == path).unwrap();
    let facts = worktree.facts.as_ref().unwrap();
    let preserve = |checked: &Path| {
        assert_eq!(checked, path);
        assert_eq!(store.list().len(), 1, "the final check must follow archival");
        Err("protected descendant".into())
    };
    let error = reclaim_guarded(
        &repo,
        worktree,
        facts,
        Action::Archive,
        "test",
        &store,
        &|| Ok(Vec::new()),
        &|_| Ok(None),
        &preserve,
    )
    .unwrap_err();
    assert!(error.contains("protected descendant"), "{error}");
    assert_eq!(std::fs::read_to_string(path.join("data")).unwrap(), "uncommitted");
    assert!(store.list().is_empty(), "refused removal must discard its manifest");
    assert!(git(&main, &["for-each-ref", "refs/cmux/archive/"]).is_empty());
}

#[test]
fn archive_add_refuses_irreversible_line_endings() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("repo");
    std::fs::create_dir(&root).unwrap();
    git(&root, &["init", "-q"]);
    git(&root, &["config", "core.safecrlf", "false"]);
    git(&root, &["config", "core.autocrlf", "false"]);
    std::fs::write(root.join(".gitignore"), "local.*\n").unwrap();
    std::fs::write(root.join(".gitattributes"), "*.txt text eol=lf\n*.bin -text\n").unwrap();
    git(&root, &["add", ".gitignore", ".gitattributes"]);
    let store = Store::open(tmp.path().join("store")).unwrap();
    let hooks = empty_hooks(&store).unwrap();
    let wt = WriteGit { root: &root, overrides: &[], hooks: &hooks };
    let index = root.join(".git/index");
    let before = std::fs::read(&index).unwrap();
    let capture = |name: &str, bytes: &[u8]| {
        let path = root.join(name);
        std::fs::write(&path, bytes).unwrap();
        let facts = Facts {
            git_dir: root.join(".git"),
            ignored_data: if name.starts_with("local.") { vec![name.into()] } else { Vec::new() },
            ..Facts::default()
        };
        let result = trees(&wt, &facts, &store, "line-endings");
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
        assert_eq!(std::fs::read(&index).unwrap(), before);
        std::fs::remove_file(path).unwrap();
        result
    };

    for name in ["local.txt", "draft.txt"] {
        let error = capture(name, b"one\r\ntwo\r\n").unwrap_err();
        assert!(error.contains(name), "{error}");
    }
    capture("local.txt", b"one\ntwo\n").unwrap();
    capture("local.bin", b"one\r\ntwo\r\n").unwrap();
    assert_eq!(git(&root, &["config", "core.safecrlf"]), "false");
}
