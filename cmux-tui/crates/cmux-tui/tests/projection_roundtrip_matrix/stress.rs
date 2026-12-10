//! Projected folders under the shapes people actually start chats in (ask c-1fa7935ea6; Leo,
//! 2026-12-01: "we have done a lot of work with projectionfs so this is the chance to stress test
//! it even harder", after asking whether chats of different agents differ when they move back and
//! forth, whether GitHub and non-GitHub folders differ, big folders, folders with
//! several `.git` or worktrees, pasted attachments, and how abuse is kept out).
//!
//! Each case is one of those shapes, there and back through the same start and Bring Back as the
//! rest of the matrix, and asserts what the person sees on the Mac afterwards. The big folder
//! prints its numbers as one `stress-numbers:` line.

use std::os::unix::fs::MetadataExt as _;

use super::*;

/// A linked worktree of a repository that lives beside the folder (`git worktree add`): the
/// folder's `.git` is a file naming a git dir outside it, by the Mac's absolute path.
fn worktree_of_a_repository_beside(side: &Side, at: &Path) {
    let main = at.parent().unwrap().join("main-repo");
    fs::create_dir_all(&main).unwrap();
    repo(side, &main);
    fs::remove_dir(at).unwrap();
    side.git(&main, &["worktree", "add", "-q", "-b", "feature", at.to_str().unwrap()]);
}

/// A worktree started from a folder whose `.git` is a file: the agent's edit comes back, and
/// git on the Mac reads it as the worktree's change, its branch untouched.
#[test]
fn a_linked_worktree_comes_back_on_its_branch() {
    let t = trip_or_skip!("worktree", worktree_of_a_repository_beside);
    assert!(t.mac(".git").is_file(), "the Mac's folder is a linked worktree");
    write(&t.at("src/a.txt"), "alpha, edited in the worktree on the machine\n");
    write(&t.at("src/new.txt"), "new in the worktree\n");
    let answer = t.brought_back();
    assert_eq!(
        read(&t.mac("src/a.txt")),
        "alpha, edited in the worktree on the machine\n",
        "{answer}"
    );
    assert_eq!(read(&t.mac("src/new.txt")), "new in the worktree\n", "{answer}");
    assert!(t.mac(".git").is_file(), "Bring Back kept the worktree's .git file: {answer}");
    assert_eq!(t.mac_status(), " M src/a.txt\n?? src/new.txt\n", "{answer}");
    assert_eq!(t.mac.git(&t.local, &["branch", "--show-current"]).trim(), "feature");
    // The main checkout beside it is untouched.
    let main = t.local.parent().unwrap().join("main-repo");
    assert_eq!(read(&main.join("src/a.txt")), "alpha\n");
    assert_eq!(t.mac.status(&main), "");
}

/// The agent runs git in a linked worktree on the machine: `git status` answers there (its git dir
/// is the Mac's, outside the folder), and reads what the Mac reads after Bring Back.
#[test]
fn git_status_runs_in_a_linked_worktree_on_the_machine() {
    let t = trip_or_skip!("worktree-status", worktree_of_a_repository_beside);
    write(&t.at("src/b.txt"), "bravo, edited in the worktree on the machine\n");
    let on_machine = t.machine_status();
    assert_eq!(on_machine, " M src/b.txt\n");
    t.brought_back();
    assert_eq!(t.mac_status(), on_machine);
}

/// A repository and its own linked worktree, both inside the folder (`main` and `main-wt`), and a
/// nested repository inside `main` that is not a submodule: three `.git`, two of them files.
fn repositories_with_a_worktree_inside(side: &Side, at: &Path) {
    let main = at.join("main");
    fs::create_dir_all(&main).unwrap();
    repo(side, &main);
    side.git(&main, &["worktree", "add", "-q", "-b", "wt", at.join("main-wt").to_str().unwrap()]);
    let nested = main.join("vendor/lib");
    fs::create_dir_all(&nested).unwrap();
    side.git(&nested, &["init", "-q"]);
    write(&nested.join("lib.txt"), "lib\n");
    side.git(&nested, &["add", "-A"]);
    side.git(&nested, &["commit", "-qm", "lib"]);
    write(&at.join("notes.md"), "notes\n");
}

#[test]
fn a_repository_its_worktree_and_a_nested_repository_come_back_together() {
    let t = trip_or_skip!("many-git", repositories_with_a_worktree_inside);
    write(&t.at("main/src/a.txt"), "alpha of main, edited on the machine\n");
    write(&t.at("main-wt/src/b.txt"), "bravo of the worktree, edited on the machine\n");
    write(&t.at("main/vendor/lib/lib.txt"), "lib, edited on the machine\n");
    write(&t.at("notes.md"), "notes, edited on the machine\n");
    let answer = t.brought_back();
    assert_eq!(
        read(&t.mac("main/src/a.txt")),
        "alpha of main, edited on the machine\n",
        "{answer}"
    );
    assert_eq!(
        read(&t.mac("main-wt/src/b.txt")),
        "bravo of the worktree, edited on the machine\n",
        "{answer}"
    );
    assert_eq!(read(&t.mac("main/vendor/lib/lib.txt")), "lib, edited on the machine\n", "{answer}");
    assert_eq!(read(&t.mac("notes.md")), "notes, edited on the machine\n", "{answer}");
    assert!(t.mac("main-wt/.git").is_file(), "{answer}");
    assert_eq!(t.mac.status(&t.mac("main-wt")), " M src/b.txt\n", "{answer}");
    assert_eq!(t.mac.status(&t.mac("main/vendor/lib")), " M lib.txt\n", "{answer}");
    // Nothing new: nothing moves.
    let again = t.brought_back();
    assert_eq!(again["written"], 0, "{again}");
    assert_eq!(again["deleted"], 0, "{again}");
}

/// The files each agent keeps in a project: Claude Code, Codex and the other agents cmux runs. A chat
/// moved between machines must find them, and what the agent changed there must come home.
const AGENT_FILES: [(&str, &str); 10] = [
    ("CLAUDE.md", "# claude\n"),
    (".claude/settings.json", "{\"permissions\":{}}\n"),
    (".claude/commands/ship.md", "ship it\n"),
    (".mcp.json", "{\"mcpServers\":{}}\n"),
    ("AGENTS.md", "# agents\n"),
    (".codex/config.toml", "model = \"x\"\n"),
    ("GEMINI.md", "# gemini\n"),
    (".gemini/settings.json", "{}\n"),
    ("opencode.json", "{}\n"),
    (".opencode/agent/review.md", "review\n"),
];

fn repo_with_agent_files(side: &Side, at: &Path) {
    side.git(at, &["init", "-q"]);
    plain(side, at);
    for (path, text) in AGENT_FILES {
        write(&at.join(path), text);
    }
    side.git(at, &["add", "-A"]);
    side.git(at, &["commit", "-qm", "agents"]);
}

/// Every agent's project files read on the machine as the Mac has them, and each agent's edits
/// and new files there come back the same way: no agent's folder is treated apart.
#[test]
fn each_agents_project_files_read_there_and_come_back() {
    let t = trip_or_skip!("agent-files", repo_with_agent_files);
    for (path, text) in AGENT_FILES {
        assert_eq!(read(&t.at(path)), text, "{path} on the machine");
    }
    for (path, _) in AGENT_FILES {
        write(&t.at(path), &format!("{path}, edited on the machine\n"));
    }
    let made = [
        ".claude/agents/new.md",
        ".codex/prompts/new.md",
        ".gemini/commands/new.toml",
        ".opencode/command/new.md",
    ];
    for path in made {
        write(&t.at(path), "made on the machine\n");
    }
    let answer = t.brought_back();
    for (path, _) in AGENT_FILES {
        assert_eq!(read(&t.mac(path)), format!("{path}, edited on the machine\n"), "{answer}");
    }
    for path in made {
        assert_eq!(read(&t.mac(path)), "made on the machine\n", "{path}: {answer}");
    }
    t.statuses_agree();
}

/// The same repository with its `origin` on GitHub, on another host, and with no remote at all:
/// a commit on the machine comes back the same way for each.
#[test]
fn a_commit_comes_back_whatever_the_repository_remote_is() {
    for (case, remote) in [
        ("remote-github", Some("https://github.com/example/app.git")),
        ("remote-other", Some("ssh://git@git.example.invalid:2222/team/app.git")),
        ("remote-none", None),
    ] {
        let t = match trip(case, |side, at| {
            repo(side, at);
            if let Some(url) = remote {
                side.git(at, &["remote", "add", "origin", url]);
            }
        }) {
            Ok(t) => t,
            Err(why) => {
                eprintln!("skipping: {why}");
                return;
            }
        };
        write(&t.at("src/a.txt"), "alpha, committed on the machine\n");
        t.machine.side.git(&t.folder, &["commit", "-qam", "machine"]);
        let head = t.machine.side.git(&t.folder, &["rev-parse", "HEAD"]);
        let answer = t.brought_back();
        assert_eq!(t.mac.git(&t.local, &["rev-parse", "HEAD"]), head, "{case}: {answer}");
        assert_eq!(t.mac_status(), "", "{case}: {answer}");
        assert_eq!(read(&t.mac("src/a.txt")), "alpha, committed on the machine\n", "{case}");
    }
}

/// Bytes no text has: every value, NULs and a PNG header among them.
fn attachment_bytes(len: usize, seed: u8) -> Vec<u8> {
    let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
    let mut x = u32::from(seed) | 1;
    while bytes.len() < len {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        bytes.push((x >> 3) as u8);
    }
    bytes
}

/// A pasted screenshot as macOS names it (a narrow no-break space before `PM`).
const SCREENSHOT: &str = "attachments/Screenshot 2026-12-01 at 12.04.13\u{202f}PM.png";

/// An attachment pasted on the Mac after the chat started reads whole on the machine, and one the
/// agent made there (a report, an image) comes back byte for byte under its own name.
#[test]
fn attachments_pasted_on_the_mac_read_there_and_ones_made_there_come_back() {
    let t = trip_or_skip!("attachments", repo);
    let pasted = attachment_bytes(3 << 20, 7);
    fs::create_dir_all(t.mac("attachments")).unwrap();
    fs::write(t.mac(SCREENSHOT), &pasted).unwrap();
    // The machine finds it within the mount's wait for the Mac's listing.
    let deadline = Instant::now() + Duration::from_secs(30);
    let got = loop {
        match fs::read(t.at(SCREENSHOT)) {
            Ok(bytes) if bytes.len() == pasted.len() => break bytes,
            _ if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(100)),
            other => panic!("the pasted attachment never read whole on the machine: {other:?}"),
        }
    };
    assert!(got == pasted, "the pasted attachment read torn on the machine");

    let report = attachment_bytes(5 << 20, 11);
    let image = attachment_bytes(64 << 10, 13);
    fs::create_dir_all(t.at("out")).unwrap();
    fs::write(t.at("out/report.pdf"), &report).unwrap();
    fs::write(t.at("out/diagram ü 図.png"), &image).unwrap();
    let answer = t.brought_back();
    assert!(fs::read(t.mac("out/report.pdf")).unwrap() == report, "report torn: {answer}");
    assert!(fs::read(t.mac("out/diagram ü 図.png")).unwrap() == image, "image torn: {answer}");
    assert!(fs::read(t.mac(SCREENSHOT)).unwrap() == pasted, "the Mac's attachment changed");
}

/// Attachments at the wire's 64 MiB answer boundary stay whole in both directions. The exact
/// boundary is read as a pasted file, and one byte over it is made on the machine and brought
/// back; both paths must use the projection's range chunks rather than truncating the file.
#[test]
fn attachments_cross_the_64_mib_wire_boundary() {
    const BOUNDARY: usize = 64 * 1024 * 1024;
    const EXACT: &str = "attachments/exact-64MiB.bin";
    const OVER: &str = "attachments/over-64MiB.bin";

    let t = trip_or_skip!("attachments-boundary", repo);
    let exact = attachment_bytes(BOUNDARY, 17);
    fs::create_dir_all(t.mac("attachments")).unwrap();
    fs::write(t.mac(EXACT), &exact).unwrap();
    let machine_exact = fs::read(t.at(EXACT)).unwrap();
    assert_eq!(machine_exact, exact, "the exact-boundary paste was truncated");
    drop(machine_exact);
    drop(exact);

    let over = attachment_bytes(BOUNDARY + 1, 19);
    fs::write(t.at(OVER), &over).unwrap();
    let started = Instant::now();
    let answer = t.brought_back();
    let elapsed = started.elapsed();
    assert_eq!(
        fs::read(t.mac(OVER)).unwrap(),
        over,
        "the over-boundary attachment was truncated: {answer}"
    );
    assert_eq!(fs::metadata(t.mac(EXACT)).unwrap().len(), BOUNDARY as u64);
    assert_eq!(answer["written"], 1, "{answer}");
    eprintln!(
        "stress-numbers: {{\"case\":\"attachments-boundary\",\"exact_bytes\":{},\"over_bytes\":{},\"bring_back_ms\":{}}}",
        BOUNDARY,
        BOUNDARY + 1,
        elapsed.as_millis()
    );
}

/// Shapes a folder may hold by accident or on purpose: a FIFO, a socket, a 255-byte name, a path
/// 64 folders deep and a folder of 20,000 files. The start must not hang on them, nothing may
/// read through the FIFO, and the machine sees the rest.
fn abusive(side: &Side, at: &Path) {
    repo(side, at);
    let fifo = std::ffi::CString::new(at.join("pipe").to_str().unwrap()).unwrap();
    // SAFETY: mkfifo on a path this test made.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o644) }, 0);
    let _socket = std::os::unix::net::UnixListener::bind(at.join("agent.sock")).unwrap();
    write(&at.join("n".repeat(251) + ".txt"), "long name\n");
    let deep: PathBuf = (0..64).map(|i| format!("d{i}")).collect();
    write(&at.join(&deep).join("bottom.txt"), "bottom\n");
    let wide = at.join("wide");
    fs::create_dir_all(&wide).unwrap();
    for i in 0..20_000 {
        fs::write(wide.join(format!("f{i:05}")), format!("{i}\n")).unwrap();
    }
}

#[test]
fn a_fifo_a_socket_long_names_deep_and_wide_folders_neither_hang_nor_leak() {
    let started = Instant::now();
    let t = trip_or_skip!("abuse", abusive);
    let start = started.elapsed();
    assert!(start < Duration::from_secs(60), "the start took {start:?}");
    let long = "n".repeat(251) + ".txt";
    assert_eq!(read(&t.at(&long)), "long name\n");
    let deep: PathBuf = (0..64).map(|i| format!("d{i}")).collect();
    assert_eq!(read(&t.at(deep.join("bottom.txt").to_str().unwrap())), "bottom\n");
    assert_eq!(fs::read_dir(t.at("wide")).unwrap().count(), 20_000);
    assert_eq!(read(&t.at("wide/f12345")), "12345\n");
    // The FIFO is never a regular file there: reading it must not wait on a writer on the Mac.
    if let Ok(meta) = fs::symlink_metadata(t.at("pipe")) {
        assert!(!meta.is_file(), "the FIFO was projected as a file");
    }

    // The agent's own abuse: a hard link, a name with a newline, a link to a secret outside.
    t.on_machine(
        "ln src/a.txt hard.txt; printf 'x\\n' > \"$(printf 'line\\nbreak')\"; \
         ln -s /etc/shadow shadow; echo edit > wide/f00007",
    );
    let outside_before = fs::read_dir(t.local.parent().unwrap()).unwrap().count();
    let answer = t.brought_back();
    assert_eq!(answer["ok"], true, "{answer}");
    assert_eq!(read(&t.mac("wide/f00007")), "edit\n", "{answer}");
    assert!(fs::symlink_metadata(t.mac("shadow")).is_err(), "a link out came back: {answer}");
    if let Ok(meta) = fs::metadata(t.mac("hard.txt")) {
        // A hard link comes back as its own file, never one tied to the Mac's src/a.txt.
        assert_ne!(meta.ino(), fs::metadata(t.mac("src/a.txt")).unwrap().ino(), "{answer}");
    }
    assert_eq!(read(&t.mac("src/a.txt")), "alpha\n", "{answer}");
    assert_eq!(
        fs::read_dir(t.local.parent().unwrap()).unwrap().count(),
        outside_before,
        "Bring Back wrote beside the folder: {answer}"
    );
    eprintln!("stress-numbers: {{\"case\":\"abuse\",\"start_ms\":{}}}", start.as_millis());
}

/// A big folder (60,000 files in 600 folders): it starts projected, the agent edits files spread
/// over it and runs `git status`, and Bring Back takes exactly those edits home.
#[test]
fn a_big_folder_brings_back_exactly_the_scattered_edits() {
    const FOLDERS: usize = 600;
    const PER: usize = 100;
    let started = Instant::now();
    let t = trip_or_skip!("big", |side, at| {
        side.git(at, &["init", "-q"]);
        for d in 0..FOLDERS {
            let dir = at.join(format!("pkg{d:03}/src"));
            fs::create_dir_all(&dir).unwrap();
            for f in 0..PER {
                fs::write(dir.join(format!("m{f:03}.rs")), format!("// {d} {f}\n")).unwrap();
            }
        }
        side.git(at, &["add", "-A"]);
        side.git(at, &["commit", "-qm", "big"]);
    });
    let start = started.elapsed();
    let edited: Vec<String> = (0..50)
        .map(|i| format!("pkg{:03}/src/m{:03}.rs", (i * 37) % FOLDERS, (i * 13) % PER))
        .collect();
    for path in &edited {
        write(&t.at(path), "// edited on the machine\n");
    }
    let status_at = Instant::now();
    let status = t.machine_status();
    let status_ms = status_at.elapsed().as_millis();
    assert_eq!(status.lines().count(), edited.len(), "{status}");
    let back_at = Instant::now();
    let answer = t.brought_back();
    let back_ms = back_at.elapsed().as_millis();
    assert_eq!(answer["written"], edited.len(), "{answer}");
    for path in &edited {
        assert_eq!(read(&t.mac(path)), "// edited on the machine\n", "{path}");
    }
    t.statuses_agree();
    eprintln!(
        "stress-numbers: {{\"case\":\"big\",\"files\":{},\"start_ms\":{},\"status_ms\":{status_ms},\"bring_back_ms\":{back_ms}}}",
        FOLDERS * PER,
        start.as_millis()
    );
}
