use super::*;
use std::fs;
use std::process::Command;

fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git").arg("-C").arg(dir).args(args).output().unwrap().status.success();
    assert!(ok, "git {args:?}");
}

/// A checkout with an ignored `target/` beside its `Cargo.toml`, and a cache folder holding one
/// week-old entry.
fn fixture() -> (tempfile::TempDir, PathBuf, PathBuf) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("repo");
    fs::create_dir_all(root.join("target/debug")).unwrap();
    fs::write(root.join("Cargo.toml"), "[package]\n").unwrap();
    fs::write(root.join(".gitignore"), "target/\n").unwrap();
    fs::write(root.join("target/debug/big"), vec![0u8; 4096]).unwrap();
    git(&root, &["init", "-q"]);
    git(&root, &["add", "Cargo.toml", ".gitignore"]);
    let cache = tmp.path().join("cache");
    fs::create_dir_all(cache.join("old")).unwrap();
    fs::write(cache.join("old/blob"), vec![0u8; 1024]).unwrap();
    let old = std::time::SystemTime::now() - std::time::Duration::from_secs(8 * 24 * 3600);
    for p in [cache.join("old/blob"), cache.join("old")] {
        fs::File::open(&p).unwrap().set_modified(old).unwrap();
    }
    (tmp, root, cache)
}

#[test]
fn without_apply_it_prints_the_plan_and_removes_nothing() {
    let (tmp, root, cache) = fixture();
    let applied =
        run_at(&root, vec![cache.clone()], tmp.path(), NeverDelete::default(), false, false);
    assert!(!applied.enabled);
    assert!(applied.removed.is_empty());
    assert!(root.join("target").exists() && cache.join("old").exists());
    let out = lines(&applied);
    assert!(out.iter().any(|l| l.starts_with("would remove") && l.ends_with("target")), "{out:?}");
    assert!(out.last().unwrap().contains("plan only"), "{out:?}");
}

#[test]
fn with_apply_it_removes_the_plan_and_says_so() {
    let (tmp, root, cache) = fixture();
    let applied =
        run_at(&root, vec![cache.clone()], tmp.path(), NeverDelete::default(), true, false);
    assert!(!root.join("target").exists());
    assert!(root.join("Cargo.toml").exists() && root.join(".gitignore").exists());
    let out = lines(&applied);
    assert!(out.iter().any(|l| l.starts_with("removed") && l.ends_with("target")), "{out:?}");
    assert!(out.iter().any(|l| l.starts_with("notice: Auto-clean freed")), "{out:?}");
}

#[test]
fn never_delete_keeps_it_and_the_output_says_why() {
    let (tmp, root, cache) = fixture();
    let rule = NeverDelete::from_globs([format!("{}/target", root.display())]);
    let applied = run_at(&root, vec![cache], tmp.path(), rule, true, false);
    assert!(root.join("target").exists());
    let out = lines(&applied);
    assert!(out.iter().any(|l| l.starts_with("kept") && l.contains("never-delete")), "{out:?}");
}
