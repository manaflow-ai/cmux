use std::path::Path;
use std::process::Command;
use std::sync::Arc;

use cmux_remote_protocol::WorkspaceId;
use tempfile::tempdir;

use super::super::{ClientScope, query::WorkspaceQueryService};
use super::*;

fn git(root: &Path, arguments: &[&str]) {
    let status = Command::new("git").arg("-C").arg(root).args(arguments).status().unwrap();
    assert!(status.success(), "git {arguments:?} failed with {status}");
}

fn write_test_file(root: &Path, path: &str, contents: &[u8]) {
    let path = root.join(path);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    std::fs::write(path, contents).unwrap();
}

async fn structured_diff(root: &WorkspaceRoot, staged: bool) -> StructuredDiffV1 {
    let queries = WorkspaceQueryService::default();
    let owner = ClientScope::new("test", cmux_remote_protocol::SessionId([1; 16]));
    let context = WorkspaceQueryContext::new(&queries, &owner, root);
    let response = diff(&context, &[], staged, 3, DiffFormat::StructuredV1, None, None)
        .await
        .unwrap()
        .commit();
    let WorkspaceResponse::StructuredDiff { diff, .. } = response else { panic!() };
    diff
}

async fn git_root() -> (tempfile::TempDir, Arc<WorkspaceRoot>) {
    let directory = tempdir().unwrap();
    git(directory.path(), &["init", "-q"]);
    git(directory.path(), &["config", "user.email", "test@example.com"]);
    git(directory.path(), &["config", "user.name", "Test"]);
    git(directory.path(), &["config", "core.quotePath", "true"]);
    std::fs::write(directory.path().join("tracked.txt"), "before\n").unwrap();
    git(directory.path(), &["add", "tracked.txt"]);
    git(directory.path(), &["commit", "-qm", "initial"]);
    let root = WorkspaceRoot::open(WorkspaceId("git".into()), directory.path().to_str().unwrap())
        .await
        .unwrap();
    (directory, root)
}

/// A workspace opened at a subdirectory of a repository never diffs files
/// outside that directory: Git pathspec magic such as `:(top)` would name
/// paths from the repository top, and a diff without paths would cover
/// the whole repository.
#[tokio::test]
async fn sec_audit_diff_stays_inside_a_subdirectory_workspace() {
    let directory = tempdir().unwrap();
    git(directory.path(), &["init", "-q"]);
    git(directory.path(), &["config", "user.email", "test@example.com"]);
    git(directory.path(), &["config", "user.name", "Test"]);
    write_test_file(directory.path(), "outside.txt", b"secret before\n");
    write_test_file(directory.path(), "sub/inside.txt", b"before\n");
    git(directory.path(), &["add", "."]);
    git(directory.path(), &["commit", "-qm", "initial"]);
    write_test_file(directory.path(), "outside.txt", b"secret after\n");
    write_test_file(directory.path(), "sub/inside.txt", b"after\n");
    let sub = directory.path().join("sub");
    let root = WorkspaceRoot::open(WorkspaceId("sub".into()), sub.to_str().unwrap()).await.unwrap();
    let queries = WorkspaceQueryService::default();
    let owner = ClientScope::new("test", cmux_remote_protocol::SessionId([1; 16]));
    let context = WorkspaceQueryContext::new(&queries, &owner, &root);
    for paths in [vec![":(top)outside.txt".to_string()], vec![]] {
        let text = match diff(&context, &paths, false, 3, DiffFormat::Unified, None, None).await {
            Ok(prepared) => match prepared.commit() {
                WorkspaceResponse::Diff { data, .. } => {
                    String::from_utf8_lossy(&data.decode().unwrap()).into_owned()
                }
                other => format!("{other:?}"),
            },
            Err(error) => format!("{error:?}"),
        };
        assert!(!text.contains("secret"), "{paths:?} leaked the parent repository: {text}");
    }
}

#[tokio::test]
async fn status_and_structured_diff_are_bounded_and_typed() {
    let (_directory, root) = git_root().await;
    let queries = WorkspaceQueryService::default();
    let owner = ClientScope::new("test", cmux_remote_protocol::SessionId([1; 16]));
    let context = WorkspaceQueryContext::new(&queries, &owner, &root);
    tokio::fs::write(root.canonical_root().join("tracked.txt"), b"after\n").await.unwrap();
    let response = status(&root).await.unwrap();
    let WorkspaceResponse::GitStatus { status } = response else { panic!() };
    assert_eq!(status.changes[0].path, "tracked.txt");
    assert_eq!(status.changes[0].worktree_status, 'M');

    let response =
        diff(&context, &[], false, 3, DiffFormat::Structured, None, None).await.unwrap().commit();
    let WorkspaceResponse::Diff { data, .. } = response else { panic!() };
    let decoded = data.decode().unwrap();
    let json: serde_json::Value = serde_json::from_slice(&decoded).unwrap();
    assert_eq!(json["files"][0]["new_path"], "tracked.txt");
    assert!(json["files"][0]["hunks"][0]["lines"].is_array());
    assert!(json["files"][0].get("metadata").is_none());

    let typed =
        diff(&context, &[], false, 3, DiffFormat::StructuredV1, None, None).await.unwrap().commit();
    let WorkspaceResponse::StructuredDiff { diff, .. } = typed else { panic!() };
    assert_eq!(diff.version, 1);
    assert_eq!(diff.files[0].new_path.as_deref(), Some("tracked.txt"));
    assert!(!diff.files[0].metadata.is_empty());
}

#[cfg(unix)]
#[tokio::test]
async fn status_uses_the_pinned_root_after_its_path_is_replaced() {
    let parent = tempdir().unwrap();
    let root_path = parent.path().join("workspace");
    let pinned_path = parent.path().join("pinned-workspace");
    std::fs::create_dir(&root_path).unwrap();
    git(&root_path, &["init", "-q"]);
    git(&root_path, &["config", "user.email", "test@example.com"]);
    git(&root_path, &["config", "user.name", "Test"]);
    std::fs::write(root_path.join("tracked.txt"), "before\n").unwrap();
    git(&root_path, &["add", "tracked.txt"]);
    git(&root_path, &["commit", "-qm", "initial"]);
    let root = WorkspaceRoot::open(WorkspaceId("pinned-git".into()), root_path.to_str().unwrap())
        .await
        .unwrap();

    std::fs::rename(&root_path, &pinned_path).unwrap();
    std::fs::create_dir(&root_path).unwrap();
    git(&root_path, &["init", "-q"]);
    std::fs::write(root_path.join("replacement.txt"), "replacement\n").unwrap();
    std::fs::write(pinned_path.join("tracked.txt"), "after\n").unwrap();

    let response = status(&root).await.unwrap();
    let WorkspaceResponse::GitStatus { status } = response else { panic!() };
    let paths = status.changes.iter().map(|change| change.path.as_str()).collect::<Vec<_>>();
    assert_eq!(paths, vec!["tracked.txt"]);
}

#[tokio::test]
async fn status_ignores_repository_selecting_environment() {
    const CHILD: &str = "CMUX_GIT_ENVIRONMENT_TEST_CHILD";
    const ROOT: &str = "CMUX_GIT_ENVIRONMENT_TEST_ROOT";
    if std::env::var_os(CHILD).is_some() {
        let root_path = std::env::var_os(ROOT).expect("isolated Git test root is present");
        let root = WorkspaceRoot::open(
            WorkspaceId("git-environment".into()),
            Path::new(&root_path).to_str().unwrap(),
        )
        .await
        .unwrap();
        let response = status(&root).await.unwrap();
        let WorkspaceResponse::GitStatus { status } = response else { panic!() };
        let paths = status.changes.iter().map(|change| change.path.as_str()).collect::<Vec<_>>();
        assert!(paths.contains(&"target-only.txt"), "target status missing: {paths:?}");
        assert!(!paths.contains(&"decoy-only.txt"), "decoy status escaped its workspace");
        return;
    }

    let (target, _target_root) = git_root().await;
    let (decoy, _decoy_root) = git_root().await;
    std::fs::write(target.path().join("target-only.txt"), "target\n").unwrap();
    std::fs::write(decoy.path().join("decoy-only.txt"), "decoy\n").unwrap();
    cmux_unix_socket::runs_one_test(
        Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg("workspace::git::tests::status_ignores_repository_selecting_environment")
            .arg("--nocapture")
            .env(CHILD, "1")
            .env(ROOT, target.path())
            .env("GIT_DIR", decoy.path().join(".git"))
            .env("GIT_WORK_TREE", decoy.path()),
    );
}

#[tokio::test]
async fn structured_diff_decodes_modified_git_paths() {
    let (_directory, root) = git_root().await;
    let paths =
        ["quote\"name.bin", "tab\tname.bin", "\u{65e5}\u{672c}\u{8a9e}.bin", "folder b/name.bin"];
    for (index, path) in paths.iter().enumerate() {
        write_test_file(root.canonical_root(), path, format!("before {index}\0").as_bytes());
    }
    git(root.canonical_root(), &["add", "."]);
    git(root.canonical_root(), &["commit", "-qm", "special paths"]);
    for (index, path) in paths.iter().enumerate() {
        write_test_file(root.canonical_root(), path, format!("after {index}\0").as_bytes());
    }

    let parsed = structured_diff(&root, false).await;
    assert_eq!(parsed.files.len(), paths.len());
    for path in paths {
        let file = parsed
            .files
            .iter()
            .find(|file| file.new_path.as_deref() == Some(path))
            .unwrap_or_else(|| panic!("missing modified path {path:?}"));
        assert_eq!(file.old_path.as_deref(), Some(path));
        assert!(file.hunks.is_empty());
    }
}

#[tokio::test]
async fn structured_diff_decodes_renamed_git_paths() {
    let (_directory, root) = git_root().await;
    let paths = [
        ("old\"quote.txt", "new\"quote.txt"),
        ("old\ttab.txt", "new\ttab.txt"),
        ("\u{53e4}\u{3044}.txt", "\u{65b0}\u{3057}\u{3044}.txt"),
        ("old b/path.txt", "new b/path.txt"),
    ];
    for (index, (old, _new)) in paths.iter().enumerate() {
        write_test_file(
            root.canonical_root(),
            old,
            format!("unique contents {index}\n").as_bytes(),
        );
    }
    git(root.canonical_root(), &["add", "."]);
    git(root.canonical_root(), &["commit", "-qm", "rename sources"]);
    for (old, new) in paths {
        let new_path = root.canonical_root().join(new);
        if let Some(parent) = new_path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::rename(root.canonical_root().join(old), new_path).unwrap();
    }
    git(root.canonical_root(), &["add", "-A"]);

    let parsed = structured_diff(&root, true).await;
    assert_eq!(parsed.files.len(), paths.len());
    for (old, new) in paths {
        let file = parsed
            .files
            .iter()
            .find(|file| {
                file.old_path.as_deref() == Some(old) && file.new_path.as_deref() == Some(new)
            })
            .unwrap_or_else(|| panic!("missing rename {old:?} -> {new:?}"));
        assert!(file.hunks.is_empty());
    }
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
async fn status_and_diff_run_no_hook_of_the_repository() {
    let (directory, root) = git_root().await;
    let hook = directory.path().join(".git/hooks/post-index-change");
    std::fs::create_dir_all(hook.parent().unwrap()).unwrap();
    std::fs::write(&hook, "#!/bin/sh\ntouch hook-ran\n").unwrap();
    std::fs::set_permissions(&hook, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    name_a_hook(directory.path(), "tracked.txt", git);
    status(&root).await.unwrap();
    structured_diff(&root, false).await;
    assert!(!directory.path().join("hook-ran").exists());
    assert!(!directory.path().join("named-hook-ran").exists());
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
        .args(["-C", &root.display().to_string(), "rev-parse", "HEAD:tracked.txt"])
        .output()
        .unwrap();
    let object = String::from_utf8(object.stdout).unwrap();
    let (folder, rest) = object.trim().split_at(2);
    std::fs::remove_file(root.join(".git/objects").join(folder).join(rest)).unwrap();
    std::fs::write(root.join("tracked.txt"), "changed\n").unwrap();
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
async fn status_and_diff_run_no_program_that_settings_name() {
    let (directory, root) = git_root().await;
    name_programs(directory.path(), git);
    status(&root).await.unwrap();
    let queries = WorkspaceQueryService::default();
    let owner = ClientScope::new("test", cmux_remote_protocol::SessionId([1; 16]));
    let context = WorkspaceQueryContext::new(&queries, &owner, &root);
    // The object is not there, so the diff may fail.
    let _ = diff(&context, &[], false, 3, DiffFormat::StructuredV1, None, None).await;
    assert_eq!(programs_that_ran(directory.path()), Vec::<String>::new());
}
