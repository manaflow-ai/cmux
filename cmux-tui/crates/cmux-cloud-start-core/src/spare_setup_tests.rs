use super::*;

#[test]
fn a_url_with_a_password_is_secret_and_a_plain_one_is_not() {
    assert!(looks_secret(
        "[url \"https://me:abc123@github.com/\"]\n\tinsteadOf = https://github.com/"
    ));
    assert!(!looks_secret("[url \"git@github.com:\"]\n\tinsteadOf = https://github.com/"));
    assert!(!looks_secret("see https://example.com/a@b and ssh://git@host/x"));
}

fn home(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("spare-setup-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn put(home: &Path, rel: &str, text: &str) {
    let p = home.join(rel);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

#[test]
fn the_persons_instructions_skills_and_git_identity_go_and_secrets_stay() {
    let h = home("carry");
    put(&h, ".claude/CLAUDE.md", "Use tabs.\n");
    put(&h, ".claude/skills/deploy/SKILL.md", "# deploy\n");
    put(&h, ".claude/agents/review.md", "reviewer\n");
    put(&h, ".claude/commands/leak.md", "token sk-ant-abc\n");
    put(&h, ".claude/skills/.hidden", "x");
    put(&h, ".claude/settings.json", "{}");
    put(&h, ".codex/config.toml", "[mcp_servers.x]\n");
    put(
        &h,
        ".gitconfig",
        "[user]\n\tname = A\n[credential]\n\thelper = osxkeychain\n[alias]\n\tst = status\n",
    );
    let got = read(&h, None);
    let paths: Vec<&str> = got.iter().map(|f| f.path.as_str()).collect();
    assert_eq!(
        paths,
        [
            ".claude/CLAUDE.md",
            ".gitconfig",
            ".claude/skills/deploy/SKILL.md",
            ".claude/agents/review.md"
        ]
    );
    let git = &got[1].text;
    assert!(git.contains("name = A") && git.contains("st = status"), "{git}");
    assert!(!git.contains("osxkeychain"), "{git}");
    assert!(read(&h, Some("0")).is_empty());
    std::fs::remove_dir_all(&h).unwrap();
}

#[test]
fn a_big_file_and_the_total_cap_leave_files_out() {
    let h = home("cap");
    put(&h, ".claude/CLAUDE.md", &"x".repeat(usize::try_from(MAX_FILE_BYTES).unwrap() + 1));
    for i in 0..6 {
        put(&h, &format!(".claude/agents/a{i}.md"), &"y".repeat(60 * 1024));
    }
    let got = read(&h, None);
    assert!(got.iter().all(|f| f.path != ".claude/CLAUDE.md"));
    assert_eq!(got.len(), 4, "256 KiB holds four 60 KiB files");
    std::fs::remove_dir_all(&h).unwrap();
}

#[test]
fn the_lines_write_only_missing_files_and_decode_to_the_text() {
    let lines = write_lines(&[SetupFile { path: "a b/it's.md".into(), text: "hé\n".into() }]);
    assert!(lines.starts_with("p='/home/cmux/a b/it'\\''s.md'; [ -e \"$p\" ] ||"), "{lines}");
    assert!(lines.contains(&format!("printf %s {} | base64 -d", base64("hé\n".as_bytes()))));
    assert_eq!(base64(b"hello"), "aGVsbG8=");
    assert_eq!(base64(b"hi"), "aGk=");
    assert_eq!(base64(b"abc"), "YWJj");
    assert!(write_lines(&[]).is_empty());
    assert!(!path_ok("../x") && !path_ok("a//b") && path_ok(".claude/CLAUDE.md"));
}

#[test]
#[cfg(unix)]
fn the_lines_run_in_sh_write_a_missing_file_and_keep_an_existing_one() {
    let dir = home("sh");
    let files = [SetupFile { path: "n/new.md".into(), text: "new\n".into() }];
    let lines = write_lines(&files).replace(MACHINE_HOME, dir.to_str().unwrap());
    put(&dir, "kept.md", "mine\n");
    let keep = write_lines(&[SetupFile { path: "kept.md".into(), text: "theirs\n".into() }])
        .replace(MACHINE_HOME, dir.to_str().unwrap());
    let ok = std::process::Command::new("sh")
        .arg("-c")
        .arg(format!("{lines}{keep}true"))
        .status()
        .unwrap();
    assert!(ok.success());
    assert_eq!(std::fs::read_to_string(dir.join("n/new.md")).unwrap(), "new\n");
    assert_eq!(std::fs::read_to_string(dir.join("kept.md")).unwrap(), "mine\n");
    std::fs::remove_dir_all(&dir).unwrap();
}
