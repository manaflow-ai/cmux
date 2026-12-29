use super::*;
use std::process::Command;

fn git(dir: &Path, args: &[&str]) -> Vec<u8> {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_AUTHOR_NAME", "t")
        .env("GIT_AUTHOR_EMAIL", "t@t")
        .env("GIT_COMMITTER_NAME", "t")
        .env("GIT_COMMITTER_EMAIL", "t@t")
        .output()
        .expect("run git");
    assert!(out.status.success(), "git {args:?} failed: {}", String::from_utf8_lossy(&out.stderr));
    out.stdout
}

fn git_hidden_from_ls_files(dir: &Path) -> Vec<HiddenEntry> {
    let out = git(dir, &["ls-files", "-v", "-z"]);
    let mut hidden = Vec::new();
    for rec in out.split(|&b| b == 0).filter(|r| !r.is_empty()) {
        let text = String::from_utf8_lossy(rec);
        let Some((tag, path)) = text.split_once(' ') else { continue };
        if tag.chars().next().is_some_and(|c| c.is_ascii_lowercase()) {
            hidden.push(HiddenEntry { path: path.to_string(), flag: HiddenFlag::AssumeUnchanged });
        } else if tag == "S" {
            hidden.push(HiddenEntry { path: path.to_string(), flag: HiddenFlag::SkipWorktree });
        }
    }
    hidden
}

fn git_gitlinks_from_ls_files(dir: &Path) -> Vec<String> {
    let out = git(dir, &["ls-files", "-z", "--stage"]);
    out.split(|&b| b == 0)
        .filter(|r| !r.is_empty())
        .filter_map(|rec| {
            let text = String::from_utf8_lossy(rec);
            let (meta, path) = text.split_once('\t')?;
            meta.starts_with("160000").then(|| path.to_string())
        })
        .collect()
}

fn populate_repo(dir: &Path, index_version: u32) {
    git(dir, &["init", "-q"]);
    git(dir, &["update-index", "--index-version", &index_version.to_string()]);
    fs::create_dir_all(dir.join("a/b/c")).unwrap();
    fs::write(dir.join("a/b/c/normal.txt"), "hello\n").unwrap();
    fs::write(dir.join("a/b/c/assumed.txt"), "assumed\n").unwrap();
    fs::write(dir.join("a/b/c/skipped.txt"), "skipped\n").unwrap();
    // Create a >140-byte nested path to exercise multi-byte v4 prefix varint stripping.
    let deep = "very/deeply/nested/directory/structure/that/exceeds/one/hundred/twenty/eight/bytes/to/exercise/git/bijective/varint/prefix/compression";
    fs::create_dir_all(dir.join(deep)).unwrap();
    fs::write(dir.join(deep).join("alpha.rs"), "fn a() {}\n").unwrap();
    fs::write(dir.join(deep).join("beta.rs"), "fn b() {}\n").unwrap();
    fs::write(dir.join("zzz_after_deep.txt"), "tail\n").unwrap();

    git(dir, &["add", "-A"]);
    git(
        dir,
        &[
            "update-index",
            "--add",
            "--cacheinfo",
            "160000,1111111111111111111111111111111111111111,vendor/sub",
        ],
    );
    git(dir, &["commit", "-qm", "init"]);
    git(dir, &["update-index", "--assume-unchanged", "a/b/c/assumed.txt"]);
    if index_version >= 3 {
        git(dir, &["update-index", "--skip-worktree", "a/b/c/skipped.txt"]);
    }
    // Re-apply requested version if --skip-worktree upgraded v2 -> v3.
    if index_version == 4 {
        git(dir, &["update-index", "--index-version", "4"]);
    }
}

#[test]
fn parity_with_git_ls_files_across_index_v2_v3_and_v4() {
    for version in [2u32, 3, 4] {
        let tmp = tempfile::tempdir().unwrap();
        let repo = tmp.path().join(format!("repo-v{version}"));
        fs::create_dir_all(&repo).unwrap();
        populate_repo(&repo, version);

        let scan = scan_worktree_index(&repo).expect("binary index scan");
        assert_eq!(scan.hidden, git_hidden_from_ls_files(&repo), "hidden parity v{version}");
        assert_eq!(scan.gitlinks, git_gitlinks_from_ls_files(&repo), "gitlink parity v{version}");

        let prefixes = vec![
            "a".to_string(),
            "vendor".to_string(),
            "target".to_string(),
            "zzz_after_deep.txt".to_string(),
            "zzz_after".to_string(),
        ];
        let got = tracked_prefixes(&repo, &prefixes).expect("tracked prefixes");
        assert_eq!(
            got,
            BTreeSet::from([
                "a".to_string(),
                "vendor".to_string(),
                "zzz_after_deep.txt".to_string(),
            ]),
            "tracked prefixes parity v{version}"
        );
    }
}

#[test]
fn parity_on_linked_git_worktree() {
    let tmp = tempfile::tempdir().unwrap();
    let main = tmp.path().join("main");
    let wt = tmp.path().join("linked-wt");
    fs::create_dir_all(&main).unwrap();
    populate_repo(&main, 3);
    git(&main, &["worktree", "add", "-q", "-b", "wt-branch", wt.to_str().unwrap()]);
    git(&wt, &["update-index", "--assume-unchanged", "a/b/c/assumed.txt"]);
    git(&wt, &["update-index", "--skip-worktree", "a/b/c/skipped.txt"]);

    let scan = scan_worktree_index(&wt).expect("linked worktree scan");
    assert_eq!(scan.hidden, git_hidden_from_ls_files(&wt));
    assert_eq!(scan.gitlinks, git_gitlinks_from_ls_files(&wt));
}

#[test]
fn split_index_fails_closed_for_git_fallback() {
    let tmp = tempfile::tempdir().unwrap();
    let repo = tmp.path().join("split");
    fs::create_dir_all(&repo).unwrap();
    populate_repo(&repo, 3);
    git(&repo, &["update-index", "--split-index"]);

    let err = scan_worktree_index(&repo).expect_err("split index must fail closed");
    assert!(matches!(err, IndexError::Unsupported(_)), "got {err:?}");
}

#[test]
fn sha256_repository_parity() {
    let tmp = tempfile::tempdir().unwrap();
    let repo = tmp.path().join("sha256");
    fs::create_dir_all(&repo).unwrap();
    git(&repo, &["init", "-q", "--object-format=sha256"]);
    fs::write(repo.join("hello.txt"), "hi\n").unwrap();
    git(&repo, &["add", "hello.txt"]);
    git(&repo, &["commit", "-qm", "init"]);
    git(&repo, &["update-index", "--assume-unchanged", "hello.txt"]);

    let scan = scan_worktree_index(&repo).expect("sha256 scan");
    assert_eq!(scan.hidden, git_hidden_from_ls_files(&repo));
    assert_eq!(
        tracked_prefixes(&repo, &["hello.txt".to_string(), "missing".to_string()]).unwrap(),
        BTreeSet::from(["hello.txt".to_string()])
    );
}

#[test]
fn malformed_and_unknown_mandatory_extensions_fail_closed() {
    // Bad magic.
    assert!(matches!(parse_bytes(&[0u8; 64], SHA1_LEN, |_| {}), Err(IndexError::Unsupported(_))));
    // Unsupported version 5.
    let mut v5 = Vec::new();
    v5.extend_from_slice(b"DIRC");
    v5.extend_from_slice(&5u32.to_be_bytes());
    v5.extend_from_slice(&0u32.to_be_bytes());
    v5.extend_from_slice(&[0u8; SHA1_LEN]);
    assert!(matches!(parse_bytes(&v5, SHA1_LEN, |_| {}), Err(IndexError::Unsupported(_))));

    // Mandatory lowercase extension `link` or `sdir` must fail closed even on 0-entry index.
    for sig in [b"link", b"sdir", b"zzzz"] {
        let mut buf = Vec::new();
        buf.extend_from_slice(b"DIRC");
        buf.extend_from_slice(&3u32.to_be_bytes());
        buf.extend_from_slice(&0u32.to_be_bytes());
        buf.extend_from_slice(sig);
        buf.extend_from_slice(&4u32.to_be_bytes());
        buf.extend_from_slice(&[1, 2, 3, 4]);
        buf.extend_from_slice(&[0u8; SHA1_LEN]);
        assert!(
            matches!(parse_bytes(&buf, SHA1_LEN, |_| {}), Err(IndexError::Unsupported(_))),
            "sig={sig:?}"
        );
    }

    // Optional uppercase extension `TREE` is skipped cleanly.
    let mut ok = Vec::new();
    ok.extend_from_slice(b"DIRC");
    ok.extend_from_slice(&2u32.to_be_bytes());
    ok.extend_from_slice(&0u32.to_be_bytes());
    ok.extend_from_slice(b"TREE");
    ok.extend_from_slice(&4u32.to_be_bytes());
    ok.extend_from_slice(&[0, 0, 0, 0]);
    ok.extend_from_slice(&[0u8; SHA1_LEN]);
    assert!(parse_bytes(&ok, SHA1_LEN, |_| {}).is_ok());
}

#[test]
fn config_hash_len_handles_mixed_case_comments_and_split_sparse() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = tmp.path().join("config");

    fs::write(
        &cfg,
        "[Core]\n\trepositoryformatversion = 1\n[Extensions]\n\tObjectFormat = \"SHA256\" # inline\n",
    )
    .unwrap();
    assert_eq!(config_hash_len(&cfg).unwrap(), SHA256_LEN);

    fs::write(&cfg, "[CORE]\n\tSplitIndex = TRUE ; comment\n").unwrap();
    assert!(matches!(config_hash_len(&cfg), Err(IndexError::Unsupported(_))));

    fs::write(&cfg, "[Index]\n\tSparse = true\n").unwrap();
    assert!(matches!(config_hash_len(&cfg), Err(IndexError::Unsupported(_))));
}
