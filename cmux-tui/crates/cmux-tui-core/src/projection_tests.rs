use super::*;

#[test]
fn only_a_projection_serve_line_is_a_projection_frame() {
    assert_eq!(
        frame_command(r#"{"id":1,"cmd":"projection.serve","name":"a","at":"/x"}"#),
        Some(SERVE)
    );
    assert_eq!(frame_command(r#"{"id":1,"cmd":"fs.read","path":"projection.serve"}"#), None);
    assert_eq!(
        frame_command(r#"{"id":1,"cmd":"projection.serve","protocol":"x","name":"a","at":"/x"}"#),
        None
    );
}

#[test]
fn a_mount_point_outside_the_roots_or_not_plain_is_refused() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let roots = vec![home.path().to_path_buf()];
    let inside = home.path().join("work").join("chat");
    assert!(mount_point(inside.to_str().unwrap(), &roots).is_ok());
    assert!(mount_point("/etc/cmux-projection-test", &roots).is_err());
    assert!(mount_point("relative/path", &roots).is_err());
    let dotted = format!("{}/work/../../escape", home.path().display());
    assert!(mount_point(&dotted, &roots).is_err());
}

#[test]
fn a_rejected_mount_does_not_create_parent_directories() {
    let root = cmux_unix_socket::short_test_dir("proj-root");
    let outside = cmux_unix_socket::short_test_dir("proj-outside");
    let missing = outside.path().join("never-created").join("chat");
    assert!(mount_point(missing.to_str().unwrap(), &[root.path().to_path_buf()]).is_err());
    assert!(!outside.path().join("never-created").exists());
}

#[cfg(unix)]
#[test]
fn a_mount_point_symlink_cannot_escape_the_roots() {
    use std::os::unix::fs::symlink;

    let home = cmux_unix_socket::short_test_dir("proj-symlink");
    let roots = vec![home.path().to_path_buf()];
    let outside = cmux_unix_socket::short_test_dir("proj-outside");
    let link = home.path().join("link");
    symlink(outside.path(), &link).unwrap();
    assert!(mount_point(link.to_str().unwrap(), &roots).is_err());
}

#[test]
fn a_bad_name_or_an_unknown_reattach_is_refused_with_its_code() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let roots = vec![home.path().to_path_buf()];
    let at = home.path().join("p");
    let line = |name: &str| {
        json!({"id": 1, "cmd": SERVE, "name": name, "at": at, "manifest_bytes": 0}).to_string()
    };
    let refused = |line: String| attach(&line, &mut std::io::empty(), &roots).err().unwrap().0;
    assert_eq!(refused(line("../x")), "projection.params_invalid");
    assert_eq!(refused(line("never-mounted")), "projection.unknown");
}

#[test]
fn a_revision_the_machine_cannot_fetch_is_refused_with_its_own_code() {
    let reference = |origin: &str| RevisionRef {
        root: "0".repeat(64),
        origin: origin.into(),
        grant: "csg_x".into(),
    };
    // Not https: the machine never sends the grant over it.
    assert_eq!(
        fetch_revision(&reference("http://store.example")).err().unwrap().0,
        "projection.revision_unavailable"
    );
    // A store that does not answer.
    assert_eq!(
        fetch_revision(&reference("http://127.0.0.1:1")).err().unwrap().0,
        "projection.revision_unavailable"
    );
}

#[test]
fn a_revision_in_the_store_is_fetched_and_assembled() {
    use std::io::{BufRead as _, Write as _};

    use cmux_projection::manifest::{Item, Kind, Manifest};

    let items: Vec<Item> = (0..3000)
        .map(|n| Item {
            path: format!("d{:02}/s{}/file-{n:05}-with-a-long-enough-name.rs", n % 40, n % 3),
            kind: Kind::File,
            mode: 0o644,
            size: n,
            mtime_ns: 5,
            link: None,
        })
        .collect();
    let manifest = Manifest::build(1, items).unwrap();
    let split = cmux_projection::revision::split(&manifest).unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let pieces: HashMap<String, Vec<u8>> =
        split.pieces.iter().map(|piece| (piece.sha256.clone(), piece.bytes.clone())).collect();
    let served = std::thread::spawn(move || {
        // One request per connection, until the test drops the last reference.
        for conn in listener.incoming().flatten() {
            let mut reader = std::io::BufReader::new(conn.try_clone().unwrap());
            let mut line = String::new();
            reader.read_line(&mut line).unwrap_or(0);
            let sha =
                line.split_whitespace().nth(1).and_then(|p| p.rsplit('/').next()).unwrap_or("");
            let mut authed = false;
            loop {
                let mut header = String::new();
                if reader.read_line(&mut header).unwrap_or(0) == 0 || header.trim().is_empty() {
                    break;
                }
                authed |= header.to_ascii_lowercase().starts_with("authorization:")
                    && header.contains("csg_good");
            }
            let mut conn = conn;
            let _ = match pieces.get(sha) {
                Some(bytes) if authed => {
                    let mut out = format!(
                        "HTTP/1.1 200 OK\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                        bytes.len()
                    )
                    .into_bytes();
                    out.extend_from_slice(bytes);
                    conn.write_all(&out)
                }
                _ => conn.write_all(
                    b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
                ),
            };
        }
    });
    let origin = format!("http://127.0.0.1:{port}");
    let fetched = fetch_revision(&RevisionRef {
        root: split.root.clone(),
        origin: origin.clone(),
        grant: "csg_good".into(),
    })
    .ok()
    .unwrap();
    assert_eq!(fetched, manifest);
    // A grant the store refuses is the same refusal, not a hang or a panic.
    let refused =
        fetch_revision(&RevisionRef { root: split.root, origin, grant: "csg_bad".into() });
    assert_eq!(refused.err().unwrap().0, "projection.revision_unavailable");
    drop(served);
}

/// The whole path on a machine with FUSE: a dial with a manifest mounts it, the mount lists what
/// the manifest has without asking the Mac, a read asks the Mac over the same dial, and a write
/// stays on the machine.
#[cfg(target_os = "linux")]
#[test]
fn a_dial_mounts_its_manifest_and_reads_ask_the_mac() {
    use cmux_projection::link::{Source, answer_asks};
    use cmux_projection::manifest::{Item, Kind, Manifest};
    use cmux_projection::wire::Part;

    if !Path::new("/dev/fuse").exists()
        || std::process::Command::new("fusermount3").arg("-V").output().is_err()
    {
        eprintln!("skipping: no FUSE here");
        return;
    }
    let home = cmux_unix_socket::short_test_dir("proj");
    let roots = vec![std::fs::canonicalize(home.path()).unwrap()];
    let at = roots[0].join("work").join("chat");
    let items = vec![
        Item {
            path: "README.md".into(),
            kind: Kind::File,
            mode: 0o644,
            size: 5,
            mtime_ns: 1,
            link: None,
        },
        Item {
            path: "src/lib.rs".into(),
            kind: Kind::File,
            mode: 0o644,
            size: 3,
            mtime_ns: 1,
            link: None,
        },
    ];
    let manifest = Manifest::build(1, items).unwrap();
    let readme = manifest.resolve("README.md").unwrap();
    let encoded = manifest.encode().unwrap();

    struct Mac {
        readme: u32,
    }
    impl Source for Mac {
        fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
            let whole = self.whole(entry).bytes;
            let start = (offset as usize).min(whole.len());
            let end = (start + len as usize).min(whole.len());
            Part::ok(whole[start..end].to_vec())
        }
        fn whole(&self, entry: u32) -> Part {
            Part::ok(if entry == self.readme { b"hello".to_vec() } else { b"lib".to_vec() })
        }
    }

    let (machine, mac) = UnixStream::pair().unwrap();
    let first = json!({
        "id": 7,
        "cmd": SERVE,
        "name": "test-chat",
        "at": at,
        "manifest_bytes": encoded.len(),
    })
    .to_string();
    let served = std::thread::spawn(move || serve(&machine, &first, encoded, &roots));
    let mut answer = String::new();
    let mut reader = std::io::BufReader::new(mac.try_clone().unwrap());
    std::io::BufRead::read_line(&mut reader, &mut answer).unwrap();
    let answer: Value = serde_json::from_str(&answer).unwrap();
    if answer["error_code"] == "projection.mount_failed" {
        eprintln!("skipping: FUSE refused the mount here: {}", answer["error"]);
        return;
    }
    assert_eq!(answer["ok"], true, "{answer}");
    assert_eq!(answer["data"]["files"], 2);
    let writer = mac.try_clone().unwrap();
    let answering = std::thread::spawn(move || answer_asks(reader, writer, &Mac { readme }));

    let mut names: Vec<String> = std::fs::read_dir(&at)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    assert_eq!(names, ["README.md", "src"]);
    assert_eq!(std::fs::read_to_string(at.join("README.md")).unwrap(), "hello");
    std::fs::write(at.join("src/new.rs"), "new").unwrap();
    assert_eq!(std::fs::read_to_string(at.join("src/new.rs")).unwrap(), "new");

    mac.shutdown(std::net::Shutdown::Both).unwrap();
    served.join().unwrap();
    let _ = answering.join();
    let projected = projections().lock().unwrap().remove("test-chat").unwrap();
    if let Some(mounted) = projected.mounted.lock().unwrap().take() {
        mounted.unmount();
    }
    // The edit outlives the mount, in the daemon's own state folder.
    let state =
        crate::platform::workspace_state_dir().unwrap().join("projections").join("test-chat");
    assert_eq!(std::fs::read_to_string(state.join("upper/src/new.rs")).unwrap(), "new");
    let _ = std::fs::remove_dir_all(&state);
}

#[test]
fn bytes_sent_as_lines_come_back_whole_and_every_line_is_marked() {
    let bytes: Vec<u8> = (0..3_000_000u32).map(|n| (n % 251) as u8).collect();
    let mut sent = Vec::new();
    {
        let mut writer = LineWriter::new(&mut sent);
        writer.write_all(&bytes).unwrap();
        writer.write_all(b"\n tail").unwrap();
        writer.flush().unwrap();
    }
    assert!(
        sent.split(|byte| *byte == b'\n').filter(|line| !line.is_empty()).all(|line| {
            line.first() == Some(&LINE_MARK) && line.len() <= LINE_BYTES / 3 * 4 + 8
        })
    );
    let mut back = Vec::new();
    LineReader::new(std::io::Cursor::new(sent)).read_to_end(&mut back).unwrap();
    assert_eq!(back.len(), bytes.len() + 6);
    assert_eq!(back.get(..bytes.len()), Some(bytes.as_slice()));
    assert_eq!(back.get(bytes.len()..), Some(&b"\n tail"[..]));
}

#[test]
fn a_line_without_the_mark_is_refused() {
    let mut back = Vec::new();
    let error =
        LineReader::new(std::io::Cursor::new(b"{\"id\":1}\n".to_vec())).read_to_end(&mut back);
    assert_eq!(error.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
}

#[test]
fn binary_lines_come_back_whole_mixed_with_base64_ones() {
    // Every byte value, newlines and escapes among them, on both sides of a line's cut.
    let bytes: Vec<u8> =
        (0..2_500_000u32).map(|n| (n.wrapping_mul(2_654_435_761) >> 11) as u8).collect();
    let mut sent = Vec::new();
    {
        let mut writer = LineWriter::new(&mut sent);
        writer.write_all(b"head\n").unwrap();
    }
    {
        let mut writer = LineWriter::binary(&mut sent);
        writer.write_all(&bytes).unwrap();
        writer.write_all(b"\n\\n\\").unwrap();
        writer.flush().unwrap();
    }
    let lines: Vec<&[u8]> =
        sent.split(|byte| *byte == b'\n').filter(|line| !line.is_empty()).collect();
    assert_eq!(lines.first().and_then(|line| line.first()), Some(&LINE_MARK));
    assert!(
        lines
            .iter()
            .skip(1)
            .all(|line| { line.first() == Some(&BINARY_MARK) && line.len() <= LINE_BYTES * 2 + 1 })
    );
    // About 1/128 of noise is escaped: far under base64's third.
    let binary: usize = lines.iter().skip(1).map(|line| line.len() + 1).sum();
    assert!(binary < bytes.len() + bytes.len() / 50, "{binary}");
    let mut back = Vec::new();
    LineReader::new(std::io::Cursor::new(sent)).read_to_end(&mut back).unwrap();
    assert_eq!(back.get(..5), Some(&b"head\n"[..]));
    assert_eq!(back.get(5..5 + bytes.len()), Some(bytes.as_slice()));
    assert_eq!(back.get(5 + bytes.len()..), Some(&b"\n\\n\\"[..]));
}

#[test]
fn a_binary_line_with_a_bad_escape_is_refused() {
    let mut back = Vec::new();
    let error = LineReader::new(std::io::Cursor::new(b"!ab\\x\n".to_vec())).read_to_end(&mut back);
    assert_eq!(error.unwrap_err().kind(), std::io::ErrorKind::InvalidData);
}

#[test]
fn only_a_serve_dial_that_says_wire_2_gets_binary_lines_and_packed_answers() {
    assert!(wants_wire(
        r#"{"id":1,"cmd":"projection.serve","name":"a","at":"/x","lines":true,"wire":2}"#
    ));
    assert!(!wants_wire(r#"{"id":1,"cmd":"projection.serve","name":"a","at":"/x","lines":true}"#));
    assert!(!wants_wire(r#"{"id":1,"cmd":"projection.layer","name":"a","at":"/x","wire":2}"#));
}

/// The bytes a projection's answers cost on the carrier, before (plain answers in base64 lines)
/// and after (packed answers in binary lines), for every file of this crate's source folder.
#[test]
fn packed_answers_in_binary_lines_cost_less_than_base64_ones() {
    use cmux_projection::wire::{Part, read_answer, write_answer, write_packed_answer};
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files: Vec<Vec<u8>> = Vec::new();
    let mut stack = vec![folder];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                stack.push(path);
            } else {
                files.push(std::fs::read(path).unwrap());
            }
        }
    }
    let raw: usize = files.iter().map(Vec::len).sum();
    let (mut before, mut after) = (Vec::new(), Vec::new());
    for (ask, file) in files.iter().enumerate() {
        let parts = [Part::ok(file.clone())];
        let ask = u32::try_from(ask).unwrap();
        // As the Mac answers: through a 1 MiB buffer, flushed after each answer.
        let mut plain = std::io::BufWriter::with_capacity(1 << 20, LineWriter::new(&mut before));
        write_answer(&mut plain, ask, &parts).unwrap();
        plain.flush().unwrap();
        drop(plain);
        let mut packed = std::io::BufWriter::with_capacity(1 << 20, LineWriter::binary(&mut after));
        write_packed_answer(&mut packed, ask, &parts).unwrap();
        packed.flush().unwrap();
    }
    eprintln!(
        "{} files, {raw} bytes: base64 plain {} bytes, binary packed {} bytes ({:.2}x)",
        files.len(),
        before.len(),
        after.len(),
        before.len() as f64 / after.len() as f64
    );
    assert!(after.len() * 2 < before.len());
    let mut reader = LineReader::new(std::io::Cursor::new(after));
    for file in &files {
        let (_, parts) = read_answer(&mut reader).unwrap().unwrap();
        assert_eq!(&parts[0].bytes, file);
    }
}

#[test]
fn only_a_dial_that_says_lines_gets_lines() {
    assert!(wants_lines(r#"{"id":1,"cmd":"projection.serve","name":"a","at":"/x","lines":true}"#));
    assert!(!wants_lines(r#"{"id":1,"cmd":"projection.serve","name":"a","at":"/x"}"#));
}

#[test]
fn a_mount_makes_git_check_only_size_and_mtime_there_and_keeps_it_once() {
    let dir = cmux_unix_socket::short_test_dir("pgit");
    let (state, home) = (dir.path().join("projections"), dir.path().join("home"));
    std::fs::create_dir_all(&state).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(home.join(".gitconfig"), "[user]\n\tname = t").unwrap();
    for at in ["/w/a", "/w/b", "/w/a"] {
        git_stat::keep(&state, &home, Path::new(at)).unwrap();
    }
    let global = std::fs::read_to_string(home.join(".gitconfig")).unwrap();
    assert!(global.starts_with("[user]\n\tname = t\n[include]"), "{global}");
    assert_eq!(global.matches("[include]").count(), 1);
    let mounts = std::fs::read_to_string(state.join(git_stat::MOUNTS)).unwrap();
    assert_eq!(mounts.matches("gitdir:/w/a/").count(), 1);
    assert_eq!(mounts.matches("gitdir:/w/b/").count(), 1);
    let stat = std::fs::read_to_string(state.join(git_stat::STAT)).unwrap();
    assert!(stat.contains("checkStat = minimal") && stat.contains("trustctime = false"));
}

#[test]
fn a_mounts_file_torn_by_a_power_cut_heals_and_git_reads_the_config_again() {
    // Kill-mid-move drill (#51760, off-dst rows 8-23): a power-off mid-append left
    // git-mounts.config torn, and every git command on the machine failed "bad config line".
    let dir = cmux_unix_socket::short_test_dir("pgtorn");
    let base = std::fs::canonicalize(dir.path()).unwrap();
    let (state, home, at) = (base.join("p"), base.join("h"), base.join("m"));
    for folder in [&state, &home, &at.join("repo")] {
        std::fs::create_dir_all(folder).unwrap();
    }
    git_stat::keep(&state, &home, &base.join("w")).unwrap();
    let mounts = state.join(git_stat::MOUNTS);
    let whole = std::fs::read_to_string(&mounts).unwrap();
    let torn = format!("{whole}[includeIf \"gitdir:{}/\0\0\0", at.display());
    std::fs::write(&mounts, &torn).unwrap();
    let git = |args: &[&str]| {
        std::process::Command::new("git")
            .env("HOME", &home)
            .env_remove("GIT_CONFIG_GLOBAL")
            .env_remove("XDG_CONFIG_HOME")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .arg("-C")
            .arg(at.join("repo"))
            .args(args)
            .output()
            .unwrap()
    };
    let has_git = std::process::Command::new("git").arg("--version").output().is_ok();
    if has_git {
        let broken = git(&["init", "-q"]);
        assert!(
            !broken.status.success(),
            "the torn file must break git, else this test proves nothing"
        );
    }
    // A daemon start heals it before any mount.
    assert!(git_stat::heal(&state).unwrap());
    assert_eq!(std::fs::read_to_string(&mounts).unwrap(), whole);
    assert!(!git_stat::heal(&state).unwrap(), "a whole file is left alone");
    // A mount over a torn file keeps the good sections and adds its own.
    std::fs::write(&mounts, &torn).unwrap();
    git_stat::keep(&state, &home, &at).unwrap();
    let text = std::fs::read_to_string(&mounts).unwrap();
    assert!(!text.contains('\0'), "{text:?}");
    assert_eq!(text.matches("[includeIf").count(), 2, "{text}");
    assert_eq!(text.matches(&format!("gitdir:{}/\"]", at.display())).count(), 1, "{text}");
    let leftovers: Vec<_> = std::fs::read_dir(&state)
        .unwrap()
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter(|name| name.ends_with(".new"))
        .collect();
    assert!(leftovers.is_empty(), "{leftovers:?}");
    if has_git {
        assert!(git(&["init", "-q"]).status.success());
        let stat = git(&["config", "core.checkStat"]);
        assert_eq!(String::from_utf8_lossy(&stat.stdout).trim(), "minimal");
    }
}

#[test]
fn git_takes_the_settings_in_a_mount_and_below_it_only() {
    if std::process::Command::new("git").arg("--version").output().is_err() {
        return;
    }
    let dir = cmux_unix_socket::short_test_dir("pgit");
    let base = std::fs::canonicalize(dir.path()).unwrap();
    let (state, home, at, other) = (base.join("p"), base.join("h"), base.join("m"), base.join("o"));
    for folder in [&state, &home, &at.join("repo"), &other] {
        std::fs::create_dir_all(folder).unwrap();
    }
    git_stat::keep(&state, &home, &at).unwrap();
    let check = |repo: &Path| {
        let git = |args: &[&str]| {
            std::process::Command::new("git")
                .env("HOME", &home)
                .env("GIT_CONFIG_GLOBAL", home.join(".gitconfig"))
                // A fleet job sets GIT_CONFIG_GLOBAL=/dev/null; git would skip `home`.
                .env_remove("GIT_CONFIG_GLOBAL")
                .env_remove("XDG_CONFIG_HOME")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .arg("-C")
                .arg(repo)
                .args(args)
                .output()
                .unwrap()
        };
        assert!(git(&["init", "-q"]).status.success());
        String::from_utf8_lossy(&git(&["config", "core.checkStat"]).stdout).trim().to_owned()
    };
    assert_eq!(check(&at.join("repo")), "minimal");
    assert_eq!(check(&other), "");
}

/// RFD 0007: the agent is told once that the Mac is away and which reads failed; the notice names
/// the folder, says the Mac is away, and lists the failed paths, at most a cap, with a count.
#[test]
fn the_away_notice_names_the_folder_the_mac_and_the_failed_reads() {
    use cmux_projection::away::Report;
    let at = Path::new("/home/cmux/work/chat");
    let report = Report {
        episode: 1,
        paths: vec!["README.md".into(), "src/main.rs".into()],
        failed: 2,
        back: false,
    };
    let (title, body) = away_notice(at, &report);
    assert_eq!(
        away_prompt(&title, &body),
        "[notice from cmux · WARN] The Mac is away: 2 reads in a projected folder failed\n\
         The Mac that projects /home/cmux/work/chat is asleep or offline. A read of a file not \
         fetched from it yet waits 5 s, then fails with EHOSTDOWN (\"Host is down\"); files \
         already read keep working. Nothing retries on its own: read these again once the Mac is \
         back.\n\
         Reads that failed (2):\n\
         - README.md\n\
         - src/main.rs"
    );
    let capped = Report { paths: vec!["a".into()], failed: 9, ..report };
    let (title, body) = away_notice(at, &capped);
    assert_eq!(title, "The Mac is away: 9 reads in a projected folder failed");
    assert!(body.ends_with("Reads that failed (9):\n- a\n- and 8 more"), "{body}");
    let back = Report { back: true, failed: 1, paths: vec!["a".into()], ..report };
    let (title, body) = away_notice(at, &back);
    assert_eq!(title, "The Mac was away: 1 read in a projected folder failed");
    assert!(body.contains("is back now"), "{body}");
}

#[test]
fn brought_back_and_release_are_projection_frames() {
    for op in [
        BROUGHT_BACK,
        RELEASE,
        DETACH,
        LAYER,
        FILES,
        DROP,
        PIN,
        UNPIN,
        PINS,
        WARM,
        UNSYNCED,
        SYNC_STATUS,
        HEAD_ONLY,
    ] {
        let line = json!({"id": 1, "cmd": op, "name": "a"}).to_string();
        assert_eq!(frame_command(&line), Some(op));
    }
    assert_eq!(frame_command(r#"{"id":1,"cmd":"projection.unknown_op","name":"a"}"#), None);
}

/// A projection's state folder as a mount leaves it: an upper layer with an edit, whiteouts, a
/// cache, and its record naming `at`.
fn projected_state(home: &Path, name: &str) -> (PathBuf, PathBuf) {
    let state = home.join("projections").join(name);
    let at = home.join("work").join(name);
    std::fs::create_dir_all(state.join("upper/src")).unwrap();
    std::fs::create_dir_all(state.join("cache")).unwrap();
    std::fs::create_dir_all(&at).unwrap();
    std::fs::write(state.join("upper/src/a.rs"), b"fn a() { /* edited */ }").unwrap();
    std::fs::write(state.join("whiteouts"), b"src/b.rs\0").unwrap();
    std::fs::write(state.join("cache/7"), vec![0; 4096]).unwrap();
    cmux_projection::state::update(&state, &at, |record| record.created_ms = 1).unwrap();
    (state, at)
}

fn control_line(name: &str, mark: Option<&str>, why: Option<&str>) -> WayBackLine {
    WayBackLine {
        name: name.into(),
        paths_bytes: 0,
        mark: mark.map(str::to_owned),
        why: why.map(str::to_owned),
        path: None,
        paths: Vec::new(),
        chat: None,
        reason: None,
        prune: false,
    }
}

/// A serve replacing a mount while detach drains an admitted write must remain attached.
#[cfg(target_os = "linux")]
#[test]
fn detach_draining_a_write_does_not_seal_a_replacement() {
    use cmux_projection::manifest::{Item, Kind, Manifest};
    use cmux_projection::{Fetch, FetchError};
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    struct HeldFetch {
        entered: mpsc::Sender<()>,
        resume: Mutex<mpsc::Receiver<()>>,
    }
    impl Fetch for HeldFetch {
        fn read(&self, _: u32, offset: u64, len: u32) -> Result<Vec<u8>, FetchError> {
            self.entered.send(()).map_err(|_| FetchError::Failed)?;
            self.resume
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .map_err(|_| FetchError::Failed)?;
            Ok(b"old".iter().copied().skip(offset as usize).take(len as usize).collect())
        }
        fn batch(&self, entries: &[u32]) -> Vec<Result<Vec<u8>, FetchError>> {
            entries.iter().map(|&entry| self.read(entry, 0, 3)).collect()
        }
    }
    let home = cmux_unix_socket::short_test_dir("proj");
    let name = "detach-replacement-test";
    let (state, at) = projected_state(home.path(), name);
    let manifest = Arc::new(
        Manifest::build(
            1,
            vec![Item {
                path: "file".into(),
                kind: Kind::File,
                mode: 0o644,
                size: 3,
                mtime_ns: 1,
                link: None,
            }],
        )
        .unwrap(),
    );
    let make = |dir: &Path, fetch: Arc<dyn Fetch>| {
        Arc::new(Projected {
            link: Arc::new(cmux_projection::link::Link::default()),
            digest: AtomicU64::new(0),
            read_only: false,
            at: at.clone(),
            mounted: Mutex::new(None),
            overlay: Arc::new(
                cmux_projection::overlay::Overlay::open(manifest.clone(), dir, fetch, (0, 0))
                    .unwrap(),
            ),
            ext: Mutex::new(None),
            barrier: Mutex::new(None),
            away: cmux_projection::away::Away::new(|_| {}),
        })
    };
    let (entered_tx, entered_rx) = mpsc::channel();
    let (resume_tx, resume_rx) = mpsc::channel();
    let old =
        make(&state, Arc::new(HeldFetch { entered: entered_tx, resume: Mutex::new(resume_rx) }));
    let replacement_state = home.path().join("replacement");
    std::fs::create_dir_all(replacement_state.join("upper")).unwrap();
    std::fs::write(replacement_state.join("upper/file"), b"new").unwrap();
    let replacement = make(&replacement_state, Arc::new(cmux_projection::link::Link::default()));
    projections().lock().unwrap().insert(name.into(), old.clone());
    let writing = old.clone();
    let write = std::thread::spawn(move || {
        writing.overlay.write(writing.overlay.lookup(1, "file").unwrap().ino, 0, b"kept")
    });
    entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let detaching_state = state.clone();
    let detaching =
        std::thread::spawn(move || detach(&control_line(name, None, None), &detaching_state));
    let deadline = Instant::now() + Duration::from_secs(10);
    while !old.overlay.is_sealed() && Instant::now() < deadline {
        std::thread::yield_now();
    }
    assert!(old.overlay.is_sealed(), "detach must reach its drain before replacement");
    projections().lock().unwrap().insert(name.into(), replacement.clone());
    resume_tx.send(()).unwrap();
    assert_eq!(write.join().unwrap(), Ok(4));
    assert_eq!(detaching.join().unwrap().unwrap_err().0, "projection.busy");
    let current = projections().lock().unwrap().remove(name).unwrap();
    assert!(Arc::ptr_eq(&current, &replacement));
    assert!(!replacement.overlay.is_sealed());
    assert!(cmux_projection::state::read(&state).unwrap().detached.is_none());
    assert_eq!(std::fs::read(state.join("upper/file")).unwrap(), b"kept");
    let ino = replacement.overlay.lookup(1, "file").unwrap().ino;
    assert_eq!(replacement.overlay.write(ino, 0, b"live"), Ok(4));
    assert_eq!(replacement.overlay.read(ino, 0, 4).unwrap(), b"live");
}

#[cfg(target_os = "linux")]
#[test]
fn detach_times_out_without_unmounting_or_losing_an_admitted_copy_up() {
    use cmux_projection::manifest::{Item, Kind, Manifest};
    use cmux_projection::{Fetch, FetchError};
    use std::sync::mpsc;
    use std::time::Duration;

    struct HeldFetch {
        entered: mpsc::Sender<()>,
        resume: Mutex<mpsc::Receiver<()>>,
    }
    impl Fetch for HeldFetch {
        fn read(&self, _: u32, offset: u64, len: u32) -> Result<Vec<u8>, FetchError> {
            self.entered.send(()).map_err(|_| FetchError::Failed)?;
            self.resume
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .map_err(|_| FetchError::Failed)?;
            Ok(b"old".iter().copied().skip(offset as usize).take(len as usize).collect())
        }
        fn batch(&self, entries: &[u32]) -> Vec<Result<Vec<u8>, FetchError>> {
            entries.iter().map(|&entry| self.read(entry, 0, 3)).collect()
        }
    }
    let home = cmux_unix_socket::short_test_dir("proj");
    let name = "detach-timeout-test";
    let (state, at) = projected_state(home.path(), name);
    std::fs::create_dir_all(&at).unwrap();
    let before = cmux_projection::state::read(&state).unwrap();
    let manifest = Arc::new(
        Manifest::build(
            1,
            vec![Item {
                path: "file".into(),
                kind: Kind::File,
                mode: 0o644,
                size: 3,
                mtime_ns: 1,
                link: None,
            }],
        )
        .unwrap(),
    );
    let (entered_tx, entered_rx) = mpsc::channel();
    let (resume_tx, resume_rx) = mpsc::channel();
    let projected = Arc::new(Projected {
        link: Arc::new(cmux_projection::link::Link::default()),
        digest: AtomicU64::new(0),
        read_only: false,
        at: at.clone(),
        mounted: Mutex::new(None),
        overlay: Arc::new(
            cmux_projection::overlay::Overlay::open(
                manifest,
                &state,
                Arc::new(HeldFetch { entered: entered_tx, resume: Mutex::new(resume_rx) }),
                (0, 0),
            )
            .unwrap(),
        ),
        ext: Mutex::new(None),
        barrier: Mutex::new(None),
        away: cmux_projection::away::Away::new(|_| {}),
    });
    projections().lock().unwrap().insert(name.into(), projected.clone());
    let ino = projected.overlay.lookup(1, "file").unwrap().ino;
    let writing = projected.clone();
    let writer = std::thread::spawn(move || writing.overlay.write(ino, 0, b"kept"));
    entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let detaching_state = state.clone();
    let (finished, finished_rx) = mpsc::channel();
    let detacher = std::thread::spawn(move || {
        finished
            .send(detach_with_timeout(
                &control_line(name, None, None),
                &detaching_state,
                Duration::from_millis(25),
            ))
            .unwrap();
    });
    let refusal = finished_rx.recv_timeout(Duration::from_secs(1)).unwrap().unwrap_err();
    detacher.join().unwrap();
    assert_eq!(refusal.0, "projection.busy");
    assert!(refusal.1.contains("retry detach"));
    assert!(Arc::ptr_eq(&projections().lock().unwrap()[name], &projected));
    assert_eq!(cmux_projection::state::read(&state).unwrap(), before);
    assert!(at.is_dir());
    assert!(projected.overlay.is_sealed());
    assert_eq!(projected.overlay.write(ino, 0, b"late"), Err(libc::EROFS));

    // Even a new serve must not reopen the shared upper layer while the old copy-up drains.
    // This check runs before FUSE setup, so a refusal cannot accidentally replace the mount.
    let line: ServeLine = serde_json::from_value(json!({
        "cmd": SERVE, "name": name, "at": at, "manifest_bytes": 1,
    }))
    .unwrap();
    let refused = mount(&line, Manifest::build(1, vec![]).unwrap(), &state, &at, 1)
        .err()
        .expect("a draining overlay must stay mounted until detach completes");
    assert_eq!(refused.0, "projection.busy");
    assert!(Arc::ptr_eq(&projections().lock().unwrap()[name], &projected));
    assert_eq!(cmux_projection::state::read(&state).unwrap(), before);

    resume_tx.send(()).unwrap();
    assert_eq!(writer.join().unwrap(), Ok(4));
    assert_eq!(std::fs::read(state.join("upper/file")).unwrap(), b"kept");
    let result =
        detach_with_timeout(&control_line(name, None, None), &state, Duration::ZERO).unwrap();
    assert_eq!(result["detached"], true);
    assert!(!projections().lock().unwrap().contains_key(name));
    assert!(cmux_projection::state::read(&state).unwrap().detached.is_some());
    assert_eq!(std::fs::read(state.join("upper/file")).unwrap(), b"kept");
}

#[cfg(target_os = "linux")]
#[test]
fn an_extend_finishing_after_detach_does_not_refresh_the_removed_or_replacement_mount() {
    use cmux_projection::manifest::{Item, Kind, Manifest};
    use std::time::{Duration, Instant};

    let item = |path: &str| Item {
        path: path.into(),
        kind: Kind::File,
        mode: 0o644,
        size: 4,
        mtime_ns: 1,
        link: None,
    };
    for replace in [false, true] {
        let home = cmux_unix_socket::short_test_dir("extlate");
        let name = home.path().file_name().unwrap().to_str().unwrap().to_owned();
        let at = home.path().join("mount");
        std::fs::create_dir(&at).unwrap();
        // attach resolves its real state path; use a unique name and remove only our folder.
        let state = state_of(&name).unwrap();
        std::fs::create_dir_all(state.parent().unwrap()).unwrap();
        std::fs::create_dir(&state).unwrap();
        std::fs::create_dir(state.join("upper")).unwrap();
        std::fs::write(state.join("upper/file"), b"kept").unwrap();
        cmux_projection::state::update(&state, &at, |record| record.attached_ms = 1).unwrap();
        let head = Arc::new(Manifest::build(1, vec![item("file")]).unwrap());
        let full = Manifest::build(1, vec![item("file"), item("tail")]).unwrap().encode().unwrap();
        let digest = fnv(&full);
        let make = |dir: &Path| {
            Arc::new(Projected {
                link: Arc::new(cmux_projection::link::Link::default()),
                digest: AtomicU64::new(0),
                read_only: false,
                at: at.clone(),
                mounted: Mutex::new(None),
                overlay: Arc::new(
                    cmux_projection::overlay::Overlay::open(
                        head.clone(),
                        dir,
                        Arc::new(cmux_projection::link::Link::default()),
                        (0, 0),
                    )
                    .unwrap(),
                ),
                ext: Mutex::new(None),
                barrier: Mutex::new(None),
                away: cmux_projection::away::Away::new(|_| {}),
            })
        };
        let old = make(&state);
        projections().lock().unwrap().insert(name.clone(), old.clone());
        // extend stores the digest after changing the lower manifest, then takes this mutex.
        // Holding it forces the race before attach can recheck the mount table.
        let held = old.ext.lock().unwrap();
        let first = json!({
            "id": 1, "cmd": SERVE, "name": name, "at": at,
            "manifest_bytes": full.len(), "extend": true,
        })
        .to_string();
        let roots = vec![home.path().to_path_buf()];
        let extending = std::thread::spawn(move || attach(&first, &mut full.as_slice(), &roots));
        let deadline = Instant::now() + Duration::from_secs(10);
        while old.digest.load(Ordering::Relaxed) != digest && Instant::now() < deadline {
            std::thread::yield_now();
        }
        assert_eq!(old.digest.load(Ordering::Relaxed), digest, "extend reached its handoff");
        assert!(old.overlay.lookup(1, "tail").is_ok(), "the old manifest was extended");
        detach(&control_line(&name, None, None), &state).unwrap();
        assert!(old.overlay.is_sealed());
        assert!(cmux_projection::state::read(&state).unwrap().detached.is_some());
        let replacement = replace.then(|| {
            std::fs::create_dir(&at).unwrap();
            let dir = home.path().join("replacement");
            std::fs::create_dir_all(dir.join("upper")).unwrap();
            std::fs::write(dir.join("upper/file"), b"live").unwrap();
            let replacement = make(&dir);
            projections().lock().unwrap().insert(name.clone(), replacement.clone());
            cmux_projection::state::update(&state, &at, |record| {
                record.detached = None;
                record.attached_ms = 2;
            })
            .unwrap();
            replacement
        });
        let record = cmux_projection::state::read(&state).unwrap();
        drop(held);
        let refused = extending.join().unwrap().err().expect("late extend must refuse");
        assert_eq!(refused.0, "projection.unknown");
        assert_eq!(cmux_projection::state::read(&state).unwrap(), record);
        assert_eq!(std::fs::read(state.join("upper/file")).unwrap(), b"kept");
        let current = projections().lock().unwrap().remove(&name);
        if let Some(replacement) = replacement {
            assert!(Arc::ptr_eq(&current.unwrap(), &replacement));
            assert!(!replacement.overlay.is_sealed());
            assert!(replacement.overlay.lookup(1, "tail").is_err());
            let ino = replacement.overlay.lookup(1, "file").unwrap().ino;
            assert_eq!(replacement.overlay.write(ino, 0, b"next"), Ok(4));
            assert_eq!(replacement.overlay.read(ino, 0, 4).unwrap(), b"next");
        } else {
            assert!(current.is_none());
            assert!(!at.exists());
        }
        std::fs::remove_dir_all(&state).unwrap();
    }
}

#[cfg(target_os = "linux")]
#[test]
fn a_detached_projection_rejects_redial() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let name = "p-late-redial";
    let (state, _) = projected_state(home.path(), name);
    detach(&control_line(name, None, None), &state).unwrap();
    // Attach checks this after reading either a stored or a full manifest, before mounting.
    let refused = allow_redial(&state, name).err().unwrap();
    assert_eq!(refused.0, "projection.detached");
}

#[cfg(target_os = "linux")]
#[test]
fn a_detach_while_preparing_a_manifest_prevents_the_redial_from_mounting() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let name = "p-detached-before-mount";
    let (state, at) = projected_state(home.path(), name);
    // Attach passed its first check before it fetched or decoded the manifest.
    allow_redial(&state, name).unwrap();
    detach(&control_line(name, None, None), &state).unwrap();
    // This fixture has no FUSE mount; remove its empty mount point ourselves.
    std::fs::remove_dir(&at).unwrap();
    for (redial, manifest_bytes) in [(true, 1), (false, 0)] {
        let line: ServeLine = serde_json::from_value(json!({
            "cmd": SERVE, "name": name, "at": at,
            "redial": redial, "manifest_bytes": manifest_bytes
        }))
        .unwrap();
        let manifest = cmux_projection::manifest::Manifest::build(1, vec![]).unwrap();
        let refused = mount(&line, manifest, &state, &at, 0).err().unwrap();
        assert_eq!(refused.0, "projection.detached");
        assert!(!at.exists(), "a rejected redial recreated the mount point");
        assert!(cmux_projection::state::read(&state).unwrap().detached.is_some());
    }
}

/// Leo, 2026-11-25: "we'll also presumably want to deal with various cases of like them maybe
/// adding/removing folders and files per chat?" A folder removed from its chat keeps its edits
/// for Bring Back, records which chat removed it, and is attached again when added back.
#[test]
fn a_detached_projection_keeps_its_edits_and_serving_it_again_clears_the_detach() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let (state, at) = projected_state(home.path(), "p-removed");
    let before = cmux_projection::state::mark(&state).unwrap();
    let line = WayBackLine { chat: Some("chat-1".into()), ..control_line("p-removed", None, None) };
    let answer = detach(&line, &state).unwrap();
    assert_eq!(answer["detached"], true, "{answer}");
    assert_eq!(answer["was_mounted"], false, "{answer}");
    assert_eq!(answer["mark"], before.as_str(), "detaching changed the edits: {answer}");
    assert_eq!(
        std::fs::read(state.join("upper/src/a.rs")).unwrap(),
        b"fn a() { /* edited */ }",
        "a removed folder's edit went"
    );
    let record = cmux_projection::state::read(&state).unwrap();
    let detached = record.detached.expect("not recorded detached");
    assert_eq!(detached.chat.as_deref(), Some("chat-1"));
    assert!(detached.ms > 0);
    // Detaching again is fine (the Mac retried); Bring Back still reads the layer by name.
    assert_eq!(detach(&line, &state).unwrap()["detached"], true);
    assert_eq!(allow_redial(&state, "p-removed").unwrap_err().0, "projection.detached");
    attached_in(&state, &at);
    assert!(allow_redial(&state, "p-removed").is_ok());
    assert!(cmux_projection::state::read(&state).unwrap().detached.is_none());

    let bad = WayBackLine { chat: Some("a\nb".into()), ..control_line("p-removed", None, None) };
    assert_eq!(detach(&bad, &state).unwrap_err().0, "projection.params_invalid");
    let gone = control_line("p-never", None, None);
    let missing = home.path().join("projections/p-never");
    assert_eq!(detach(&gone, &missing).unwrap_err().0, "projection.unknown");
}

#[test]
fn the_detach_notice_names_the_folder_and_says_its_edits_are_kept() {
    let (title, body) = detach_notice(Path::new("/home/u/work/extra/repo"));
    assert!(title.contains("/home/u/work/extra/repo") && title.contains("removed"), "{title}");
    assert!(
        body.contains("EROFS") && body.contains("kept") && body.contains("bring back"),
        "{body}"
    );
}

/// `projection.unsynced`: what Bring Back would carry and what stays on the machine, counted.
#[test]
fn unsynced_counts_the_changes_and_what_stays_on_the_machine() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let (state, _) = projected_state(home.path(), "p-count");
    std::fs::create_dir_all(state.join("upper/node_modules/x")).unwrap();
    std::fs::write(state.join("upper/node_modules/x/i.js"), b"1;").unwrap();
    std::fs::write(state.join("upper/node_modules/x/package.json"), b"{}").unwrap();
    assert_eq!(
        unsynced(&state, true).unwrap(),
        json!({"files": 1, "bytes": 23, "deleted": 1,
               "kept_on_machine": {"folders": 1, "files": 2, "bytes": 4,
                                   "paths": ["node_modules"]}})
    );
    // Unpruned (the caller's manifest holds `node_modules`): its edits count.
    assert_eq!(unsynced(&state, false).unwrap(), json!({"files": 3, "bytes": 27, "deleted": 1}));
}

/// RFD 0007: Bring Back's upper layer is "brought back at the mark it read
/// (`projection.brought_back`), and it is freed"; one written since stays whole.
#[test]
fn brought_back_at_its_mark_frees_the_state_and_an_edit_since_keeps_it() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let (state, at) = projected_state(home.path(), "p-back");
    let read = cmux_projection::state::mark(&state).unwrap();
    std::fs::write(state.join("upper/late.txt"), b"written after Bring Back read it").unwrap();
    let line = control_line("p-back", Some(&read), None);
    let refused = free(BROUGHT_BACK, &line, &state).unwrap_err();
    assert_eq!(refused.0, "projection.edited_since");
    assert!(state.join("upper/late.txt").exists(), "an edit made after Bring Back read went");
    assert!(cmux_projection::state::read(&state).unwrap().brought_back.is_none());

    let read = cmux_projection::state::mark(&state).unwrap();
    let line = control_line("p-back", Some(&read), None);
    let answer = free(BROUGHT_BACK, &line, &state).unwrap();
    assert!(!state.exists(), "a brought-back projection's state stayed: {answer}");
    assert!(answer["freed_bytes"].as_u64().unwrap() >= 4096, "{answer}");
    assert!(at.exists(), "Bring Back removed the chat's folder; the chat may go on there");
    let line = control_line("p-back", None, None);
    assert_eq!(free(BROUGHT_BACK, &line, &state).unwrap_err().0, "projection.params_invalid");
}

/// An archived or deleted chat's projection goes whole, its empty mount point with it.
#[test]
fn release_frees_the_state_and_its_empty_mount_point() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let (state, at) = projected_state(home.path(), "p-gone");
    let line = control_line("p-gone", None, Some("deleted"));
    let answer = free(RELEASE, &line, &state).unwrap();
    assert!(!state.exists() && !at.exists(), "a deleted chat's projection outlived it");
    assert!(answer["freed_bytes"].as_u64().unwrap() > 0);
    // Again, with nothing left: nothing to free, no error.
    assert_eq!(free(RELEASE, &line, &state).unwrap()["freed_bytes"], 0);
    let line = control_line("p-gone", None, Some("lost"));
    assert_eq!(free(RELEASE, &line, &state).unwrap_err().0, "projection.params_invalid");
}

#[test]
fn releasing_detached_state_leaves_its_former_mount_path_alone() {
    let home = cmux_unix_socket::short_test_dir("proj");
    let (state, at) = projected_state(home.path(), "p-detached-release");
    let line = control_line("p-detached-release", None, Some("deleted"));
    detach(&line, &state).unwrap();
    std::fs::create_dir_all(&at).unwrap();
    free(RELEASE, &line, &state).unwrap();
    assert!(!state.exists());
    assert!(at.is_dir());
}

fn pin_line(name: &str, path: Option<&str>) -> WayBackLine {
    WayBackLine { path: path.map(str::to_owned), ..control_line(name, None, None) }
}

#[test]
fn a_pin_of_a_projection_not_mounted_here_is_refused_as_unknown() {
    for cmd in [PIN, UNPIN, PINS] {
        let refused = pin_answer(cmd, &pin_line("never-mounted-pin", Some("src"))).unwrap_err();
        assert_eq!(refused.0, "projection.unknown", "{cmd}");
    }
}

#[test]
fn pin_refusals_name_the_path_and_their_code() {
    assert_eq!(pin_refusal(libc::ENOENT, "src", "not pinned").0, "projection.not_found");
    assert!(pin_refusal(libc::ENOENT, "src", "not pinned").1.contains("src: not pinned"));
    assert_eq!(pin_refusal(libc::ENOSPC, "", "x").0, "projection.no_space");
    assert!(pin_refusal(libc::ENOSPC, "", "x").1.starts_with("the whole folder"));
    assert_eq!(pin_refusal(libc::EINVAL, "../x", "x").0, "projection.params_invalid");
    assert_eq!(pin_refusal(libc::EIO, "a", "x").0, "projection.io");
}

/// `projection.pin`, `unpin` and `pins` against a projection in the table (no FUSE mount: the
/// overlay is what they read and change). Only folders and nothing to fetch, so no Mac is needed.
#[cfg(target_os = "linux")]
#[test]
fn pin_unpin_and_pins_answer_the_mounted_overlay_and_its_status() {
    use cmux_projection::manifest::{Item, Kind, Manifest};
    let home = cmux_unix_socket::short_test_dir("proj");
    let state = home.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    let dir = |path: &str| Item {
        path: path.into(),
        kind: Kind::Dir,
        mode: 0o755,
        size: 0,
        mtime_ns: 1,
        link: None,
    };
    let manifest = Manifest::build(1, vec![dir("docs"), dir("docs/empty")]).unwrap();
    let link = Arc::new(cmux_projection::link::Link::default());
    let fetch: Arc<dyn cmux_projection::Fetch> = link.clone();
    let overlay =
        cmux_projection::overlay::Overlay::open(Arc::new(manifest), &state, fetch, (0, 0))
            .unwrap()
            .with_pin_reserve(0);
    let name = "pin-answer-test";
    let projected = Arc::new(Projected {
        link,
        digest: AtomicU64::new(0),
        read_only: false,
        at: home.path().join("at"),
        mounted: Mutex::new(None),
        overlay: Arc::new(overlay),
        ext: Mutex::new(None),
        barrier: Mutex::new(None),
        away: cmux_projection::away::Away::new(|_| {}),
    });
    projections().lock().unwrap().insert(name.into(), projected.clone());

    let pinned = pin_answer(PIN, &pin_line(name, Some("docs"))).unwrap();
    assert_eq!(pinned["path"], "docs");
    assert_eq!((pinned["files"].as_u64(), pinned["away"].as_bool()), (Some(0), Some(false)));
    assert_eq!(pinned["pins"][0]["path"], "docs");
    assert_eq!(pinned["pins"][0]["complete"], true);
    assert_eq!(pinned["pinned_bytes"], 0);

    let listed = pin_answer(PINS, &pin_line(name, None)).unwrap();
    assert_eq!(listed["pins"].as_array().map(Vec::len), Some(1));
    // A mount's answer carries the same status.
    let data = with_pins(json!({"at": "/x"}), &projected);
    assert_eq!(data["pins"], listed["pins"]);
    assert_eq!(data["at"], "/x");

    assert_eq!(
        pin_answer(PIN, &pin_line(name, Some("nope"))).unwrap_err().0,
        "projection.not_found"
    );
    assert_eq!(pin_answer(PIN, &pin_line(name, None)).unwrap_err().0, "projection.params_invalid");
    let unpinned = pin_answer(UNPIN, &pin_line(name, Some("docs"))).unwrap();
    assert_eq!(unpinned["unpinned"], true);
    assert_eq!(unpinned["pins"].as_array().map(Vec::len), Some(0));
    let again = pin_answer(UNPIN, &pin_line(name, Some("docs"))).unwrap_err();
    assert_eq!(again.0, "projection.not_found");
    projections().lock().unwrap().remove(name);
}

/// `projection.sync_status` against a projection in the table: one file the Mac has not sent
/// yet, so nothing is held; a path asked for joins the working set; a projection not mounted here
/// is refused as unknown.
#[cfg(target_os = "linux")]
#[test]
fn sync_status_answers_the_contract_for_the_mounted_overlay() {
    use cmux_projection::manifest::{Item, Kind, Manifest};
    let home = cmux_unix_socket::short_test_dir("proj");
    let state = home.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    let item = |path: &str, kind: Kind, size: u64| Item {
        path: path.into(),
        kind,
        mode: 0o755,
        size,
        mtime_ns: 1,
        link: None,
    };
    let manifest = Manifest::build(
        1,
        vec![
            item("docs", Kind::Dir, 0),
            item("docs/a.md", Kind::File, 3),
            item("target", Kind::Dir, 0),
            item("target/big", Kind::File, 50),
        ],
    )
    .unwrap();
    let link = Arc::new(cmux_projection::link::Link::default());
    let fetch: Arc<dyn cmux_projection::Fetch> = link.clone();
    let overlay =
        cmux_projection::overlay::Overlay::open(Arc::new(manifest), &state, fetch, (0, 0)).unwrap();
    let name = "sync-status-test";
    let projected = Arc::new(Projected {
        link,
        digest: AtomicU64::new(0),
        read_only: false,
        at: home.path().join("at"),
        mounted: Mutex::new(None),
        overlay: Arc::new(overlay),
        ext: Mutex::new(None),
        barrier: Mutex::new(None),
        away: cmux_projection::away::Away::new(|_| {}),
    });
    projections().lock().unwrap().insert(name.into(), projected);

    let status = sync_status::answer(&pin_line(name, None)).unwrap();
    assert_eq!(status["schema"], "cmux.sync-status.v1");
    assert_eq!(status["state"], "syncing");
    assert_eq!(status["working_set"]["files"], 0);
    assert_eq!(
        (status["full"]["files"].as_u64(), status["full"]["bytes"].as_u64()),
        (Some(1), Some(3))
    );
    assert_eq!(status["full"]["held_bytes"], 0);
    assert_eq!(status["full"]["done"], false);
    assert_eq!(status["rebuildable_bytes"], 50);
    assert_eq!(status["trees"][0]["name"], name);
    assert_eq!(status["trees"][0]["at"], home.path().join("at").display().to_string());

    let line = WayBackLine { paths: vec!["docs".into()], ..pin_line(name, None) };
    let status = sync_status::answer(&line).unwrap();
    assert_eq!(
        (status["working_set"]["files"].as_u64(), status["working_set"]["held_files"].as_u64()),
        (Some(1), Some(0))
    );
    assert_eq!(status["state"], "syncing");
    projections().lock().unwrap().remove(name);
    assert_eq!(sync_status::answer(&pin_line(name, None)).unwrap_err().0, "projection.unknown");
}

/// A head dial leaves the folder's sync barrier at HeadReady, an extend makes it Ready, a
/// non-superset extend is refused and leaves the barrier and the mount alone, and a dial without
/// `head` takes no barrier.
#[cfg(target_os = "linux")]
#[test]
fn a_head_dial_holds_the_barrier_at_head_ready_until_the_extend() {
    use cmux_git::sync_barrier::{Probe, probe};
    use cmux_projection::manifest::{Item, Kind, Manifest};

    if !Path::new("/dev/fuse").exists()
        || std::process::Command::new("fusermount3").arg("-V").output().is_err()
    {
        eprintln!("skipping: no FUSE here");
        return;
    }
    let item = |path: &str| Item {
        path: path.into(),
        kind: Kind::File,
        mode: 0o644,
        size: 3,
        mtime_ns: 1,
        link: None,
    };
    let home = cmux_unix_socket::short_test_dir("projx");
    let roots = vec![std::fs::canonicalize(home.path()).unwrap()];
    let at = roots[0].join("work").join("chat");
    let head = Manifest::build(1, vec![item("README.md")]).unwrap().encode().unwrap();
    let full =
        Manifest::build(1, vec![item("README.md"), item("tail/x.txt")]).unwrap().encode().unwrap();
    let wrong = Manifest::build(1, vec![item("other.txt")]).unwrap().encode().unwrap();

    // One dial: send `first` and the manifest, read the answer, and keep the stream open.
    let dial = |extra: Value, manifest: Vec<u8>| {
        let (machine, mac) = UnixStream::pair().unwrap();
        let mut line = json!({
            "id": 1,
            "cmd": SERVE,
            "name": "test-extend",
            "at": at,
            "manifest_bytes": manifest.len(),
        });
        for (key, value) in extra.as_object().unwrap() {
            line[key] = value.clone();
        }
        let first = line.to_string();
        let roots = roots.clone();
        let served = std::thread::spawn(move || serve(&machine, &first, manifest, &roots));
        let mut answer = String::new();
        let mut reader = std::io::BufReader::new(mac.try_clone().unwrap());
        std::io::BufRead::read_line(&mut reader, &mut answer).unwrap();
        (serde_json::from_str::<Value>(&answer).unwrap(), mac, served)
    };

    let (answer, head_mac, head_served) = dial(json!({"head": true}), head);
    if answer["error_code"] == "projection.mount_failed" {
        eprintln!("skipping: FUSE refused the mount here: {}", answer["error"]);
        return;
    }
    assert_eq!(answer["ok"], true, "{answer}");
    assert!(matches!(probe(&at).unwrap(), Probe::HeadReady));
    assert!(!at.join("tail").exists());

    let (answer, wrong_mac, wrong_served) = dial(json!({"extend": true}), wrong);
    assert_eq!(answer["error_code"], "projection.extend_not_superset", "{answer}");
    assert!(matches!(probe(&at).unwrap(), Probe::HeadReady));
    assert!(at.join("README.md").exists());
    wrong_mac.shutdown(std::net::Shutdown::Both).unwrap();
    wrong_served.join().unwrap();

    let (answer, full_mac, full_served) = dial(json!({"extend": true}), full);
    assert_eq!(answer["ok"], true, "{answer}");
    assert_eq!(answer["data"]["extended"], true);
    assert!(matches!(probe(&at).unwrap(), Probe::Ready(_)));
    assert!(at.join("tail/x.txt").exists());

    for (mac, served) in [(head_mac, head_served), (full_mac, full_served)] {
        mac.shutdown(std::net::Shutdown::Both).unwrap();
        served.join().unwrap();
    }
    let projected = projections().lock().unwrap().remove("test-extend").unwrap();
    if let Some(mounted) = projected.mounted.lock().unwrap().take() {
        mounted.unmount();
    }
    let state =
        crate::platform::workspace_state_dir().unwrap().join("projections").join("test-extend");
    let _ = std::fs::remove_dir_all(&state);
}

/// The machine paused (or its daemon restarted) after a head dial and before its extend: the
/// head's barrier died with that process and its marker said `0`. The Mac, finding no mount to
/// extend, sends the whole manifest (`project_head.rs` `extend`); that mount opens the folder.
/// Before, the new process held no barrier to complete, and every later turn of the chat was
/// refused "repository sync did not complete".
#[cfg(target_os = "linux")]
#[test]
fn a_whole_remount_after_the_head_daemon_ended_opens_the_barrier() {
    use cmux_git::sync_barrier::{Probe, probe};
    use cmux_projection::manifest::{Item, Kind, Manifest};

    if !Path::new("/dev/fuse").exists()
        || std::process::Command::new("fusermount3").arg("-V").output().is_err()
    {
        eprintln!("skipping: no FUSE here");
        return;
    }
    let item = |path: &str| Item {
        path: path.into(),
        kind: Kind::File,
        mode: 0o644,
        size: 3,
        mtime_ns: 1,
        link: None,
    };
    let name = "test-head-restart";
    let home = cmux_unix_socket::short_test_dir("projr");
    let roots = vec![std::fs::canonicalize(home.path()).unwrap()];
    let at = roots[0].join("work").join("chat");
    let head = Manifest::build(1, vec![item("README.md")]).unwrap().encode().unwrap();
    let full =
        Manifest::build(1, vec![item("README.md"), item("tail/x.txt")]).unwrap().encode().unwrap();
    let dial = |extra: Value, manifest: Vec<u8>| {
        let (machine, mac) = UnixStream::pair().unwrap();
        let mut line = json!({"id": 1, "cmd": SERVE, "name": name, "at": at,
                              "manifest_bytes": manifest.len()});
        for (key, value) in extra.as_object().unwrap() {
            line[key] = value.clone();
        }
        let first = line.to_string();
        let roots = roots.clone();
        let served = std::thread::spawn(move || serve(&machine, &first, manifest, &roots));
        let mut answer = String::new();
        let mut reader = std::io::BufReader::new(mac.try_clone().unwrap());
        std::io::BufRead::read_line(&mut reader, &mut answer).unwrap();
        (serde_json::from_str::<Value>(&answer).unwrap(), mac, served)
    };

    let (answer, head_mac, head_served) = dial(json!({"head": true}), head);
    if answer["error_code"] == "projection.mount_failed" {
        eprintln!("skipping: FUSE refused the mount here: {}", answer["error"]);
        return;
    }
    assert_eq!(answer["ok"], true, "{answer}");
    assert!(matches!(probe(&at).unwrap(), Probe::HeadReady));
    head_mac.shutdown(std::net::Shutdown::Both).unwrap();
    head_served.join().unwrap();

    // The daemon ends: its table, its barrier (never completed) and its FUSE server go.
    let ended = projections().lock().unwrap().remove(name).unwrap();
    drop(ended.barrier.lock().unwrap().take());
    if let Some(mounted) = ended.mounted.lock().unwrap().take() {
        mounted.unmount();
    }
    drop(ended);
    assert!(matches!(probe(&at).unwrap(), Probe::Incomplete));
    // A turn meanwhile waits for the Mac to mount it again, not refused as a failed copy
    // (acpmux `repo_sync.rs`).
    assert!(cmux_git::sync_barrier::ended_projection(&at));

    // The Mac's extend finds no mount and sends the whole folder.
    let (answer, full_mac, full_served) = dial(json!({}), full);
    assert_eq!(answer["ok"], true, "{answer}");
    assert!(matches!(probe(&at).unwrap(), Probe::Ready(_)));
    assert!(!cmux_git::sync_barrier::ended_projection(&at));
    assert!(at.join("tail/x.txt").exists());

    full_mac.shutdown(std::net::Shutdown::Both).unwrap();
    full_served.join().unwrap();
    let projected = projections().lock().unwrap().remove(name).unwrap();
    if let Some(mounted) = projected.mounted.lock().unwrap().take() {
        mounted.unmount();
    }
    let state = crate::platform::workspace_state_dir().unwrap().join("projections").join(name);
    let _ = std::fs::remove_dir_all(&state);
}

#[cfg(target_os = "linux")]
#[test]
fn a_swap_link_out_of_the_served_home_keeps_the_projected_git() {
    let home = Path::new("/h/me");
    let at = Path::new("/h/me/work/chats/c/app");
    // The default state folder is under HOME: fs-v1 follows the link.
    assert!(swap_link_served(
        at,
        Path::new("/h/me/.local/state/cmux-tui/projections/c"),
        Some(home)
    ));
    // A state folder outside HOME: fs-v1 would refuse `.git/cmux-sync.json`, so no swap.
    assert!(!swap_link_served(at, Path::new("/var/state/projections/c"), Some(home)));
    // A folder fs-v1 does not serve, or no HOME: nothing to refuse.
    assert!(swap_link_served(Path::new("/srv/app"), Path::new("/var/state/p"), Some(home)));
    assert!(swap_link_served(at, Path::new("/var/state/p"), None));
}

#[test]
fn the_bulk_copy_runs_unless_turned_off_and_its_log_line_says_why_it_ended() {
    use std::ffi::OsStr;
    assert!(bulk_copy_enabled(None));
    assert!(bulk_copy_enabled(Some(OsStr::new("1"))));
    for off in ["0", "false", "OFF"] {
        assert!(!bulk_copy_enabled(Some(OsStr::new(off))), "{off}");
    }
    let took = std::time::Duration::from_millis(1200);
    let mut report = cmux_projection::overlay::bulk::BulkReport {
        files: 3,
        bytes: 4096,
        requests: 2,
        complete: true,
        ..Default::default()
    };
    assert_eq!(
        bulk_copy_line(&report, took),
        "complete; 3 files, 4096 bytes in 2 requests, 1200 ms"
    );
    report.complete = false;
    report.full = true;
    assert!(bulk_copy_line(&report, took).starts_with("stopped: the rest does not fit"));
    report.capped = true;
    assert!(bulk_copy_line(&report, took).starts_with("stopped: the copy's share of the disk"));
    report.capped = false;
    report.full = false;
    report.away = true;
    assert!(bulk_copy_line(&report, took).starts_with("stopped: the Mac went away"));
}

/// RFD 0211: a Mac asks for a read-only projection with `"read_only": true`; a Mac that says
/// nothing mounts with an upper layer, as before.
#[test]
fn a_serve_line_asks_for_read_only_and_defaults_to_writable() {
    let asked: ServeLine = serde_json::from_value(json!({
        "cmd": SERVE, "name": "n", "at": "/w", "read_only": true,
    }))
    .unwrap();
    assert!(asked.read_only);
    let plain: ServeLine =
        serde_json::from_value(json!({"cmd": SERVE, "name": "n", "at": "/w"})).unwrap();
    assert!(!plain.read_only);
}

#[test]
fn a_head_only_of_a_projection_not_mounted_here_is_refused_as_unknown() {
    let line: WayBackLine =
        serde_json::from_value(json!({"name": "no-such-head", "reason": "r"})).unwrap();
    assert_eq!(head_only(&line).unwrap_err().0, "projection.unknown");
    // A line from a Mac that names no reason still parses (`#[serde(default)]`).
    let line: WayBackLine = serde_json::from_value(json!({"name": "a"})).unwrap();
    assert_eq!(line.reason, None);
}

#[test]
fn the_head_only_notice_names_the_folder_the_reason_and_how_to_get_a_file() {
    let (title, body) = head_only_notice(Path::new("/w/chat/hq"), "the listing is too large");
    assert!(title.contains("top of a projected folder"), "{title}");
    assert!(body.contains("/w/chat/hq (the listing is too large)"), "{body}");
    assert!(body.contains("not missing"), "{body}");
    assert!(body.contains("cmux link access request PATH"), "{body}");
}

/// A head mount whose whole folder never comes ends at its head instead of holding the folder's
/// sync barrier for good: by the Mac's [`HEAD_ONLY`], or on its own once no Mac dial comes back
/// for its grace. The folder then reads ready with the reason as its note, and an extend that
/// comes after still mounts the whole folder and takes the note away.
#[cfg(target_os = "linux")]
#[test]
fn a_head_whose_whole_folder_never_comes_ends_at_its_head() {
    use cmux_git::sync_barrier::{Probe, partial, probe};
    use cmux_projection::manifest::{Item, Kind, Manifest};

    if !Path::new("/dev/fuse").exists()
        || std::process::Command::new("fusermount3").arg("-V").output().is_err()
    {
        eprintln!("skipping: no FUSE here");
        return;
    }
    let item = |path: &str| Item {
        path: path.into(),
        kind: Kind::File,
        mode: 0o644,
        size: 3,
        mtime_ns: 1,
        link: None,
    };
    let home = cmux_unix_socket::short_test_dir("projh");
    let roots = vec![std::fs::canonicalize(home.path()).unwrap()];
    let head = Manifest::build(1, vec![item("README.md")]).unwrap().encode().unwrap();
    let full =
        Manifest::build(1, vec![item("README.md"), item("tail/x.txt")]).unwrap().encode().unwrap();
    let dial = |name: &str, at: &Path, extra: Value, body: Vec<u8>| {
        let (machine, mac) = UnixStream::pair().unwrap();
        let mut line = json!({"id": 1, "name": name, "at": at});
        if extra.get("cmd").is_none() {
            line["cmd"] = json!(SERVE);
            line["manifest_bytes"] = json!(body.len());
        }
        for (key, value) in extra.as_object().unwrap() {
            line[key] = value.clone();
        }
        let first = line.to_string();
        let roots = roots.clone();
        let served = std::thread::spawn(move || serve(&machine, &first, body, &roots));
        let mut answer = String::new();
        let mut reader = std::io::BufReader::new(mac.try_clone().unwrap());
        std::io::BufRead::read_line(&mut reader, &mut answer).unwrap();
        (serde_json::from_str::<Value>(&answer).unwrap(), mac, served)
    };
    let close = |mac: UnixStream, served: std::thread::JoinHandle<()>| {
        mac.shutdown(std::net::Shutdown::Both).unwrap();
        served.join().unwrap();
    };
    let clean = |name: &str| {
        if let Some(projected) = projections().lock().unwrap().remove(name)
            && let Some(mounted) = projected.mounted.lock().unwrap().take()
        {
            mounted.unmount();
        }
        let state = crate::platform::workspace_state_dir().unwrap().join("projections").join(name);
        let _ = std::fs::remove_dir_all(&state);
    };

    // The Mac's listing failed: it says so, and the folder goes on with its head.
    let name = "test-head-only";
    let at = roots[0].join("work").join("said");
    let (answer, head_mac, head_served) = dial(name, &at, json!({"head": true}), head.clone());
    if answer["error_code"] == "projection.mount_failed" {
        eprintln!("skipping: FUSE refused the mount here: {}", answer["error"]);
        return;
    }
    assert_eq!(answer["ok"], true, "{answer}");
    assert!(matches!(probe(&at).unwrap(), Probe::HeadReady));
    let reason = "the folder's listing is more than a Cloud machine takes";
    let (answer, mac, served) =
        dial(name, &at, json!({"cmd": HEAD_ONLY, "reason": reason}), Vec::new());
    assert_eq!(answer["ok"], true, "{answer}");
    assert_eq!(answer["data"]["ended"], true, "{answer}");
    close(mac, served);
    assert!(matches!(probe(&at).unwrap(), Probe::Ready(_)));
    assert_eq!(partial(&at).as_deref(), Some(reason));
    assert!(at.join("README.md").exists());
    // A second one finds no head held.
    let (answer, mac, served) =
        dial(name, &at, json!({"cmd": HEAD_ONLY, "reason": reason}), Vec::new());
    assert_eq!(answer["data"]["ended"], false, "{answer}");
    close(mac, served);
    // The whole folder after all: mounted, and the note goes.
    let (answer, full_mac, full_served) = dial(name, &at, json!({"extend": true}), full);
    assert_eq!(answer["ok"], true, "{answer}");
    assert!(matches!(probe(&at).unwrap(), Probe::Ready(_)));
    assert_eq!(partial(&at), None);
    assert!(at.join("tail/x.txt").exists());
    close(head_mac, head_served);
    close(full_mac, full_served);
    clean(name);

    // The Mac went away before its extend: once no dial is back for the grace, the head ends.
    let name = "test-head-alone";
    let at = roots[0].join("work").join("alone");
    *HEAD_ALONE_GRACE_FOR.lock().unwrap() =
        Some((name.to_owned(), std::time::Duration::from_millis(200)));
    let (answer, head_mac, head_served) = dial(name, &at, json!({"head": true}), head);
    assert_eq!(answer["ok"], true, "{answer}");
    // Attached: no grace runs out while the dial is up.
    std::thread::sleep(std::time::Duration::from_millis(600));
    assert!(matches!(probe(&at).unwrap(), Probe::HeadReady));
    close(head_mac, head_served);
    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !matches!(probe(&at).unwrap(), Probe::Ready(_)) {
        assert!(std::time::Instant::now() < until, "the head never ended");
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    assert_eq!(
        partial(&at).as_deref(),
        Some("the Mac went away before it sent the whole folder's listing")
    );
    *HEAD_ALONE_GRACE_FOR.lock().unwrap() = None;
    clean(name);
}
