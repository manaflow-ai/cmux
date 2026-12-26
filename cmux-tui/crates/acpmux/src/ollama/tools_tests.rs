use super::*;

async fn run(name: &str, arguments: Value, cwd: &Path) -> Result<String> {
    Call::read(name, &arguments, cwd)?.run(cwd, 4000).await
}

#[tokio::test]
async fn an_edit_changes_exactly_what_it_names() {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path();
    std::fs::write(cwd.join("a.txt"), "one two one\n").unwrap();
    let edit = |from: &str, all: bool| json!({"path": "a.txt", "old_text": from, "new_text": "x", "replace_all": all});
    for (from, why) in [("one", "2 times"), ("three", "not in the file"), ("", "empty")] {
        let error = run("edit_file", edit(from, false), cwd).await.unwrap_err().to_string();
        assert!(error.contains(why), "{error}");
    }
    run("edit_file", edit("two", false), cwd).await.unwrap();
    run("edit_file", edit("one", true), cwd).await.unwrap();
    assert_eq!(std::fs::read_to_string(cwd.join("a.txt")).unwrap(), "x x x\n");
}

/// The person allowed a change to the text they saw: a file that changed since keeps its text.
#[tokio::test]
async fn a_file_changed_since_the_question_is_not_overwritten() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("a.txt");
    std::fs::write(&file, "old").unwrap();
    let arguments = json!({"path": "a.txt", "content": "new"});
    let call = Call::read("write_file", &arguments, dir.path()).unwrap();
    std::fs::write(&file, "theirs").unwrap();
    assert!(call.run(dir.path(), 4000).await.is_err());
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "theirs");
}

/// What the person and the policy judge is the real place, not `project/../..`.
#[test]
fn a_path_is_judged_where_it_leads() {
    let cwd = Path::new("/work/project");
    let call = Call::read("read_file", &json!({"path": "src/../../secret"}), cwd).unwrap();
    assert_eq!(call.shown(cwd)["locations"][0]["path"], "/work/secret");
}

#[tokio::test]
async fn a_long_file_is_read_in_parts() {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path();
    let lines: String = (1..=2000).map(|n| format!("line {n}\n")).collect();
    std::fs::write(cwd.join("a.txt"), lines).unwrap();
    let mut next = 1;
    let mut seen = Vec::new();
    loop {
        let part = run("read_file", json!({"path": "a.txt", "offset": next}), cwd).await.unwrap();
        assert!(part.len() < 4200);
        seen.extend(part.lines().filter(|l| l.starts_with("line")).map(str::to_owned));
        let Some((_, rest)) = part.split_once("offset ") else { break };
        next = rest.trim_end_matches(".]").parse().unwrap();
    }
    assert_eq!((seen.len(), seen[1999].as_str()), (2000, "line 2000"));
}

#[tokio::test]
async fn searches_leave_out_what_git_ignores() {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path();
    std::fs::create_dir_all(cwd.join(".git")).unwrap();
    std::fs::write(cwd.join(".gitignore"), "out\n").unwrap();
    std::fs::create_dir(cwd.join("out")).unwrap();
    for name in ["a.rs", "b.txt", "out/c.rs"] {
        std::fs::write(cwd.join(name), "x\nneedle\n").unwrap();
    }
    let found = run("search_files", json!({"pattern": "need.e"}), cwd).await.unwrap();
    assert_eq!(found, "a.rs:2: needle\nb.txt:2: needle\n");
    let listed = run("list_files", json!({"glob": "*.rs"}), cwd).await.unwrap();
    assert_eq!(listed, "a.rs");
}

#[cfg(unix)]
#[tokio::test]
async fn a_command_tells_its_output_and_its_end() {
    let dir = tempfile::tempdir().unwrap();
    let command = |text: &str| json!({"command": text, "timeout_seconds": 1});
    let cwd = dir.path();
    assert_eq!(run("run_command", command("echo hi"), cwd).await.unwrap(), "hi\n");
    let failed = run("run_command", command("echo no >&2; exit 3"), cwd).await.unwrap();
    assert_eq!(failed, "no\n[Exit code 3.]");
    let long = run("run_command", command("echo a; sleep 60"), cwd).await.unwrap();
    assert_eq!(long, "a\n[Ended after 1 seconds.]");
    let much = run("run_command", command("seq 1 9999"), cwd).await.unwrap();
    assert!(much.starts_with("1\n2\n") && much.ends_with("9999\n") && much.len() < 4100);
}
