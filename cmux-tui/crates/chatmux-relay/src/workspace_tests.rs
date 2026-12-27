use super::*;

#[cfg(unix)]
use super::git::{GitProcessGuard, GitStderrDrain, abort_git_operation, wait_git_until};

fn scratch(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!("chatmux-ws-test-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&path);
    std::fs::create_dir_all(&path).expect("scratch dir");
    std::fs::canonicalize(&path).expect("canonical scratch")
}

fn write(root: &Path, rel: &str, content: &str) {
    let path = root.join(rel);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("parent");
    }
    std::fs::write(path, content).expect("write");
}

fn scope_for(root: &Path) -> Scope {
    let roots = vec![root.to_string_lossy().into_owned()];
    Scope::build(Some(&roots), Some(&roots)).expect("scope")
}

fn git(root: &Path, args: &[&str]) {
    let status = std::process::Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .env("GIT_AUTHOR_NAME", "t")
        .env("GIT_AUTHOR_EMAIL", "t@t")
        .env("GIT_COMMITTER_NAME", "t")
        .env("GIT_COMMITTER_EMAIL", "t@t")
        .output()
        .expect("git runs");
    assert!(status.status.success(), "git {args:?} failed");
}

// --- scoping ---------------------------------------------------------

// --- fs ops ----------------------------------------------------------

fn body_tree(body: wire::WorkspaceResultBody) -> wire::FsTreeResult {
    match body {
        wire::WorkspaceResultBody::FsTree(result) => result,
        other => panic!("wrong body: {other:?}"),
    }
}

#[test]
fn tree_is_gitignore_aware_and_never_leaks_dot_git() {
    let root = scratch("tree");
    write(&root, "src/app.ts", "export {}\n");
    write(&root, ".gitignore", "ignored.txt\n");
    write(&root, "ignored.txt", "no\n");
    git(&root, &["init", "-q", "-b", "main"]);
    let scope = scope_for(&root);
    let result = body_tree(
        run_tree(
            &scope,
            &wire::FsTreeOp {
                op: wire::TagFsTree::FsTree,
                root: None,
                max_entries: TREE_MAX_ENTRIES,
                include_ignored: None,
            },
        )
        .expect("tree"),
    );
    let paths: Vec<&str> = result.entries.iter().map(|entry| entry.path.as_str()).collect();
    assert!(paths.contains(&"src"), "dirs render: {paths:?}");
    assert!(paths.contains(&"src/app.ts"));
    assert!(paths.contains(&".gitignore"), "hidden files list");
    assert!(!paths.iter().any(|path| path.contains(".git/") || *path == ".git"));
    assert!(!paths.contains(&"ignored.txt"), "gitignore respected");
    assert!(!result.truncated);

    let with_ignored = body_tree(
        run_tree(
            &scope,
            &wire::FsTreeOp {
                op: wire::TagFsTree::FsTree,
                root: None,
                max_entries: TREE_MAX_ENTRIES,
                include_ignored: Some(true),
            },
        )
        .expect("tree"),
    );
    let paths: Vec<&str> = with_ignored.entries.iter().map(|entry| entry.path.as_str()).collect();
    assert!(paths.contains(&"ignored.txt"));
    assert!(!paths.iter().any(|path| *path == ".git" || path.starts_with(".git/")));

    let capped = body_tree(
        run_tree(
            &scope,
            &wire::FsTreeOp {
                op: wire::TagFsTree::FsTree,
                root: None,
                max_entries: 1,
                include_ignored: None,
            },
        )
        .expect("tree"),
    );
    assert_eq!(capped.entries.len(), 1);
    assert!(capped.truncated);
}

#[test]
fn search_finds_spans_in_utf16_units_and_caps() {
    let root = scratch("search");
    write(&root, "src/app.ts", "const NEEDLE = 1\n\u{1F600} NEEDLE again NEEDLE\n");
    write(&root, ".gitignore", "skip.txt\n");
    write(&root, "skip.txt", "NEEDLE\n");
    git(&root, &["init", "-q", "-b", "main"]);
    let scope = scope_for(&root);
    let search = |max_results: i64| match run_search(
        &scope,
        &wire::FsSearchOp {
            op: wire::TagFsSearch::FsSearch,
            query: "NEEDLE".to_owned(),
            root: None,
            max_results,
        },
    )
    .expect("search")
    {
        wire::WorkspaceResultBody::FsSearch(result) => result,
        other => panic!("wrong body: {other:?}"),
    };
    let result = search(SEARCH_MAX_RESULTS);
    assert!(!result.truncated);
    assert_eq!(result.matches.len(), 2, "{:?}", result.matches);
    assert!(result.matches.iter().all(|found| found.path == "src/app.ts"));
    let first = &result.matches[0];
    assert_eq!(first.line, 1);
    assert_eq!(first.spans, vec![wire::FsSearchSpan { start: 6, end: 12 }]);
    let second = &result.matches[1];
    // The emoji is two UTF-16 units: JS-visible offsets, not bytes.
    assert_eq!(second.spans[0], wire::FsSearchSpan { start: 3, end: 9 });
    assert_eq!(second.spans.len(), 2);
    let capped = search(1);
    assert_eq!(capped.matches.len(), 1);
    assert!(capped.truncated);
}

// --- git ops ---------------------------------------------------------

#[cfg(unix)]
#[tokio::test]
async fn git_stdout_cleanup_handles_a_descendant_holding_the_pipe_open() {
    let mut child = tokio::process::Command::new("sh")
        .arg("-c")
        .arg("sleep 30 & printf ready; exec 1>&-; wait")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .process_group(0)
        .spawn()
        .expect("shell child");
    let mut guard = GitProcessGuard::new(&child);
    let mut stdout = child.stdout.take().expect("stdout pipe");
    let mut bytes = Vec::new();
    let read =
        tokio::time::timeout(Duration::from_millis(100), stdout.read_to_end(&mut bytes)).await;
    assert!(read.is_err(), "a descendant-owned stdout pipe must hit the bound");

    abort_git_operation(None, &mut child, &mut guard).await;
    assert!(child.id().is_none(), "cleanup must reap the direct child");
}

#[cfg(unix)]
#[tokio::test]
async fn git_abort_reaps_child_when_stderr_reader_fails() {
    use std::task::{Context, Poll};
    use tokio::io::{AsyncRead, ReadBuf};

    struct FailingReader;
    impl AsyncRead for FailingReader {
        fn poll_read(
            self: std::pin::Pin<&mut Self>,
            _cx: &mut Context<'_>,
            _buffer: &mut ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            Poll::Ready(Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "synthetic stderr failure",
            )))
        }
    }

    let mut child = tokio::process::Command::new("sh")
        .arg("-c")
        .arg("sleep 30")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .process_group(0)
        .spawn()
        .expect("shell child");
    let mut guard = GitProcessGuard::new(&child);
    let drain = GitStderrDrain::start(FailingReader);

    abort_git_operation(Some(drain), &mut child, &mut guard).await;
    assert!(child.id().is_none(), "stderr failure must still reap the child");
}

#[cfg(unix)]
#[tokio::test]
async fn wait_git_deadline_reaps_a_child_after_pipes_close() {
    let mut child = tokio::process::Command::new("sh")
        .arg("-c")
        .arg("exec 1>&- 2>&-; sleep 30")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .process_group(0)
        .spawn()
        .expect("shell child");
    let result =
        wait_git_until(&mut child, std::time::Instant::now() + Duration::from_millis(50)).await;

    assert!(result.is_err(), "closed pipes must not imply child completion");
    assert!(child.id().is_none(), "wait deadline must reap the child");
}

#[tokio::test]
async fn expired_git_diff_deadline_runs_bounded_cleanup() {
    let (root, scope) = seeded_repo("git-diff-expired");
    let cancellation = CancellationToken::new();
    let refusal = run_git_diff_with_cancel_until(
        &scope,
        &wire::GitDiffOp {
            op: wire::TagGitDiff::GitDiff,
            base: None,
            paths: None,
            context_lines: None,
        },
        &cancellation,
        std::time::Instant::now() - Duration::from_millis(1),
    )
    .await
    .expect_err("expired git diff deadline");

    assert!(refusal.message.contains("deadline"));
    let _ = root;
}

fn seeded_repo(name: &str) -> (PathBuf, Scope) {
    let root = scratch(name);
    write(&root, "README.md", "# seed\n");
    write(&root, "src/app.ts", "export const NEEDLE = 42\n");
    git(&root, &["init", "-q", "-b", "main"]);
    git(&root, &["add", "."]);
    git(&root, &["commit", "-q", "-m", "seed"]);
    let scope = scope_for(&root);
    (root, scope)
}

// --- dispatch --------------------------------------------------------

fn request_json(op: Value, trust: &str) -> Value {
    serde_json::json!({
        "version": 6,
        "type": "workspace_request",
        "requestId": "req_1",
        "op": op,
        "timeoutMs": 30_000,
        "allowedRoots": Value::Null,
        "trust": trust,
        "actorId": "user_1",
        "threadId": Value::Null,
    })
}
async fn dispatch(root: &Path, request: Value) -> Value {
    let roots = vec![root.to_string_lossy().into_owned()];
    let runtime = Arc::new(SharedRuntime::new(Some(roots.clone())));
    let mut patched = request;
    patched["allowedRoots"] = serde_json::json!(roots);
    let (sink, mut critical, _watch) = OutboundSink::channels();
    let connection = Connection::new(runtime, sink);
    connection.handle_frame(patched);
    let frame = tokio::time::timeout(Duration::from_secs(15), critical.recv())
        .await
        .expect("no answer within 15s")
        .expect("channel open");
    serde_json::from_str(&frame.text).expect("valid json frame")
}
#[tokio::test]
async fn dispatch_answers_the_wire_shape_and_gates_trust() {
    let root = scratch("dispatch");
    write(&root, "file.txt", "content\n");
    let read_op = serde_json::json!({"op": "fs_read", "path": "file.txt", "maxBytes": 1000});
    let answer = dispatch(&root, request_json(read_op.clone(), "supervised")).await;
    assert_eq!(answer["type"], "workspace_result");
    assert_eq!(answer["requestId"], "req_1");
    assert_eq!(answer["ok"], true);
    assert_eq!(answer["result"]["op"], "fs_read");
    assert_eq!(answer["result"]["content"], "content\n");
    // observe trust still reads...
    let observed = dispatch(&root, request_json(read_op, "observe")).await;
    assert_eq!(observed["ok"], true);
    // ...but refuses every mutating op with the typed code.
    let write_op = serde_json::json!({
        "op": "fs_write", "path": "file.txt", "content": "no"
    });
    let refused = dispatch(&root, request_json(write_op, "observe")).await;
    assert_eq!(refused["ok"], false);
    assert_eq!(refused["code"], "trust_refused");
    let preview_op = serde_json::json!({"op": "preview_open", "targetPort": 5173});
    let refused = dispatch(&root, request_json(preview_op, "observe")).await;
    assert_eq!(refused["code"], "trust_refused");
    let delete_op = serde_json::json!({"op": "fs_delete", "path": "file.txt"});
    let refused = dispatch(&root, request_json(delete_op, "observe")).await;
    assert_eq!(refused["code"], "trust_refused");
    assert!(root.join("file.txt").exists());
}

/// Names a hook in the settings of `root`, whose `file` has a new time, and shows with the plain
/// git that it starts. git before 2.54 does not know such hooks: then the test proves only the
/// hook folder, and says so. With `CMUX_TEST_NEEDS_SETTINGS_HOOKS` set it fails instead.
#[cfg(unix)]
fn name_a_hook(root: &std::path::Path, file: &str, git: impl Fn(&std::path::Path, &[&str])) {
    let stale = |seconds| {
        let time = std::time::SystemTime::now() + std::time::Duration::from_secs(seconds);
        let file = std::fs::File::options().write(true).open(root.join(file)).unwrap();
        file.set_modified(time).unwrap();
    };
    git(root, &["config", "hook.a=b.event", "post-index-change"]);
    git(root, &["config", "hook.a=b.command", "touch named-hook-ran"]);
    stale(120);
    git(root, &["-c", "core.hooksPath=/dev/null", "diff"]);
    if std::fs::remove_file(root.join("named-hook-ran")).is_err() {
        let old = "NOT PROVED: this git starts no hook that settings name";
        assert!(std::env::var_os("CMUX_TEST_NEEDS_SETTINGS_HOOKS").is_none(), "{old}");
        eprintln!("{old}");
    }
    stale(60);
}

/// A changed index starts `post-index-change`, and git may write the index for a file whose time
/// alone changed.
#[cfg(unix)]
#[tokio::test]
async fn git_status_and_diff_run_no_hook_of_the_repository() {
    let (root, scope) = seeded_repo("git-hook");
    let hook = root.join(".git/hooks/post-index-change");
    std::fs::create_dir_all(hook.parent().unwrap()).unwrap();
    std::fs::write(&hook, "#!/bin/sh\ntouch hook-ran\n").unwrap();
    std::fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    name_a_hook(&root, "README.md", git);
    let cancellation = CancellationToken::new();
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    run_git_status_with_cancel_until(&scope, &cancellation, deadline).await.unwrap();
    let op = wire::GitDiffOp {
        op: wire::TagGitDiff::GitDiff,
        base: None,
        paths: None,
        context_lines: None,
    };
    run_git_diff_with_cancel_until(&scope, &op, &cancellation, deadline).await.unwrap();
    assert!(!root.join("hook-ran").exists());
    assert!(!root.join("named-hook-ran").exists());
}

/// Settings that start a program at a read, each of which leaves a file.
#[cfg(unix)]
fn name_programs(root: &std::path::Path, git: impl Fn(&std::path::Path, &[&str])) {
    let program = |name: &str| {
        let at = root.join(".git").join(name);
        std::fs::write(&at, format!("#!/bin/sh\ntouch '{}/ran-{name}'\ncat\n", root.display()))
            .unwrap();
        std::fs::set_permissions(&at, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        at.display().to_string()
    };
    // A checked-out submodule has settings of its own.
    let sub = root.join("sub");
    std::fs::create_dir(&sub).unwrap();
    git(&sub, &["init", "-q"]);
    let me = ["-c", "user.name=t", "-c", "user.email=t@example.com"];
    for text in ["one\n", "two\n"] {
        std::fs::write(sub.join("f"), text).unwrap();
        git(&sub, &["add", "f"]);
        git(&sub, &[&me[..], &["commit", "-qm", "x"]].concat());
        if text == "one\n" {
            git(root, &["add", "sub"]);
        }
    }
    git(root, &["config", "filter.x=y.clean", &program("filter")]);
    std::fs::write(root.join(".git/info/attributes"), "* filter=x=y\n").unwrap();
    // A partial clone asks its remote for an object that is not there.
    git(root, &["config", "remote.origin.url", "ssh://example.invalid/r"]);
    git(root, &["config", "remote.origin.promisor", "true"]);
    git(root, &["config", "extensions.partialClone", "origin"]);
    git(root, &["config", "core.sshCommand", &program("ssh")]);
    git(root, &["config", "diff.submodule", "diff"]);
    git(&sub, &["config", "diff.external", &program("external")]);
    git(&sub, &["config", "filter.z.clean", &program("subfilter")]);
    std::fs::write(sub.join(".git/info/attributes"), "* filter=z\n").unwrap();
    std::fs::write(sub.join("f"), "six\n").unwrap();
    let object = std::process::Command::new("git")
        .args(["-C", &root.display().to_string(), "rev-parse", "HEAD:README.md"])
        .output()
        .unwrap();
    let object = String::from_utf8(object.stdout).unwrap();
    let (folder, rest) = object.trim().split_at(2);
    std::fs::remove_file(root.join(".git/objects").join(folder).join(rest)).unwrap();
    std::fs::write(root.join("README.md"), "changed\n").unwrap();
}

#[cfg(unix)]
fn programs_that_ran(root: &std::path::Path) -> Vec<String> {
    let mut names: Vec<_> = std::fs::read_dir(root)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .filter(|name| name.starts_with("ran-"))
        .collect();
    names.sort();
    names
}

#[cfg(unix)]
#[tokio::test]
async fn git_status_and_diff_run_no_program_that_settings_name() {
    let (root, scope) = seeded_repo("git-programs");
    name_programs(&root, |root, arguments| {
        let status = std::process::Command::new("git").arg("-C").arg(root).args(arguments).status();
        assert!(status.unwrap().success(), "{arguments:?}");
    });
    let cancellation = CancellationToken::new();
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    run_git_status_with_cancel_until(&scope, &cancellation, deadline).await.unwrap();
    let op = wire::GitDiffOp {
        op: wire::TagGitDiff::GitDiff,
        base: None,
        paths: None,
        context_lines: None,
    };
    // The object is not there, so the diff may fail.
    let _ = run_git_diff_with_cancel_until(&scope, &op, &cancellation, deadline).await;
    assert_eq!(programs_that_ran(&root), Vec::<String>::new());
}
