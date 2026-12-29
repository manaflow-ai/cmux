use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::os::unix::fs::FileExt as _;
use std::os::unix::net::UnixListener;
use std::process::Command;

use super::*;
use cmux_projection::manifest::{Kind, Manifest};
use std::collections::BTreeMap;

struct Listed {
    manifest: Manifest,
    catalog: catalog::Catalog,
    snapshot: snapshot::Snapshot,
    hot_newest: Vec<u32>,
    base_stage: Option<base::BaseStage>,
}

impl Source for Listed {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        self.catalog.read(entry, offset, len)
    }

    fn whole(&self, entry: u32) -> Part {
        self.catalog.whole(entry)
    }
}

fn from_built(built: build::BuiltProjection) -> Listed {
    let raw = built.snapshot.read_all().unwrap();
    let manifest = Manifest::decode(&raw).unwrap();
    Listed {
        manifest,
        catalog: built.catalog,
        snapshot: built.snapshot,
        hot_newest: built.hot_newest,
        base_stage: built.base_stage,
    }
}

fn list(folder: &Path) -> anyhow::Result<Listed> {
    list_with_carry(folder, None)
}

fn list_with_carry(folder: &Path, carry: Option<&CarryFiles>) -> anyhow::Result<Listed> {
    Ok(from_built(build::build(folder, false, &[], carry, true)?))
}

fn head_listing(folder: &Path) -> Listed {
    from_built(head::list_head(folder).unwrap())
}

fn full_listing(folder: &Path) -> Listed {
    let head = head::list_head(folder).unwrap();
    from_built(head::list_full(folder, &head.dirs, false).unwrap().0)
}

fn manifest_kinds(listed: &Listed) -> BTreeMap<String, Kind> {
    (0..u32::try_from(listed.manifest.len()).unwrap())
        .filter_map(|index| {
            listed.manifest.entry(index).map(|entry| (listed.manifest.path_of(index), entry.kind))
        })
        .collect()
}

fn write_file(root: &Path, relative: &str) {
    write_text(root, relative, "x\n");
}

fn write_text(root: &Path, relative: &str, text: &str) {
    let path = root.join(relative);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

#[test]
fn head_extend_manifest_is_a_same_kind_subset() {
    let folder = tempfile::tempdir().unwrap();
    write_file(folder.path(), "README.md");
    write_file(folder.path(), "src/main.rs");
    write_file(folder.path(), ".claude/settings.json");
    write_file(folder.path(), ".claude/hooks/check.sh");
    write_file(folder.path(), ".gitignore");
    write_file(folder.path(), "tracked.txt");
    write_file(folder.path(), "ignored.txt");
    write_file(folder.path(), ".env");
    write_file(folder.path(), ".env.tracked");
    std::fs::write(folder.path().join(".gitignore"), b"ignored.txt\n").unwrap();
    assert!(
        cmux_process::Command::new("git")
            .args(["-C"])
            .arg(folder.path())
            .args(["init", "--quiet"])
            .status()
            .unwrap()
            .success()
    );
    assert!(
        cmux_process::Command::new("git")
            .args(["-C"])
            .arg(folder.path())
            .args(["add", ".gitignore", "tracked.txt"])
            .status()
            .unwrap()
            .success()
    );
    assert!(
        cmux_process::Command::new("git")
            .args(["-C"])
            .arg(folder.path())
            .args(["add", ".env.tracked"])
            .status()
            .unwrap()
            .success()
    );

    let folder = std::fs::canonicalize(folder.path()).unwrap();
    let head = head_listing(&folder);
    let full = full_listing(&folder);
    let head = manifest_kinds(&head);
    let full = manifest_kinds(&full);
    assert!(head.len() < full.len(), "the extend must add entries");
    assert!(head.contains_key("tracked.txt"));
    assert!(head.contains_key(".env.tracked"));
    assert!(head.contains_key(".git/HEAD"));
    assert_eq!(head.get("src"), Some(&Kind::Dir));
    assert!(!full.contains_key("ignored.txt"));
    assert!(!full.contains_key(".env"));
    for (path, kind) in head {
        assert_eq!(full.get(&path), Some(&kind), "head path {path} changed kind");
    }
}

#[test]
fn head_extend_includes_each_harness_folder_recursively() {
    let folder = tempfile::tempdir().unwrap();
    for harness in [".claude", ".codex", ".cursor", ".gemini", ".github", ".vscode"] {
        write_file(folder.path(), &format!("{harness}/nested/config.json"));
    }

    let folder = std::fs::canonicalize(folder.path()).unwrap();
    let head = head_listing(&folder);
    for harness in [".claude", ".codex", ".cursor", ".gemini", ".github", ".vscode"] {
        assert!(head.manifest.resolve(harness).is_some(), "head omitted {harness}");
        assert!(
            head.manifest.resolve(&format!("{harness}/nested/config.json")).is_some(),
            "head did not recurse into {harness}"
        );
    }
}

#[test]
fn head_extend_keeps_thousands_of_nested_files_out_of_the_head() {
    let folder = tempfile::tempdir().unwrap();
    for index in 0..3_000 {
        write_file(folder.path(), &format!("src/file-{index}.txt"));
    }
    write_file(folder.path(), ".codex/config.json");

    let folder = std::fs::canonicalize(folder.path()).unwrap();
    let head = head_listing(&folder);
    let full = full_listing(&folder);
    assert!(full.manifest.len() >= 3_002, "full listing lost files");
    assert!(head.manifest.len() <= 32, "head grew with nested files: {}", head.manifest.len());
    assert!(head.manifest.resolve("src").is_some());
    assert!(head.manifest.resolve("src/file-2999.txt").is_none());
}

fn ask_read(listed: &Listed, entry: u32) -> Part {
    let (machine, mac) = UnixStream::pair().unwrap();
    std::thread::scope(|scope| {
        let worker = scope.spawn(|| serve_reads(BufReader::new(mac), listed, false));
        let mut lines = cmux_tui_git::projection::LineWriter::new(&machine);
        wire::Ask::Read { ask: 7, entry, offset: 0, len: 64 }.write(&mut lines).unwrap();
        lines.flush().unwrap();
        let mut answers =
            cmux_tui_git::projection::LineReader::new(BufReader::new(machine.try_clone().unwrap()));
        let (_, mut parts) = wire::read_answer(&mut answers).unwrap().expect("answer for the read");
        machine.shutdown(std::net::Shutdown::Write).unwrap();
        worker.join().unwrap();
        parts.pop().expect("one read answer")
    })
}

#[test]
fn head_and_extend_answer_asks_from_their_own_indices() {
    let folder = tempfile::tempdir().unwrap();
    write_text(folder.path(), ".codex/config.json", "head\n");
    write_text(folder.path(), "!src/tail.txt", "tail\n");
    let folder = std::fs::canonicalize(folder.path()).unwrap();
    let head = head_listing(&folder);
    let full = full_listing(&folder);

    let head_config = head.manifest.resolve(".codex/config.json").expect("head config");
    assert_eq!(ask_read(&head, head_config), Part::ok(b"head\n".to_vec()));
    let full_config = full.manifest.resolve(".codex/config.json").expect("full config");
    let full_tail = full.manifest.resolve("!src/tail.txt").expect("extended tail");
    assert_eq!(ask_read(&full, full_config), Part::ok(b"head\n".to_vec()));
    assert_eq!(ask_read(&full, full_tail), Part::ok(b"tail\n".to_vec()));
    assert_ne!(head_config, full_config, "extend must exercise index remapping");
}

#[test]
fn an_old_machine_negotiation_sends_no_head_flag() {
    let folder = tempfile::tempdir().unwrap();
    let machine = tempfile::tempdir().unwrap();
    let socket = machine.path().join("machine.sock");
    write_file(folder.path(), "src/tail.txt");
    let listener = UnixListener::bind(&socket).unwrap();
    let server = std::thread::spawn(move || {
        let accept = || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            (serde_json::from_str::<Value>(&line).unwrap(), reader)
        };
        let (identify, mut connection) = accept();
        assert_eq!(identify["cmd"], "identify");
        writeln!(
            connection.get_mut(),
            "{}",
            json!({
                "id": identify["id"], "ok": true, "data": {"capabilities": ["projection-v1"]}
            })
        )
        .unwrap();
        drop(connection);

        let (offer, mut connection) = accept();
        assert_eq!(offer["cmd"], "projection.serve");
        let length = usize::try_from(offer["manifest_bytes"].as_u64().unwrap()).unwrap();
        let mut manifest = vec![0; length];
        cmux_tui_git::projection::LineReader::new(&mut connection)
            .read_exact(&mut manifest)
            .unwrap();
        writeln!(
            connection.get_mut(),
            "{}",
            json!({
                "id": offer["id"], "ok": false, "error_code": "projection.test"
            })
        )
        .unwrap();
        assert!(Manifest::decode(&manifest).unwrap().resolve("src/tail.txt").is_some());
        offer
    });

    let answer = serve_command(&[
        "--socket".into(),
        socket.display().to_string(),
        "--at".into(),
        "/w".into(),
        "--name".into(),
        "p1".into(),
        folder.path().display().to_string(),
    ])
    .unwrap();
    assert_eq!(code(&answer), Some("projection.test"));
    let projection = server.join().unwrap();
    assert!(projection.get("head").is_none(), "legacy dial unexpectedly had head: {projection}");
    assert!(
        projection.get("extend").is_none(),
        "legacy dial unexpectedly had extend: {projection}"
    );
}

#[test]
fn the_manifest_holds_what_a_copy_sends_and_never_a_secret() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path();
    std::fs::create_dir_all(root.join("src")).unwrap();
    std::fs::write(root.join("src/main.rs"), "fn main() {}\n").unwrap();
    std::fs::write(root.join("README.md"), "# hi\n").unwrap();
    std::fs::write(root.join(".env"), "TOKEN=secret\n").unwrap();
    std::fs::create_dir_all(root.join("node_modules/x")).unwrap();
    std::fs::write(root.join("node_modules/x/index.js"), "x\n").unwrap();

    let listed = list(&std::fs::canonicalize(root).unwrap()).unwrap();
    let manifest = &listed.manifest;
    let main = manifest.resolve("src/main.rs").expect("src/main.rs is in the manifest");
    assert_eq!(manifest.entry(main).unwrap().size, 13);
    assert!(manifest.resolve("README.md").is_some());
    assert_eq!(manifest.resolve(".env"), None, "a secret never reaches the manifest");
    assert_eq!(manifest.resolve("node_modules"), None, "a heavy folder stays here");

    // Reads are answered from the file the manifest named; an edit since is re-listed: its stat
    // now and its new bytes (RFD 0007, hard case 7).
    assert_eq!(Source::whole(&listed, main), Part::ok(b"fn main() {}\n".to_vec()));
    assert_eq!(Source::read(&listed, main, 3, 4), Part::ok(b"main".to_vec()));
    std::fs::write(root.join("src/main.rs"), "fn main() { edited(); }\n").unwrap();
    let whole = Source::whole(&listed, main);
    let (stat, bytes) = whole.restat().expect("an edit since the manifest is re-listed");
    assert_eq!((stat.size, bytes), (24, &b"fn main() { edited(); }\n"[..]));
    // Anything that is not a file of the manifest is refused.
    assert_eq!(Source::whole(&listed, 0).status, wire::REFUSED);
    assert_eq!(Source::whole(&listed, 9999).status, wire::REFUSED);
}

#[test]
fn the_sent_line_counts_only_the_file_bytes_answered() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path();
    std::fs::write(root.join("a.txt"), "0123456789").unwrap();
    let listed = list(&std::fs::canonicalize(root).unwrap()).unwrap();
    let entry = listed.manifest.resolve("a.txt").unwrap();
    let sent = Sent::default();
    let counted = Counted { source: &listed, sent: &sent };
    assert_eq!(Source::whole(&counted, entry), Part::ok(b"0123456789".to_vec()));
    assert_eq!(Source::read(&counted, entry, 2, 3), Part::ok(b"234".to_vec()));
    // A refusal is no bytes moved.
    assert_eq!(Source::whole(&counted, 9999).status, wire::REFUSED);
    assert_eq!(sent.line(), json!({"reads": 2, "bytes": 13}));
}

#[test]
fn each_chat_folder_has_its_own_projection_name() {
    assert_eq!(name_of("/home/cmux/work/a"), name_of("/home/cmux/work/a"));
    assert_ne!(name_of("/home/cmux/work/a"), name_of("/home/cmux/work/b"));
    assert!(name_of("/x").bytes().all(|byte| byte.is_ascii_alphanumeric()));
}

#[test]
fn each_chat_has_its_own_projection_and_its_name_is_one_the_machine_takes() {
    let one = chat_name("0c6f2c1e-6a4e-4d8e-9a59-1f7d3c2b9e10");
    let two = chat_name("5b0a9d7e-2f43-4c1b-8e6d-3a9c7f1e2d40");
    assert_ne!(one, two);
    assert_eq!(one, chat_name("0c6f2c1e-6a4e-4d8e-9a59-1f7d3c2b9e10"));
    // The daemon's rule (cmux-tui-core projection.rs): 1-64 letters, digits, - or _.
    assert!(one.len() <= 64);
    assert!(one.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(&byte)));
}

/// A file rewritten by rename after the manifest (git writes its index so: a new inode at the
/// same path) is re-listed, not refused, and read at its new version; it keeps being answered
/// with its stat now, so a machine that lost an answer gets it again.
#[test]
fn a_file_replaced_by_rename_after_the_manifest_is_re_listed_and_read() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path();
    std::fs::write(root.join("index"), "version one").unwrap();
    let listed = list(&std::fs::canonicalize(root).unwrap()).unwrap();
    let entry = listed.manifest.resolve("index").unwrap();
    assert_eq!(Source::read(&listed, entry, 0, 64), Part::ok(b"version one".to_vec()));

    std::fs::write(root.join("index.lock"), "v2").unwrap();
    std::fs::rename(root.join("index.lock"), root.join("index")).unwrap();
    for _ in 0..2 {
        let part = Source::read(&listed, entry, 0, 64);
        let (stat, bytes) = part.restat().expect("re-listed");
        assert_eq!((stat.size, bytes), (2, &b"v2"[..]));
        assert_eq!(stat.mode, 0o644);
    }
    let whole = Source::whole(&listed, entry);
    assert_eq!(whole.restat().map(|(_, bytes)| bytes.to_vec()), Some(b"v2".to_vec()));
    // A symlink put at its path is never read through.
    std::fs::remove_file(root.join("index")).unwrap();
    std::os::unix::fs::symlink("/etc/hostname", root.join("index")).unwrap();
    assert_eq!(Source::read(&listed, entry, 0, 64).status, wire::FAILED);
}

#[test]
fn a_removed_source_is_reported_and_never_falls_back_to_bytes() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path();
    std::fs::write(root.join("gone.txt"), "before").unwrap();
    let listed = list(&std::fs::canonicalize(root).unwrap()).unwrap();
    let entry = listed.manifest.resolve("gone.txt").unwrap();
    std::fs::remove_file(root.join("gone.txt")).unwrap();
    assert_eq!(Source::read(&listed, entry, 0, 16).status, wire::FAILED);
}

#[test]
fn a_huge_single_file_uses_ranged_reads_instead_of_whole() {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path();
    let path = root.join("huge.bin");
    let file = std::fs::File::create(&path).unwrap();
    let size: u64 = 64 * 1024 * 1024 * 1024 + 17;
    file.set_len(size).unwrap();
    let offset = u64::from(u32::MAX) + 4096;
    let sentinel = b"past u32 range";
    file.write_at(sentinel, offset).unwrap();
    drop(file);

    let listed = list(&std::fs::canonicalize(root).unwrap()).unwrap();
    let entry = listed.manifest.resolve("huge.bin").unwrap();
    assert_eq!(listed.manifest.entry(entry).unwrap().size, size);
    assert_eq!(
        Source::read(&listed, entry, offset, sentinel.len() as u32),
        Part::ok(sentinel.to_vec())
    );
    assert_eq!(Source::read(&listed, entry, size - 2, 64), Part::ok(vec![0, 0]));
    assert_eq!(Source::read(&listed, entry, size, 1), Part::ok(Vec::new()));
    assert_eq!(Source::whole(&listed, entry).status, wire::FAILED);
}

#[test]
fn line_carrier_preserves_manifest_bytes_including_newlines_and_nuls() {
    let bytes = b"before\n\0middle\r\nafter\0\n";
    let mut framed = Vec::new();
    cmux_tui_git::projection::LineWriter::new(&mut framed).write_all(bytes).unwrap();
    assert!(framed.starts_with(b"~"));
    assert!(framed.ends_with(b"\n"));

    let mut decoded = Vec::new();
    cmux_tui_git::projection::LineReader::new(BufReader::new(std::io::Cursor::new(framed)))
        .read_to_end(&mut decoded)
        .unwrap();
    assert_eq!(decoded, bytes);
}

#[test]
fn dial_uses_the_line_carrier_for_manifest_bytes() {
    let folder = tempfile::tempdir().unwrap();
    let socket = folder.path().join("carrier.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let manifest = b"manifest\nwith\0bytes\n".to_vec();
    let expected = manifest.clone();
    let server = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut first = String::new();
        reader.read_line(&mut first).unwrap();
        let first: Value = serde_json::from_str(first.trim()).unwrap();
        assert_eq!(first["lines"], true);
        assert_eq!(first["redial"], false);
        assert_eq!(first["manifest_bytes"], expected.len());

        let mut decoded = vec![0; expected.len()];
        cmux_tui_git::projection::LineReader::new(&mut reader).read_exact(&mut decoded).unwrap();
        assert_eq!(decoded, expected);

        let mut writer = stream;
        writer.write_all(b"{\"id\":1,\"ok\":true,\"data\":{}}\n").unwrap();
        writer.flush().unwrap();
        let mut eof = [0u8; 1];
        let _ = reader.read(&mut eof);
    });

    let snap = snapshot::Snapshot::from_bytes(&manifest).unwrap();
    let (reader, answer) =
        dial(&socket, "chat-test", "/workspace", Some(&snap), Offer::Full, false).unwrap();
    assert!(ok(&answer));
    drop(reader);
    server.join().unwrap();
}

#[test]
fn env_zero_disables_projection_without_mutating_machine_state() {
    const CHILD: &str = "CMUX_PROJECTED_FOLDERS_TEST_CHILD";
    if std::env::var_os(CHILD).is_some() {
        assert!(!enabled());
        return;
    }

    let status = Command::new(std::env::current_exe().unwrap())
        .arg("env_zero_disables_projection_without_mutating_machine_state")
        .env(ENV, "0")
        .env(CHILD, "1")
        .status()
        .unwrap();
    assert!(status.success());
}

#[test]
fn each_move_has_its_own_projection_and_its_name_is_one_the_machine_takes() {
    let one = chat_name(&move_key("/home/cmux/work/api"));
    std::thread::sleep(Duration::from_millis(1));
    // A later move of the same folder never mounts an earlier move's edits.
    assert_ne!(one, chat_name(&move_key("/home/cmux/work/api")));
    assert!(one.starts_with(&chat_name(&format!("move-{}", name_of("/home/cmux/work/api")))));
    // The daemon's rule (cmux-tui-core projection.rs): 1-64 letters, digits, - or _.
    assert!(one.len() <= 64);
    assert!(one.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(&byte)));
}

#[test]
fn what_a_server_serves_reads_back_as_written() {
    let served = ServerRecord {
        machine: "m-7f3a".into(),
        chat: "move-p0123456789abcdef-1".into(),
        local: PathBuf::from("/Users/leo/Projects/with\nnewline"),
    };
    assert_eq!(ServerRecord::decode(&served.encode()), Some(served.clone()));
    assert_eq!(ServerRecord::decode(b"no separator"), None);
    assert_eq!(ServerRecord::decode(b"m\0\0/no/chat"), None);
    // A machine that answers no id is recorded as none, and matches only itself.
    let unnamed = ServerRecord { machine: String::new(), ..served };
    assert_eq!(ServerRecord::decode(&unnamed.encode()), Some(unnamed));
}

fn git_in(dir: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.invalid"])
        .args(args)
        .status()
        .unwrap();
    assert!(status.success(), "git {args:?}");
}

#[test]
fn carry_lists_worktrees_and_submodules_without_packing_subfolders() {
    let folder = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(folder.path()).unwrap();
    let repo = root.join("repo");
    std::fs::create_dir_all(repo.join("src")).unwrap();
    std::fs::write(repo.join("src/main.rs"), "fn main() {}\n").unwrap();
    git_in(&repo, &["init", "-q"]);
    git_in(&repo, &["add", "."]);
    git_in(&repo, &["commit", "-qm", "init"]);

    // A supported root still publishes its carried pack.
    let carry = projection_carry(&repo).expect("ordinary repository carries by default");
    let listed = list_with_carry(&repo, Some(&carry)).unwrap();
    assert!(listed.manifest.resolve(".git/cmux-carry.pack").is_some());
    drop(carry);

    let worktree = root.join("worktree");
    git_in(&repo, &["worktree", "add", "--detach", worktree.to_str().unwrap()]);
    git_in(
        &repo,
        &["-c", "protocol.file.allow=always", "submodule", "add", repo.to_str().unwrap(), "module"],
    );
    for at in [worktree, repo.join("module")] {
        assert!(at.join(".git").is_file());
        let carry = projection_carry(&at).expect("linked repositories carry by default");
        let listed = list_with_carry(&at, Some(&carry)).unwrap();
        assert!(listed.manifest.resolve(".git/cmux-carry.pack").is_some());
        assert!(listed.manifest.resolve(".git/cmux-carry.base").is_some());
        // The listing expands the gitfile into a standalone repository before carry
        // adds its entries, so those entries never appear beneath a manifest file.
        let git = listed.manifest.resolve(".git").unwrap();
        assert_eq!(listed.manifest.entry(git).unwrap().kind, Kind::Dir);
    }
    let subfolder = repo.join("src");
    assert!(projection_carry(&subfolder).is_none());
    assert!(list(&subfolder).is_err(), "preserve the listing's existing root-only contract");
}

#[test]
fn carry_skips_bare_repositories_without_a_worktree_git_directory() {
    let folder = tempfile::tempdir().unwrap();
    let bare = folder.path().join("bare");
    git_in(folder.path(), &["init", "--bare", bare.to_str().unwrap()]);

    // A bare repository resolves HEAD for Git, but the projection listing treats it as a plain
    // folder. Carry must follow that same classification and never add a synthetic `.git` path.
    assert!(projection_carry(&bare).is_none());

    let carry_root = tempfile::tempdir().unwrap();
    let base_path = carry_root.path().join("carry.base");
    let pack_path = carry_root.path().join("carry.pack");
    std::fs::write(&base_path, "0".repeat(40)).unwrap();
    std::fs::write(&pack_path, b"pack").unwrap();
    let carry = CarryFiles { base_path, pack_path, folder: carry_root.path().to_path_buf() };
    let listed = list_with_carry(&bare, Some(&carry)).unwrap();
    assert!(listed.manifest.resolve(".git/cmux-carry.base").is_none());
    assert!(listed.manifest.resolve(".git/cmux-carry.pack").is_none());
}

/// RFD 0007, "Tracked files the skip rules keep home": in a folder of repositories, a secret a
/// repository tracks is listed with its real stat and why, and its bytes are refused; an untracked
/// secret is still not listed at all.
#[test]
fn a_tracked_secret_below_a_folder_of_repos_is_listed_with_its_stat_and_never_served() {
    let folder = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(folder.path()).unwrap();
    let repo = root.join("kubernetes");
    std::fs::create_dir_all(repo.join("test/fixtures")).unwrap();
    std::fs::create_dir_all(repo.join("web/node_modules/x")).unwrap();
    std::fs::write(repo.join("web/package.json"), "{}\n").unwrap();
    std::fs::write(repo.join("main.go"), "package main\n").unwrap();
    std::fs::write(repo.join("test/fixtures/server.key"), "PRIVATE KEY BYTES\n").unwrap();
    std::fs::write(repo.join("web/node_modules/x/index.js"), "x\n").unwrap();
    git_in(&repo, &["init", "-q"]);
    git_in(&repo, &["add", "-f", "."]);
    git_in(&repo, &["commit", "-qm", "init"]);
    std::fs::write(repo.join("untracked.pem"), "OTHER KEY\n").unwrap();

    let listed = list(&root).unwrap();
    let manifest = &listed.manifest;
    let key = manifest.resolve("kubernetes/test/fixtures/server.key").expect("the key is listed");
    let meta = std::fs::metadata(repo.join("test/fixtures/server.key")).unwrap();
    let entry = manifest.entry(key).unwrap();
    assert_eq!(entry.size, meta.len());
    assert_eq!(entry.mtime_ns, mtime_ns(&meta));
    assert_eq!(entry.mode, 0o644);
    assert_eq!(manifest.kept(key), Some("secret: key files are shared only on purpose"));
    let heavy = manifest.resolve("kubernetes/web/node_modules/x/index.js").unwrap();
    assert_eq!(manifest.kept(heavy), Some("a heavy folder rebuilt on the machine"));
    assert_eq!(manifest.kept_count(), 2);
    assert_eq!(manifest.resolve("kubernetes/untracked.pem"), None);
    let main = manifest.resolve("kubernetes/main.go").unwrap();
    assert_eq!(manifest.kept(main), None);

    // No byte of it is served, whole or by range.
    assert_eq!(Source::whole(&listed, key), Part::status(wire::REFUSED));
    assert_eq!(Source::read(&listed, key, 0, 4096), Part::status(wire::REFUSED));
    assert_eq!(Source::whole(&listed, main), Part::ok(b"package main\n".to_vec()));
    // And the wire carries the mark.
    let decoded = Manifest::decode(&manifest.encode().unwrap()).unwrap();
    assert_eq!(decoded.kept(key), manifest.kept(key));
}

/// A repository folder itself lists every tracked file with its bytes (tracked secrets were
/// committed on purpose): nothing is kept.
#[test]
fn a_repository_folder_keeps_nothing_home() {
    let folder = tempfile::tempdir().unwrap();
    let repo = std::fs::canonicalize(folder.path()).unwrap();
    std::fs::write(repo.join("server.key"), "TEST KEY\n").unwrap();
    git_in(&repo, &["init", "-q"]);
    git_in(&repo, &["add", "-f", "."]);
    git_in(&repo, &["commit", "-qm", "init"]);
    let listed = list(&repo).unwrap();
    let key = listed.manifest.resolve("server.key").unwrap();
    assert_eq!(listed.manifest.kept(key), None);
    assert_eq!(listed.manifest.kept_count(), 0);
}

/// A stand-in machine socket at `path`: each dial's ask is counted, then answered `ok`.
fn answering(path: &Path) -> Arc<std::sync::atomic::AtomicUsize> {
    use std::sync::atomic::Ordering;
    let listener = UnixListener::bind(path).unwrap();
    let dials = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counted = dials.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let mut reader = BufReader::new(stream);
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap_or(0) == 0 {
                continue;
            }
            counted.fetch_add(1, Ordering::SeqCst);
            let _ = reader.get_mut().write_all(b"{\"ok\":true,\"data\":{}}\n");
            // Read the rest of the dial (its listing line) until the Mac closes it: closing with
            // that line unread makes Linux reset the link, sometimes before the answer is read.
            let _ = std::io::copy(&mut reader, &mut std::io::sink());
        }
    });
    dials
}

#[test]
fn a_redial_prefers_the_quiet_socket_and_falls_back_when_there_is_none() {
    use std::sync::atomic::Ordering;
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("carrier.sock");
    let main = answering(&socket);

    // No quiet socket (an older carrier serve, or a daemon's own socket): the main one.
    assert_eq!(quiet_socket(&socket), None);
    let (dialed, quiet) = redial(&socket, "p1", "/w", None, Offer::Attach);
    assert!(ok(&dialed.unwrap().1));
    assert!(!quiet, "no quiet socket: the main one, as before");
    assert_eq!(main.load(Ordering::SeqCst), 1);

    // A file at the quiet path that is not a socket is no quiet socket.
    let quiet_path = dir.path().join("carrier.sock.quiet");
    std::fs::write(&quiet_path, "").unwrap();
    assert_eq!(quiet_socket(&socket), None);
    let (dialed, quiet) = redial(&socket, "p1", "/w", None, Offer::Attach);
    assert!(ok(&dialed.unwrap().1) && !quiet);
    assert_eq!(main.load(Ordering::SeqCst), 2);
    std::fs::remove_file(&quiet_path).unwrap();

    // A stale quiet socket (nothing accepts on it): the main one.
    drop(UnixListener::bind(&quiet_path).unwrap());
    // Another test forking a process at that moment holds the listener until its child execs, and
    // a dial in that window is accepted, then reset: wait until the socket refuses.
    let stale_by = Instant::now() + Duration::from_secs(10);
    while UnixStream::connect(&quiet_path).is_ok() {
        assert!(Instant::now() < stale_by, "the dropped listener still accepts");
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(quiet_socket(&socket), Some(quiet_path.clone()));
    let (dialed, quiet) = redial(&socket, "p1", "/w", None, Offer::Attach);
    assert!(ok(&dialed.unwrap().1) && !quiet);
    assert_eq!(main.load(Ordering::SeqCst), 3);
    std::fs::remove_file(&quiet_path).unwrap();

    // A live quiet socket: every redial goes there and none to the main one.
    let hushed = answering(&quiet_path);
    for n in 1..=2 {
        let (dialed, quiet) = redial(&socket, "p1", "/w", None, Offer::Attach);
        assert!(ok(&dialed.unwrap().1));
        assert!(quiet, "the quiet socket is preferred");
        assert_eq!(hushed.load(Ordering::SeqCst), n);
    }
    assert_eq!(main.load(Ordering::SeqCst), 3, "no redial reached the main socket");
}

#[test]
fn a_quiet_refusal_is_a_failed_dial_and_the_redial_waits_half_a_second_flat() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("carrier.sock");
    let quiet_path = dir.path().join("carrier.sock.quiet");
    let quiet = UnixListener::bind(&quiet_path).unwrap();
    // The quiet socket closes the dial unanswered, as carrier serve does while the machine sleeps.
    std::thread::spawn(move || {
        for stream in quiet.incoming() {
            drop(stream);
        }
    });
    let (dialed, went_quiet) = redial(&socket, "p1", "/w", None, Offer::Attach);
    assert!(went_quiet);
    let error = format!("{:#}", dialed.expect_err("an unanswered dial fails"));
    assert!(error.contains("without answering"), "{error}");

    let mut backoff = Duration::from_millis(200);
    for _ in 0..10 {
        assert_eq!(retry_wait(true, &mut backoff), QUIET_RETRY);
    }
    assert_eq!(QUIET_RETRY, Duration::from_millis(500));
    let waits: Vec<_> = (0..8).map(|_| retry_wait(false, &mut backoff).as_millis()).collect();
    assert_eq!(
        waits,
        [200, 400, 800, 1600, 3200, 6400, 10_000, 10_000],
        "the main socket backs off"
    );
}

#[test]
fn the_ready_line_splits_the_gate_into_listing_encoding_and_mount() {
    let timing = ready_timing(21_592, 900, 950, 2_000_000, 2_100, Some(400));
    assert_eq!(timing["entries"], 21_592);
    assert_eq!(timing["listed_ms"], 900);
    assert_eq!(timing["encoded_ms"], 950);
    assert_eq!(timing["manifest_bytes"], 2_000_000);
    assert_eq!(timing["ready_ms"], 2_100);
    assert_eq!(timing["mount_ms"], 400);
    // An older machine's answer has no mount time.
    assert!(ready_timing(2, 1, 1, 10, 5, None)["mount_ms"].is_null());
    // One line in the log, for the start matrix to read back.
    assert!(!timing.to_string().contains('\n'));
}

/// Leo, 2026-11-25: a Cloud chat started on an empty folder must still be that folder, projected,
/// so what the agent writes comes back to it. An empty or non-git folder lists to a manifest the
/// machine mounts (never zero bytes, which the machine reads as a resume of a mount it has).
#[test]
fn an_empty_or_non_git_folder_is_projected_not_skipped() {
    let empty = tempfile::tempdir().unwrap();
    let listed = list(&std::fs::canonicalize(empty.path()).unwrap()).unwrap();
    assert_eq!(Source::whole(&listed, 0).status, wire::REFUSED, "no file to serve");
    assert_eq!(listed.manifest.len(), 1, "the folder itself and nothing in it");
    let encoded = listed.snapshot.read_all().unwrap();
    assert!(!encoded.is_empty(), "zero manifest bytes would ask the machine for a resume");
    let decoded = Manifest::decode(&encoded).unwrap();
    assert_eq!(decoded.len(), 1);

    let plain = tempfile::tempdir().unwrap();
    std::fs::write(plain.path().join("notes.txt"), "hi\n").unwrap();
    assert!(!plain.path().join(".git").exists());
    let listed = list(&std::fs::canonicalize(plain.path()).unwrap()).unwrap();
    assert!(listed.manifest.resolve("notes.txt").is_some());
    assert!(!listed.manifest.encode().unwrap().is_empty());
}

#[test]
fn moves_project_by_default_and_env_zero_turns_them_off() {
    const CHILD: &str = "CMUX_PROJECTED_MOVES_TEST_CHILD";
    if let Some(want) = std::env::var_os(CHILD) {
        assert_eq!(moves_enabled(), want == "on");
        return;
    }
    let state = tempfile::tempdir().unwrap();
    for (moves, want) in [(None, "on"), (Some("0"), "off"), (Some("1"), "on")] {
        let mut child = Command::new(std::env::current_exe().unwrap());
        child
            .arg("moves_project_by_default_and_env_zero_turns_them_off")
            .env_remove(ENV)
            .env_remove(MOVES_ENV)
            .env("CMUX_TUI_STATE_DIR", state.path())
            .env(CHILD, want);
        if let Some(moves) = moves {
            child.env(MOVES_ENV, moves);
        }
        assert!(child.status().unwrap().success(), "{moves:?} should be {want}");
    }
}

#[test]
fn a_failed_or_unserved_projection_is_a_fallback_and_off_or_small_is_not() {
    assert_eq!(outcome(Ok(Ok(json!({"ok": true})))), Ok(json!({"ok": true})));
    assert_eq!(outcome(Ok(Err(NotProjected::Off))), Err(None));
    assert_eq!(outcome(Ok(Err(NotProjected::Small))), Err(None));
    let unserved = outcome(Ok(Err(NotProjected::Unserved))).unwrap_err().unwrap();
    assert_eq!(unserved.code, "projection.unserved");
    let failed = outcome(Err(anyhow::anyhow!("mount timed out\nsecond line").context("dial")))
        .unwrap_err()
        .unwrap();
    assert_eq!(failed.code, "projection.failed");
    assert!(failed.why.starts_with("dial: mount timed out"), "{}", failed.why);
    assert!(!failed.why.contains("second line"), "only the first line: {}", failed.why);
    assert_eq!(failed.json()["code"], json!("projection.failed"));
}

/// The whole folder will not come after the head mounted: the Mac's `projection.head_only` names
/// the projection and a reason the agent can read, on one line and cut short.
#[test]
fn a_head_only_dial_names_the_projection_and_a_short_reason() {
    let line = head::head_only_line("chat-1", "the listing failed");
    assert_eq!(line["cmd"], cmux_tui_git::projection::HEAD_ONLY);
    assert_eq!(line["name"], "chat-1");
    assert_eq!(line["reason"], "the listing failed");
    assert!(cmux_tui_git::projection::frame_command(&line.to_string()).is_some());

    let error = anyhow::anyhow!("the machine refused the full listing:\n  {}", "x".repeat(1000))
        .context("listing");
    let reason = head::head_only_reason(&error);
    assert!(reason.starts_with("listing: the machine refused the full listing: xxx"), "{reason}");
    assert!(!reason.contains('\n'));
    assert_eq!(reason.chars().count(), 303, "{reason}");
    assert!(reason.ends_with("..."));
    assert_eq!(head::head_only_reason(&anyhow::anyhow!("short")), "short");
}

#[test]
fn streaming_build_matches_in_memory_manifest_bit_for_bit_including_deep_and_dash_paths() {
    let folder = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(folder.path()).unwrap();
    // Dash vs slash boundary: `a-b/x` vs `a/b/y` where `'-'` (0x2D) < `'/'` (0x2F) in ASCII
    // but `0x00 < '-'` in nul_key order.
    write_text(&root, "a-b/x.txt", "dash\n");
    write_text(&root, "a/b/y.txt", "slash\n");
    write_text(&root, "AGENTS.md", "# agents\n");
    write_text(&root, ".claude/settings.json", "{}\n");
    std::os::unix::fs::symlink("../a/b/y.txt", root.join("a-b/link-to-y")).unwrap();
    // Deep >100-level directory chain to exercise DepthBuckets overflow.
    let deep_dir = (0..105).map(|i| format!("d{i:03}")).collect::<Vec<_>>().join("/");
    write_text(&root, &format!("{deep_dir}/leaf.txt"), "deep\n");
    // Nested repo with a tracked secret and heavy folder.
    let nested = root.join("subrepo");
    write_text(&nested, "lib.rs", "pub fn f() {}\n");
    write_text(&nested, "tls.key", "SECRET\n");
    write_text(&nested, "node_modules/pkg/index.js", "module.exports = 1;\n");
    git_in(&nested, &["init", "-q"]);
    git_in(&nested, &["add", "-f", "."]);
    git_in(&nested, &["commit", "-qm", "init"]);

    let built = list(&root).unwrap();
    // Build reference manifest via legacy in-memory `local::listed` + `Manifest::build`.
    let (set, _) = local::listed(&root, local::Rules::Copy, None).unwrap();
    let home = super::super::project_kept::tracked_kept(&root, &set);
    let root_mtime = std::fs::metadata(&root).map(|m| mtime_ns(&m)).unwrap_or(0);
    let mut items = Vec::new();
    for (rel, file) in &set.files {
        let (size, mt) = match &file.source {
            local::Source::File(p) => {
                let meta = std::fs::symlink_metadata(p).unwrap();
                (meta.len(), mtime_ns(&meta))
            }
            local::Source::Bytes(b) => (b.len() as u64, 0),
            local::Source::Checked(_) => unreachable!(),
        };
        items.push(cmux_projection::manifest::Item {
            path: rel.clone(),
            kind: Kind::File,
            mode: file.permissions,
            size,
            mtime_ns: mt,
            link: None,
        });
    }
    for (rel, linked) in &set.links {
        let mt = std::fs::symlink_metadata(root.join(rel)).map(|m| mtime_ns(&m)).unwrap_or(0);
        items.push(cmux_projection::manifest::Item {
            path: rel.clone(),
            kind: Kind::Link,
            mode: 0o777,
            size: 0,
            mtime_ns: mt,
            link: Some(linked.target.clone()),
        });
    }
    items.extend(home.iter().map(|k| k.item.clone()));
    let mut reference = Manifest::build(root_mtime, items).unwrap();
    for k in &home {
        if let Some(idx) = reference.resolve(&k.item.path) {
            reference.keep_home(idx, k.why.text()).unwrap();
        }
    }
    let ref_wire = reference.encode().unwrap();
    let streamed_wire = built.snapshot.read_all().unwrap();
    assert_eq!(
        streamed_wire, ref_wire,
        "streamed wire manifest must match Manifest::build bit-for-bit"
    );

    // Verify revision::split_streaming over Catalog matches revision::split(&reference).
    let expected_split = cmux_projection::revision::split(&reference).unwrap();
    let mut streamed_pieces = Vec::new();
    let summary = cmux_projection::revision::split_streaming(&built.catalog, &mut |piece| {
        streamed_pieces.push(piece);
        Ok(())
    })
    .unwrap();
    assert_eq!(summary.root, expected_split.root);
    assert_eq!(summary.piece_hashes.len(), expected_split.pieces.len());
    assert_eq!(summary.tree(), expected_split.tree());

    // Verify project_hot::pick_catalog matches project_hot::pick.
    let dirty = vec!["a/b/y.txt".to_owned()];
    let ref_hot = super::super::project_hot::pick(&reference, &dirty);
    let cat_hot =
        super::super::project_hot::pick_catalog(&built.catalog, &dirty, &built.hot_newest);
    assert_eq!(cat_hot, ref_hot);

    // Verify BaseStage streams an equivalent Bring Back base manifest.
    let mut stage = built.base_stage.expect("want_base requested");
    let mut json_bytes = Vec::new();
    let repos =
        super::super::git_back::nested_bases(&root, ["subrepo/.git/HEAD".to_owned()].iter());
    let sha = stage.write_json(&mut json_bytes, None, &repos).unwrap();
    assert_eq!(sha.len(), 64);
    let decoded_base: super::super::Manifest = serde_json::from_slice(&json_bytes).unwrap();
    assert!(decoded_base.projected);
    assert!(decoded_base.files.contains_key("a-b/x.txt"));
    assert!(decoded_base.files.contains_key("a/b/y.txt"));
    assert!(decoded_base.files.contains_key(&format!("{deep_dir}/leaf.txt")));
    assert_eq!(
        decoded_base.links.get("a-b/link-to-y").map(|l| l.target.as_str()),
        Some("../a/b/y.txt")
    );
    assert!(decoded_base.repos.contains_key("subrepo"));
}

#[test]
fn scoped_registry_isolates_same_remote_across_machines() {
    let rec_a = registry::ScopedRecord {
        remote: "/home/cmux/work/shared".into(),
        name: "chat-a".into(),
        served: ServerRecord {
            machine: "machine-a".into(),
            chat: "a".into(),
            local: PathBuf::from("/Users/test/repo"),
        },
    };
    let rec_b = registry::ScopedRecord {
        remote: "/home/cmux/work/shared".into(),
        name: "chat-b".into(),
        served: ServerRecord {
            machine: "machine-b".into(),
            chat: "b".into(),
            local: PathBuf::from("/Users/test/repo"),
        },
    };
    assert_eq!(registry::ScopedRecord::decode(&rec_a.encode()), Some(rec_a.clone()));
    assert_ne!(
        registry::slot_key(&rec_a.served.machine, &rec_a.remote, &rec_a.name),
        registry::slot_key(&rec_b.served.machine, &rec_b.remote, &rec_b.name),
    );
}

#[test]
fn projection_cache_env_and_pass1_early_bailout_preserve_fit_and_base() {
    let folder = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(folder.path()).unwrap();
    write_text(&root, "AGENTS.md", "# cached\n");
    write_text(&root, "pkg/src/lib.rs", "pub fn cached() -> i32 { 42 }\n");

    assert!(cache::enabled_by(None));
    assert!(cache::enabled_by(Some("1")));
    assert!(!cache::enabled_by(Some("0")));
    assert!(!cache::enabled_by(Some("false")));
    assert!(!cache::enabled_by(Some("off")));

    // Exercise Pass 1 early bailout when total_bincode_bytes exceeds fit_budget. The whole listing
    // is about 4,400 bytes; leaving every `big-NN/` still lists each as an empty folder (about
    // 2,200 bytes in all), so the budget sits between the two: the fit has room to succeed.
    for i in 0..40 {
        write_text(&root, &format!("big-{i:02}/file.txt"), "hello\n");
    }
    let fitted = build::build_with_budget(&root, false, &[], None, true, 3_000).unwrap();
    let raw = fitted.snapshot.read_all().unwrap();
    let manifest = Manifest::decode(&raw).unwrap();
    assert!(
        manifest.resolve(super::super::left_note::NAME).is_some(),
        "early-bailout pass 1 must still trigger project_fit pruning and emit left note"
    );
    assert!(fitted.base_stage.is_some(), "pruned pass 1 must still produce Bring Back base stage");
}

#[test]
fn staged_record_read_into_and_depth_buckets_overflow_round_trip() {
    let mut rec_a = sort::StagedRecord {
        nul_key: sort::StagedRecord::key_bytes("alpha/beta/gamma.rs"),
        priority: sort::PRIO_REAL,
        rec_kind: sort::REC_FILE,
        origin_kind: sort::ORIGIN_ROOT,
        has_id: true,
        mode: 0o644,
        size: 12_345,
        mtime_ns: 1_700_000_000_123_456_789,
        dev: 42,
        ino: 99_001,
        aux_a: 7,
        aux_b: 88,
        text_a: b"alt/subpath".to_vec(),
        text_b: b"mac/target".to_vec(),
    };
    let rec_b = sort::StagedRecord {
        nul_key: sort::StagedRecord::key_bytes("z.txt"),
        priority: sort::PRIO_KEPT,
        rec_kind: sort::REC_KEPT_FILE,
        origin_kind: sort::ORIGIN_NONE,
        has_id: false,
        mode: 0o600,
        size: 0,
        mtime_ns: -5,
        dev: 0,
        ino: 0,
        aux_a: 0,
        aux_b: 0,
        text_a: Vec::new(),
        text_b: Vec::new(),
    };

    let mut wire = Vec::new();
    rec_a.write_to(&mut wire).unwrap();
    rec_b.write_to(&mut wire).unwrap();

    let mut cursor = std::io::Cursor::new(&wire);
    let mut reused = sort::StagedRecord::empty();
    assert!(reused.read_into(&mut cursor).unwrap());
    assert_eq!(reused.nul_key, rec_a.nul_key);
    assert_eq!(reused.priority, rec_a.priority);
    assert_eq!(reused.rec_kind, rec_a.rec_kind);
    assert_eq!(reused.origin_kind, rec_a.origin_kind);
    assert_eq!(reused.has_id, rec_a.has_id);
    assert_eq!(reused.mode, rec_a.mode);
    assert_eq!(reused.size, rec_a.size);
    assert_eq!(reused.mtime_ns, rec_a.mtime_ns);
    assert_eq!(reused.dev, rec_a.dev);
    assert_eq!(reused.ino, rec_a.ino);
    assert_eq!(reused.aux_a, rec_a.aux_a);
    assert_eq!(reused.aux_b, rec_a.aux_b);
    assert_eq!(reused.text_a, rec_a.text_a);
    assert_eq!(reused.text_b, rec_a.text_b);

    // Reusing the same record for a shorter record with empty text_a/text_b clears prior tails.
    assert!(reused.read_into(&mut cursor).unwrap());
    assert_eq!(reused.nul_key, rec_b.nul_key);
    assert!(reused.text_a.is_empty());
    assert!(reused.text_b.is_empty());
    assert_eq!(reused.mtime_ns, -5);
    assert!(!reused.read_into(&mut cursor).unwrap());

    // Overflow depth buckets (>96) skip non-matching depths and copy matching depths intact.
    let mut bw = sort::DepthBucketsWriter::new().unwrap();
    bw.push(98, &rec_a).unwrap();
    bw.push(100, &rec_b).unwrap();
    rec_a.size = 777;
    bw.push(100, &rec_a).unwrap();
    let mut buckets = bw.finish().unwrap();
    assert_eq!(buckets.count_at(98), 1);
    assert_eq!(buckets.count_at(100), 2);
    let mut f100 = buckets.take_depth_file(100).unwrap().unwrap();
    assert!(reused.read_into(&mut f100).unwrap());
    assert_eq!(reused.nul_key, rec_b.nul_key);
    assert!(reused.read_into(&mut f100).unwrap());
    assert_eq!(reused.size, 777);
    assert!(!reused.read_into(&mut f100).unwrap());
}

#[test]
fn disk_merge_iter_and_merge_batch_match_in_memory_sort() {
    use std::io::{BufWriter, Seek as _, SeekFrom, Write as _};

    let make = |path: &str, prio: u8, size: u64, ta: &[u8], tb: &[u8]| sort::StagedRecord {
        nul_key: sort::StagedRecord::key_bytes(path),
        priority: prio,
        rec_kind: sort::REC_FILE,
        origin_kind: sort::ORIGIN_ROOT,
        has_id: size.is_multiple_of(2),
        mode: 0o644,
        size,
        mtime_ns: 1_700_000_000 + size as i64,
        dev: 1,
        ino: size,
        aux_a: size * 3,
        aux_b: size * 5,
        text_a: ta.to_vec(),
        text_b: tb.to_vec(),
    };

    // 4 uneven interleaved runs with equal keys, differing priorities, and varying text tails.
    let runs_data: Vec<Vec<sort::StagedRecord>> = vec![
        vec![
            make("a/z.rs", sort::PRIO_GIT_OWN, 10, b"alt/a", b""),
            make("c/shared.rs", sort::PRIO_KEPT, 11, b"kept-reason", b"mac-target"),
            make("b/m.rs", sort::PRIO_REAL, 12, b"", b""),
            make("d/1.rs", sort::PRIO_BORROWED, 13, b"x", b"y"),
            make("a/a.rs", sort::PRIO_REAL, 14, b"", b""),
        ],
        vec![make("c/shared.rs", sort::PRIO_REAL, 20, b"", b"")],
        vec![
            make("e/last.rs", sort::PRIO_REAL, 30, b"long-text-a-payload", b"long-text-b"),
            make("c/shared.rs", sort::PRIO_UNTRACKED, 31, b"", b""),
            make("a/z.rs", sort::PRIO_REAL, 32, b"", b""),
            make("b/a.rs", sort::PRIO_CARRY, 33, b"carry", b""),
            make("d/0.rs", sort::PRIO_REAL, 34, b"", b""),
            make("a/b.rs", sort::PRIO_GIT_COMMON, 35, b"cmn", b""),
            make("b/z.rs", sort::PRIO_EXPLICIT_DIR, 36, b"", b""),
            make("c/a.rs", sort::PRIO_REAL, 37, b"", b""),
        ],
        vec![
            make("c/shared.rs", sort::PRIO_BORROWED, 40, b"brw", b""),
            make("a/z.rs", sort::PRIO_KEPT, 41, b"kept", b""),
            make("0/first.rs", sort::PRIO_REAL, 42, b"", b""),
        ],
    ];

    let mut expected: Vec<sort::StagedRecord> = runs_data.iter().flatten().cloned().collect();
    expected.sort_unstable_by(sort::StagedRecord::cmp_order);

    #[derive(Debug, PartialEq, Eq)]
    struct RecordSnap {
        nul_key: Vec<u8>,
        priority: u8,
        rec_kind: u8,
        origin_kind: u8,
        has_id: bool,
        mode: u32,
        size: u64,
        mtime_ns: i64,
        dev: u64,
        ino: u64,
        aux_a: u64,
        aux_b: u64,
        text_a: Vec<u8>,
        text_b: Vec<u8>,
    }

    let key_tuple = |r: &sort::StagedRecord| RecordSnap {
        nul_key: r.nul_key.clone(),
        priority: r.priority,
        rec_kind: r.rec_kind,
        origin_kind: r.origin_kind,
        has_id: r.has_id,
        mode: r.mode,
        size: r.size,
        mtime_ns: r.mtime_ns,
        dev: r.dev,
        ino: r.ino,
        aux_a: r.aux_a,
        aux_b: r.aux_b,
        text_a: r.text_a.clone(),
        text_b: r.text_b.clone(),
    };
    let expected_tuples: Vec<_> = expected.iter().map(key_tuple).collect();

    // 1. Exercise RunSorter::spill + MergeIter::Disk::next_record across 4 spilled disk runs.
    let mut sorter = sort::RunSorter::new().unwrap();
    for run in &runs_data {
        for rec in run {
            sorter.push(rec.clone()).unwrap();
        }
        sorter.spill_now().unwrap();
    }
    let mut sorted_runs = sorter.finish().unwrap();
    let mut iter = sorted_runs.iter().unwrap();
    let mut from_disk_iter = Vec::new();
    while let Some(rec) = iter.next_record().unwrap() {
        from_disk_iter.push(key_tuple(&rec));
    }
    assert_eq!(from_disk_iter, expected_tuples);

    // 2. Exercise merge_batch directly across 4 pre-sorted run files.
    let mut run_files = Vec::new();
    for run in &runs_data {
        let mut sorted = run.clone();
        sorted.sort_unstable_by(sort::StagedRecord::cmp_order);
        let mut w = BufWriter::new(tempfile::tempfile().unwrap());
        for rec in &sorted {
            rec.write_to(&mut w).unwrap();
        }
        w.flush().unwrap();
        let mut f = w.into_inner().unwrap();
        f.seek(SeekFrom::Start(0)).unwrap();
        run_files.push(f);
    }
    let mut merged = sort::merge_batch_for_test(&mut run_files).unwrap();
    let mut from_merge_batch = Vec::new();
    let mut reused = sort::StagedRecord::empty();
    while reused.read_into(&mut merged).unwrap() {
        from_merge_batch.push(key_tuple(&reused));
    }
    assert_eq!(from_merge_batch, expected_tuples);
}
