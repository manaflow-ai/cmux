use super::*;

fn layout(base: &Path) -> Layout {
    Layout {
        roots: vec![base.join("root"), base.join("home")],
        homes: vec![base.join("home")],
        root_home: base.join("root"),
        receipt: base.join("synced-at"),
    }
}

fn git(dir: &Path, words: &[&str]) {
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"])
        .args(words)
        .output()
        .expect("git runs")
        .status
        .success();
    assert!(ok, "git {words:?}");
}

#[test]
fn empty_machine_is_zero_and_says_no_receipt() {
    let base = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(base.path().join("root")).unwrap();
    let report = layout(base.path()).report();
    assert_eq!(report, Report::default());
    assert_eq!(report.to_json(), r#"{"count":0,"git":0,"histories":0,"paths":[],"receipt":false}"#);
}

#[test]
fn histories_count_every_file_without_a_receipt_and_only_newer_ones_with_it() {
    let base = tempfile::tempdir().unwrap();
    let projects = base.path().join("home/ana/.claude/projects/p");
    std::fs::create_dir_all(&projects).unwrap();
    std::fs::write(projects.join("a.jsonl"), "x").unwrap();
    std::fs::write(projects.join("b.jsonl"), "x").unwrap();
    let l = layout(base.path());
    let report = l.report();
    assert_eq!((report.histories, report.receipt), (2, false));
    assert_eq!(
        report.paths,
        vec![base.path().join("home/ana/.claude/projects").display().to_string()]
    );

    // A receipt newer than both files: nothing is stranded; one file written after it is.
    let receipt = std::fs::File::create(&l.receipt).unwrap();
    let later = SystemTime::now() + std::time::Duration::from_secs(5);
    receipt.set_modified(later).unwrap();
    assert_eq!(l.report().histories, 0);
    let c = std::fs::File::create(projects.join("c.jsonl")).unwrap();
    c.set_modified(later + std::time::Duration::from_secs(5)).unwrap();
    let report = l.report();
    assert_eq!((report.histories, report.receipt), (1, true));
}

#[test]
fn a_repo_with_no_remote_and_commits_is_stranded_a_clean_empty_one_is_not() {
    let base = tempfile::tempdir().unwrap();
    let repo = base.path().join("root/work/app");
    std::fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q"]);
    assert_eq!(layout(base.path()).report().git, 0, "an empty clean repo holds nothing");
    std::fs::write(repo.join("f"), "x").unwrap();
    assert_eq!(layout(base.path()).report().git, 1, "an uncommitted file is stranded");
    git(&repo, &["add", "f"]);
    git(&repo, &["commit", "-q", "-m", "c"]);
    let report = layout(base.path()).report();
    assert_eq!(report.git, 1, "a commit no remote has is stranded");
    assert_eq!(report.paths, vec![repo.display().to_string()]);
}

#[test]
fn a_repo_deeper_than_the_probe_looks_is_not_counted() {
    let base = tempfile::tempdir().unwrap();
    let repo = base.path().join("root/a/b/c/d");
    std::fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q"]);
    std::fs::write(repo.join("f"), "x").unwrap();
    assert_eq!(layout(base.path()).report().git, 0);
}
