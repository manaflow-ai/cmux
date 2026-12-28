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
    let state = cmux_tui_platform::platform::workspace_state_dir()
        .unwrap()
        .join("projections")
        .join("test-chat");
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
