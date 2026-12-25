use super::*;

#[test]
fn text_rewrites_fetch_not_push() {
    let t = include_text(1234, "!/opt/cmux/current/bin/cmux host git-cache credential");
    assert!(t.starts_with(HEADER));
    assert!(t.contains(
        "[url \"http://127.0.0.1:1234/github.com/\"]\n\tinsteadOf = https://github.com/\n"
    ));
    assert!(t.contains("\tinsteadOf = git@github.com:\n"));
    assert!(t.contains("[url \"git@github.com:\"]\n\tpushInsteadOf = git@github.com:\n"));
    assert!(
        t.contains("[credential \"http://127.0.0.1:1234\"]\n\thelper =\n\thelper = !/opt/cmux")
    );
}

/// A system or global `credential.helper` (Homebrew git's osxkeychain) never runs for the
/// proxy URL: the include's empty `helper =` resets the list, so git asks only ours.
#[test]
fn proxy_credential_runs_only_our_helper() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("log");
    let sys = dir.path().join("system");
    std::fs::write(
        &sys,
        format!("[credential]\n\thelper = \"!echo system >> '{}'; true\"\n", log.display()),
    )
    .unwrap();
    let include = dir.path().join("gitconfig");
    let ours = format!(
        "\"!f() {{ echo ours >> '{}'; echo username=u; echo password=p; }}; f\"",
        log.display()
    );
    write_include(&include, &include_text(47_380, &ours)).unwrap();
    let global = dir.path().join("global");
    std::fs::write(&global, format!("[include]\n\tpath = {}\n", include.display())).unwrap();
    let mut child = std::process::Command::new("git")
        .args(["credential", "fill"])
        .env("GIT_CONFIG_SYSTEM", &sys)
        .env("GIT_CONFIG_GLOBAL", &global)
        .env_remove("GIT_CONFIG_NOSYSTEM")
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"url=http://127.0.0.1:47380/github.com/a/b.git\n\n")
        .unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success());
    assert!(String::from_utf8_lossy(&out.stdout).contains("password=p"));
    assert_eq!(std::fs::read_to_string(&log).unwrap(), "ours\n");
}

#[test]
fn remove_only_ours() {
    let dir = tempfile::tempdir().unwrap();
    let ours = dir.path().join("a");
    write_include(&ours, &include_text(1, "x")).unwrap();
    remove_include(&ours);
    assert!(!ours.exists());
    let theirs = dir.path().join("b");
    std::fs::write(&theirs, "[user]\n").unwrap();
    remove_include(&theirs);
    assert!(theirs.exists());
}

#[cfg(feature = "server")]
#[test]
fn base_file_sits_where_downloads_read_it_and_goes_with_the_include() {
    assert_eq!(base_path(Path::new(RUN_INCLUDE)), Path::new(cmux_transport_rewrite::BASE_FILE));
    let dir = tempfile::tempdir().unwrap();
    let include = dir.path().join("gitconfig");
    write_include(&include, &include_text(7, "x")).unwrap();
    write_include(&base_path(&include), &base_text(7)).unwrap();
    assert_eq!(
        cmux_transport_rewrite::read_base(&base_path(&include)).as_deref(),
        Some("http://127.0.0.1:7")
    );
    remove_include(&include);
    assert!(!include.exists() && !base_path(&include).exists());
}
