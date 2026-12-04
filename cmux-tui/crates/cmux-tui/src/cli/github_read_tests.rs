use super::*;

const SHA: &str = "0123456789abcdef0123456789abcdef01234567";

#[test]
fn token_prefers_the_environment_then_gh() {
    let never = || -> Option<String> { panic!("gh is asked only when no token is set") };
    assert_eq!(token_from(Some("a1".into()), Some("b2".into()), never), Some("a1".into()));
    assert_eq!(token_from(None, Some(" b2\n".into()), never), Some("b2".into()));
    assert_eq!(
        token_from(Some(String::new()), None, || Some("gho_x".into())),
        Some("gho_x".into())
    );
    assert_eq!(token_from(None, None, || None), None);
    // A token with a space or a newline inside is never sent as a header.
    assert_eq!(token_from(Some("a b".into()), None, || Some("x\ny".into())), None);
}

#[test]
fn ls_remote_listing_names_the_exact_ref() {
    let listing = format!(
        "{SHA}\trefs/pull/7/head\nffffffffffffffffffffffffffffffffffffffff\trefs/pull/71/head\n"
    );
    assert_eq!(commit_listed(&listing, "refs/pull/7/head"), Some(SHA.into()));
    assert_eq!(commit_listed(&listing, "refs/pull/8/head"), None);
    assert_eq!(commit_listed("garbage\trefs/pull/7/head\n", "refs/pull/7/head"), None);
}

#[cfg(unix)]
#[test]
fn ls_remote_reads_a_pull_head_from_git_with_no_api() {
    // A local repository with a refs/pull/N/head, as GitHub keeps one: no API, no network.
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("manaflow-ai/cmux.git");
    std::fs::create_dir_all(&repo).unwrap();
    let git = |args: &[&str]| {
        let out = std::process::Command::new("git")
            .arg("-C")
            .arg(&repo)
            .args(args)
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@t")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@t")
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    };
    git(&["init", "-q", "--bare"]);
    let tree = git(&["mktree"]);
    let commit = git(&["commit-tree", &tree, "-m", "pr head"]);
    git(&["update-ref", "refs/pull/42/head", &commit]);
    let base = format!("file://{}", dir.path().display());
    assert_eq!(ls_remote_at(&base, "manaflow-ai/cmux", "refs/pull/42/head"), Ok(Some(commit)));
    assert_eq!(ls_remote_at(&base, "manaflow-ai/cmux", "refs/pull/43/head"), Ok(None));
}
