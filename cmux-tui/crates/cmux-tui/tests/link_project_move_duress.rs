//! The projection under a move, stressed (Leo, 2026-12-01: "we have done a lot of work with
//! projectionfs so this is the chance to stress test it even harder").
//!
//! The rig is the move bench's (`move_rig`): the real `cmux link seed push` and `cmux link seed
//! pull --or-copy` against the real `projection-v1` server over a link with a rate and a round
//! trip. Each scenario (`MOVE_DURESS`, a comma list; the default is all of them at sizes a CI
//! run affords) prints one `DURESS {json}` row with what a person would care about:
//! correctness (SHA-256 of every file, both sides), `usable_ms` (the ask to the first file read
//! on the machine), `synced_ms` (the ask to the whole folder held there), the memory and file
//! descriptors of the machine (this process) and of this Mac's folder server, and `sees` (the
//! words `cmux link project sync-status` shows).
//!
//! - `tiny`: `MOVE_DURESS_TINY` (20000) files of at most 200 bytes, 100 a folder.
//! - `huge`: one file of `MOVE_DURESS_HUGE_MB` (64); a range read in its middle before it synced.
//! - `names`: composed and decomposed Unicode, spaces, a newline, a leading dash, a 255-byte
//!   name, 40 folders deep, symlinks (to a file, to a folder, dangling, absolute), modes (0755,
//!   0600), an empty file and an empty folder. `shape_differs` lists what did not arrive as it
//!   was (names Linux cannot hold and links out of the folder stay on the Mac, by the copy's
//!   rules), and `left_behind` what the projection says it left: every such path, by name.
//! - `case_pairs`: names that differ only by case. No Mac folder holds them unless its volume is
//!   case-sensitive; the projection refuses the folder and the move copies it, saying why.
//! - `nested`: a repository holding a nested repository, a linked worktree and an LFS pointer;
//!   `git status` on the machine against this Mac's. The nested repository and the worktree stay
//!   on the Mac (the seed's rule); the row says what the machine sees in their place.
//! - `git_half`: `git status`, `git log`, `git diff` and a whole-tree `grep` on the machine
//!   right after the move, while most of the tree is not there yet.
//! - `writers`: both sides write while the folder syncs; then Bring Back.
//! - `asleep`: this Mac's folder server is stopped (SIGSTOP) for `MOVE_DURESS_ASLEEP_S` (30)
//!   mid-sync, the link still open: a sleeping Mac, not a cut link. A read fails as "Host is
//!   down" within 15 s (it hung 83 s) while the status says the Mac is away, and the sync goes
//!   on after the wake.
//! - `skew`: modification times at the epoch and in 2100, and a file this Mac rewrote keeping
//!   its size and time while the machine edited it too: Bring Back keeps this Mac's bytes and
//!   puts the machine's beside them (it took the machine's and kept no copy:
//!   `same_size_same_time_mac_edit_kept` was false). A file this Mac only touched (same bytes,
//!   its change time moved) still takes the machine's edit, with no conflict.
//! - `back_cost`: what that second look costs. `MOVE_DURESS_BACK_FILES` (20000) files, the
//!   machine edits `MOVE_DURESS_BACK_EDITS` (200) of them, this Mac touches half of those and
//!   rewrites one keeping its size and time. The row has Bring Back's `timings` and `rechecked`
//!   (`ms`, `files`, `bytes`): the same at 82,003 and 1,000,000 files.
//! - `round_trips`: `MOVE_DURESS_TRIPS` (5) moves there and back; then no mount, server or file
//!   descriptor may be left.
//! - `many_chats`: `MOVE_DURESS_CHATS` (4) moves of one folder to one machine at once.
//! - `follow`: `sync-status --follow` across a cut link says `unreachable`, then ends at done.
//!
//! ```text
//! cargo test -p cmux-tui --test it -- link_project_move_duress:: --nocapture
//! ```
#![cfg(target_os = "linux")]

use std::os::unix::fs::{FileExt as _, MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::move_rig::{
    World, compare, env_u64, extras, fds, files_below, fuse_here, git, mounts_below, name_of,
    noise, plain_folder, rss_kb, sha256_of, small_repo, write,
};

fn row(fields: Value) {
    println!("\nDURESS {fields}");
}

fn wait() -> Duration {
    Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 300))
}

/// What every row says of the processes: the machine is this one.
fn footprint(world: &World) -> Value {
    let me = std::process::id();
    let servers = world.servers();
    json!({
        "machine_rss_mb": rss_kb(me) / 1024, "machine_fds": fds(me),
        "server_rss_mb": servers.iter().map(|pid| rss_kb(*pid)).sum::<u64>() / 1024,
        "server_fds": servers.iter().map(|pid| fds(*pid)).sum::<usize>(),
        "servers": servers.len(),
    })
}

/// A projected move of `world`'s folder: its name, and the ask-to-first-read time.
fn moved(world: &mut World) -> (String, u64) {
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    (name_of(&answer), world.first_read())
}

/// The scenario's common end: wait for the sync, compare every file, print the row.
fn finish(scenario: &str, world: &World, name: &str, usable_ms: u64, more: Value) {
    finish_but(scenario, world, name, usable_ms, more, &[]);
}

/// [`finish`], with the folders in `left` expected to stay on the Mac.
fn finish_but(
    scenario: &str,
    world: &World,
    name: &str,
    usable_ms: u64,
    more: Value,
    left: &[&str],
) {
    let mid = world.status_words(name);
    let synced_ms = world.synced(name, wait());
    let mut diff = compare(&world.local, &world.remote);
    let stayed = files_below(&world.local)
        .iter()
        .filter(|path| left.iter().any(|folder| path.starts_with(folder)))
        .filter(|path| !world.remote.join(path).exists())
        .count();
    diff.lost -= stayed.min(diff.lost);
    diff.files -= stayed.min(diff.files);
    let mut fields = json!({
        "scenario": scenario, "files": diff.files, "usable_ms": usable_ms, "synced_ms": synced_ms,
        "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
        "footprint": footprint(world), "sees_mid": mid, "sees": world.status_words(name),
    });
    if let (Some(fields), Some(more)) = (fields.as_object_mut(), more.as_object()) {
        fields.extend(more.clone());
    }
    row(fields);
    assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "{scenario}: {diff:?}");
    assert!(synced_ms.is_some(), "{scenario}: the folder never finished syncing");
}

fn tiny() {
    let count = env_u64("MOVE_DURESS_TINY", 20_000);
    let made = Instant::now();
    let mut world = World::new(|at| {
        for index in 0..count {
            let size = (index * 37 % 200) as usize;
            let path = at.join(format!("pkg/p{:05}/m{index:07}.js", index / 100));
            write(&path, &noise(index + 1, size));
        }
        extras(at);
    });
    let made_ms = made.elapsed().as_millis();
    let (name, usable_ms) = moved(&mut world);
    let listed = Instant::now();
    let seen = files_below(&world.remote).len();
    let list_ms = listed.elapsed().as_millis();
    finish(
        "tiny",
        &world,
        &name,
        usable_ms,
        json!({
            "count": count, "fixture_ms": made_ms, "machine_lists": seen, "machine_list_ms": list_ms,
        }),
    );
}

fn huge() {
    let megabytes = env_u64("MOVE_DURESS_HUGE_MB", 64);
    let mut world = World::new(|at| {
        let file = std::fs::File::create({
            std::fs::create_dir_all(at).unwrap();
            at.join("model.bin")
        })
        .unwrap();
        for piece in 0..megabytes {
            file.write_all_at(&noise(piece + 99, 1024 * 1024), piece * 1024 * 1024).unwrap();
        }
        extras(at);
    });
    let (name, usable_ms) = moved(&mut world);
    // A megabyte from its middle, before the copy got there.
    let offset = megabytes / 2 * 1024 * 1024;
    let mut found = vec![0u8; 1024 * 1024];
    let ranged = Instant::now();
    let read = std::fs::File::open(world.remote.join("model.bin"))
        .and_then(|file| file.read_exact_at(&mut found, offset));
    let range_ms = ranged.elapsed().as_millis();
    let mut expected = vec![0u8; 1024 * 1024];
    std::fs::File::open(world.local.join("model.bin"))
        .unwrap()
        .read_exact_at(&mut expected, offset)
        .unwrap();
    let range_ok = read.is_ok() && found == expected;
    finish(
        "huge",
        &world,
        &name,
        usable_ms,
        json!({
            "megabytes": megabytes, "range_read_ms": range_ms, "range_ok": range_ok,
        }),
    );
    assert!(range_ok, "huge: a range read mid-file answered other bytes: {read:?}");
}

/// The entries of `root` the move must carry as they are: (path, kind, whether it runs, link
/// target). Of a file's mode a projection carries what git does: whether it is executable.
fn shape(root: &Path) -> Vec<(String, &'static str, u32, String)> {
    let mut found = Vec::new();
    let mut folders = vec![root.to_path_buf()];
    while let Some(folder) = folders.pop() {
        for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
            let path = entry.path();
            let relative = path.strip_prefix(root).unwrap().to_string_lossy().into_owned();
            if relative == ".env" || relative.starts_with("node_modules") {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
            if meta.file_type().is_symlink() {
                let target = std::fs::read_link(&path).unwrap_or_default();
                found.push((relative, "link", 0, target.to_string_lossy().into_owned()));
            } else if meta.is_dir() {
                found.push((relative, "dir", 0, String::new()));
                folders.push(path);
            } else {
                found.push((relative, "file", meta.permissions().mode() & 0o100, String::new()));
            }
        }
    }
    found.sort();
    found
}

fn names() {
    let mut world = World::new(|at| {
        let long = "n".repeat(251) + ".txt";
        let deep: PathBuf = (0..40).map(|level| format!("d{level:02}")).collect();
        for (index, name) in [
            "Case.txt",
            "caf\u{e9}.txt",
            "cafe\u{301}.txt",
            "with space.txt",
            "new\nline.txt",
            "-rf.txt",
            "tab\there.txt",
            "emoji-\u{1F600}.txt",
            "\u{65e5}\u{672c}\u{8a9e}/\u{30d5}\u{30a1}\u{30a4}\u{30eb}.txt",
            long.as_str(),
            ".hidden",
            "trailing.dot.",
            "quote'\"s.txt",
        ]
        .into_iter()
        .enumerate()
        {
            write(&at.join("names").join(name), format!("{index}: {name}").as_bytes());
        }
        write(&at.join(&deep).join("leaf.txt"), b"deep");
        write(&at.join("modes/run.sh"), b"#!/bin/sh\n");
        write(&at.join("modes/private.txt"), b"0600");
        write(&at.join("modes/empty"), b"");
        std::fs::set_permissions(at.join("modes/run.sh"), std::fs::Permissions::from_mode(0o755))
            .unwrap();
        std::fs::set_permissions(
            at.join("modes/private.txt"),
            std::fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        std::fs::create_dir_all(at.join("empty-folder")).unwrap();
        std::fs::create_dir_all(at.join("links")).unwrap();
        for (name, target) in [
            ("to-file", "../names/Case.txt"),
            ("to-folder", "../names"),
            ("dangling", "../nowhere"),
            ("absolute", "/etc/hostname"),
        ] {
            std::os::unix::fs::symlink(target, at.join("links").join(name)).unwrap();
        }
        extras(at);
    });
    let (name, usable_ms) = moved(&mut world);
    let (here, there) = (shape(&world.local), shape(&world.remote));
    let missing: Vec<_> = here.iter().filter(|entry| !there.contains(entry)).collect();
    let extra: Vec<_> = there.iter().filter(|entry| !here.contains(entry)).collect();
    let differs = json!({"only_on_mac": missing, "only_on_machine": extra});
    // What the copy's rules leave on the Mac is not lost: a name with a control character, a link
    // out of the folder or to nothing.
    let by_rule = |path: &str| {
        path.contains(['\n', '\t']) || path == "links/dangling" || path == "links/absolute"
    };
    // A folder with nothing in it is carried as a folder (it was in no listing, so the machine
    // had none).
    let empty_folders: Vec<_> = missing.iter().filter(|entry| entry.1 == "dir").collect();
    let unexplained: Vec<_> = missing.iter().filter(|entry| !by_rule(&entry.0)).collect();
    // What stays on the Mac is said by name, once the whole folder is listed.
    let synced_first = world.synced(&name, wait());
    let left_behind = world.left_behind(&name);
    let unsaid: Vec<_> = missing
        .iter()
        .filter(|entry| by_rule(&entry.0))
        .filter(|entry| !left_behind.iter().any(|(path, _)| *path == entry.0))
        .collect();
    let unsaid_text = format!("{unsaid:?}");
    let unsaid_count = unsaid.len();
    let private_mode = std::fs::metadata(world.remote.join("modes/private.txt"))
        .map_or(0, |meta| meta.permissions().mode() & 0o777);
    finish_but(
        "names",
        &world,
        &name,
        usable_ms,
        json!({
            "entries": here.len(), "shape_differs": differs, "unexplained": unexplained,
            "empty_folders_left_on_mac": empty_folders, "synced_first": synced_first,
            "left_behind": left_behind, "left_behind_unsaid": unsaid_count,
            "mode_0600_on_machine": format!("{private_mode:o}"),
        }),
        &["names/new\nline.txt", "names/tab\there.txt"],
    );
    assert!(
        unexplained.is_empty() && extra.is_empty(),
        "names: the tree's shape changed: {differs}"
    );
    assert_eq!(unsaid_count, 0, "names: left on the Mac and not said: {unsaid_text}");
}

fn case_pairs() {
    let mut world = World::new(|at| {
        for name in ["Case.txt", "case.txt", "CASE.TXT"] {
            write(&at.join("names").join(name), name.as_bytes());
        }
        extras(at);
    });
    let answer = world.push(true);
    let usable_ms = world.first_read();
    let diff = compare(&world.local, &world.remote);
    row(json!({
        "scenario": "case_pairs", "mode": answer["mode"], "usable_ms": usable_ms,
        "projection_fallback": answer["projection_fallback"],
        "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
    }));
    assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "case_pairs: {diff:?}");
    assert!(
        answer["mode"] == "projected" || answer["projection_fallback"]["why"].as_str().is_some(),
        "case_pairs: a move that was not projected does not say why: {answer}"
    );
}

/// `git ARGS` in `dir`: (stdout, milliseconds, ok).
fn git_at(dir: &Path, args: &[&str]) -> (String, u128, bool) {
    let started = Instant::now();
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "safe.directory=*", "-c", "core.fsmonitor=false"])
        .args(args)
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&output.stdout).into_owned()
        + &String::from_utf8_lossy(&output.stderr);
    (text, started.elapsed().as_millis(), output.status.success())
}

fn nested() {
    let mut world = World::new(|at| {
        small_repo(at);
        let inner = at.join("vendor/inner");
        std::fs::create_dir_all(&inner).unwrap();
        git(&inner, &["init", "-q", "-b", "main"]);
        write(&inner.join("lib.rs"), b"pub fn inner() {}\n");
        git(&inner, &["add", "."]);
        git(&inner, &["commit", "-qm", "inner"]);
        git(at, &["worktree", "add", "-q", "-b", "side", "worktrees/side"]);
        write(&at.join("worktrees/side/side-only.txt"), b"in the linked worktree\n");
        write(&at.join(".gitattributes"), b"*.psd filter=lfs diff=lfs merge=lfs -text\n");
        write(
            &at.join("art/big.psd"),
            b"version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345\n",
        );
    });
    let (name, usable_ms) = moved(&mut world);
    let synced = world.synced(&name, wait());
    let (mac_status, _, _) = git_at(&world.local, &["status", "--porcelain"]);
    let (vm_status, status_ms, status_ok) = git_at(&world.remote, &["status", "--porcelain"]);
    let (_, _, log_ok) = git_at(&world.remote, &["log", "--oneline", "-1"]);
    let inner_there = world.remote.join("vendor/inner/lib.rs").exists();
    let (inner_log, _, inner_git) =
        git_at(&world.remote.join("vendor/inner"), &["log", "--oneline", "-1"]);
    let side_there = world.remote.join("worktrees/side/side-only.txt").exists();
    let (_, _, side_git) = git_at(&world.remote.join("worktrees/side"), &["status", "--porcelain"]);
    let pointer = std::fs::read(world.remote.join("art/big.psd")).ok()
        == std::fs::read(world.local.join("art/big.psd")).ok();
    let left_behind = world.left_behind(&name);
    let said = |folder: &str| {
        left_behind.iter().any(|(path, kind)| path == folder && kind == "repository")
    };
    let (inner_said, side_said) = (said("vendor/inner/"), said("worktrees/side/"));
    finish_but(
        "nested",
        &world,
        &name,
        usable_ms,
        json!({
            "synced_first": synced, "git_status_ok": status_ok, "git_status_ms": status_ms,
            "git_status_same_as_mac": mac_status == vm_status, "git_log_ok": log_ok,
            "mac_status": mac_status.lines().take(8).collect::<Vec<_>>(),
            "machine_status": vm_status.lines().take(8).collect::<Vec<_>>(),
            "nested_repo_files": inner_there, "nested_repo_git": inner_git,
            "nested_repo_log": inner_log.trim(),
            "worktree_files": side_there, "worktree_git": side_git, "lfs_pointer_same": pointer,
            "left_behind": left_behind,
        }),
        &["vendor/inner/", "worktrees/side/"],
    );
    assert!(
        inner_said && side_said,
        "nested: a repository left on the Mac is not said (nested {inner_said}, worktree {side_said})"
    );
    assert!(status_ok && log_ok, "nested: git does not work on the machine: {vm_status}");
}

fn git_half() {
    let megabytes = env_u64("MOVE_DURESS_GIT_MB", 48);
    let mut world = World::new(|at| {
        small_repo(at);
        for index in 0..megabytes {
            write(&at.join(format!("assets/a{index:04}.bin")), &noise(index + 7000, 1024 * 1024));
        }
        git(at, &["add", "assets"]);
        git(at, &["commit", "-qm", "assets"]);
        // Dirty state the move carries: one edit, one new file.
        write(&at.join("AGENTS.md"), b"# Probe\n\nEdited before the move.\n");
        write(&at.join("untracked-note.md"), b"new\n");
    });
    let (name, usable_ms) = moved(&mut world);
    let held_before = world.status_over(&world.inside, &name)["held_bytes"].clone();
    let (mac_status, _, _) = git_at(&world.local, &["status", "--porcelain"]);
    let (status, status_ms, status_ok) = git_at(&world.remote, &["status", "--porcelain"]);
    let (log, log_ms, log_ok) = git_at(&world.remote, &["log", "--oneline"]);
    let (diff, diff_ms, diff_ok) = git_at(&world.remote, &["diff", "HEAD", "--stat"]);
    let grepped = Instant::now();
    let grep = Command::new("grep")
        .args(["-rIl", "projection", "--exclude-dir=.git"])
        .arg(&world.remote)
        .output()
        .unwrap();
    let grep_ms = grepped.elapsed().as_millis();
    let mac_grep = Command::new("grep")
        .args([
            "-rIl",
            "projection",
            "--exclude-dir=.git",
            "--exclude-dir=node_modules",
            "--exclude=.env",
        ])
        .arg(&world.local)
        .output()
        .unwrap();
    let count = |out: &std::process::Output| String::from_utf8_lossy(&out.stdout).lines().count();
    let held_after = world.status_over(&world.inside, &name)["held_bytes"].clone();
    finish(
        "git_half",
        &world,
        &name,
        usable_ms,
        json!({
            "held_bytes_before_git": held_before, "held_bytes_after_git": held_after,
            "git_status_ms": status_ms, "git_status_ok": status_ok,
            "git_status_same_as_mac": status == mac_status,
            "machine_status": status.lines().take(6).collect::<Vec<_>>(),
            "git_log_ms": log_ms, "git_log_ok": log_ok, "commits": log.lines().count(),
            "git_diff_ms": diff_ms, "git_diff_ok": diff_ok, "diff_names_agents_md": diff.contains("AGENTS.md"),
            "grep_ms": grep_ms, "grep_files": count(&grep), "grep_files_on_mac": count(&mac_grep),
        }),
    );
    assert!(status_ok && log_ok && diff_ok, "git_half: git failed on a half-hydrated tree");
    assert_eq!(count(&grep), count(&mac_grep), "git_half: grep saw other files than on the Mac");
}

fn writers() {
    let megabytes = env_u64("MOVE_DURESS_WRITERS_MB", 64);
    let mut world = World::new(|at| {
        plain_folder(at, megabytes, 0xBEEF);
        for index in 0..60 {
            write(&at.join(format!("live/f{index:02}.txt")), format!("base {index}\n").as_bytes());
        }
    });
    let (name, usable_ms) = moved(&mut world);
    // Files 0-19 the machine writes, 20-39 this Mac writes, 40-59 both write.
    let (local, remote) = (world.local.clone(), world.remote.clone());
    let rounds = 40usize;
    let mac = std::thread::spawn(move || {
        for round in 0..rounds {
            for index in 20..60 {
                write(
                    &local.join(format!("live/f{index:02}.txt")),
                    format!("mac {index} round {round}\n").as_bytes(),
                );
            }
            std::thread::sleep(Duration::from_millis(40));
        }
    });
    let machine = std::thread::spawn(move || {
        for round in 0..rounds {
            for index in (0..20).chain(40..60) {
                write(
                    &remote.join(format!("live/f{index:02}.txt")),
                    format!("machine {index} round {round}\n").as_bytes(),
                );
            }
            write(
                &remote.join(format!("live/new-{round:02}.txt")),
                format!("made on the machine {round}\n").as_bytes(),
            );
            std::thread::sleep(Duration::from_millis(40));
        }
    });
    mac.join().unwrap();
    machine.join().unwrap();
    let synced_ms = world.synced(&name, wait());
    let footprint = footprint(&world);
    let sees = world.status_words(&name);
    let mut tries = 0;
    let mut back = Value::Null;
    while tries < 5 && back["ok"] != true {
        tries += 1;
        back = world.bring_back();
    }
    let last = rounds - 1;
    let read = |path: String| std::fs::read_to_string(world.local.join(path)).unwrap_or_default();
    let beside = |index: usize| -> Vec<String> {
        files_below(&world.local.join("live"))
            .into_iter()
            .filter(|path| {
                path.starts_with(&format!("f{index:02}.txt")) && path.contains("conflict")
            })
            .map(|path| read(format!("live/{path}")))
            .collect()
    };
    let machine_lost = (0..20)
        .filter(|index| {
            read(format!("live/f{index:02}.txt")) != format!("machine {index} round {last}\n")
        })
        .count();
    let new_lost = (0..rounds)
        .filter(|round| {
            read(format!("live/new-{round:02}.txt")) != format!("made on the machine {round}\n")
        })
        .count();
    let mac_lost = (20..40)
        .filter(|index| {
            read(format!("live/f{index:02}.txt")) != format!("mac {index} round {last}\n")
        })
        .count();
    // A path both wrote: both last versions must be on this Mac, one of them in a conflict copy.
    let both_lost = (40..60)
        .filter(|index| {
            let mut kept = beside(*index);
            kept.push(read(format!("live/f{index:02}.txt")));
            !(kept.contains(&format!("mac {index} round {last}\n"))
                && kept.contains(&format!("machine {index} round {last}\n")))
        })
        .count();
    let conflicts =
        files_below(&world.local).iter().filter(|path| path.contains("conflict")).count();
    row(json!({
        "scenario": "writers", "usable_ms": usable_ms, "synced_ms": synced_ms, "rounds": rounds,
        "back_ok": back["ok"], "back_tries": tries, "back_error": back["error"],
        "machine_only_lost": machine_lost, "machine_new_lost": new_lost, "mac_only_lost": mac_lost,
        "both_wrote_one_side_gone": both_lost, "conflict_copies": conflicts,
        "footprint": footprint, "sees": sees,
    }));
    assert_eq!(back["ok"], true, "writers: bring back: {back}");
    assert_eq!(
        (machine_lost, new_lost, mac_lost, both_lost),
        (0, 0, 0, 0),
        "writers: a side's writes are gone"
    );
}

fn signal(pid: u32, signal: &str) {
    let _ = Command::new("kill").arg(format!("-{signal}")).arg(pid.to_string()).status();
}

fn asleep() {
    let megabytes = env_u64("MOVE_BENCH_DURESS_MB", 96);
    let seconds = env_u64("MOVE_DURESS_ASLEEP_S", 30);
    let mut world = World::new(|at| plain_folder(at, megabytes, 0x51EE9));
    let (name, usable_ms) = moved(&mut world);
    std::thread::sleep(Duration::from_millis(500));
    let servers = world.servers();
    for pid in &servers {
        signal(*pid, "STOP");
    }
    let far =
        files_below(&world.local).into_iter().rev().find(|path| path.starts_with("data/")).unwrap();
    let started = Instant::now();
    let read = std::fs::read(world.remote.join(&far));
    let read_ms = started.elapsed().as_millis();
    std::thread::sleep(Duration::from_secs(seconds).saturating_sub(started.elapsed()));
    let sees_asleep = world.status_words(&name);
    for pid in &servers {
        signal(*pid, "CONT");
    }
    let woke = Instant::now();
    let synced = world.synced(&name, wait());
    finish(
        "asleep",
        &world,
        &name,
        usable_ms,
        json!({
            "asleep_s": seconds, "servers_stopped": servers.len(),
            "read_while_asleep_failed": read.is_err(), "read_ms": read_ms,
            "read_error": read.as_ref().err().map(ToString::to_string),
            "sees_asleep": sees_asleep, "synced_after_wake_ms": synced.map(|_| woke.elapsed().as_millis()),
        }),
    );
    assert!(read_ms < 15_000, "asleep: a read hung {read_ms} ms on a sleeping Mac");
}

fn set_mtime(path: &Path, when: &str) {
    let done = Command::new("touch").args(["-d", when]).arg(path).status().unwrap();
    assert!(done.success(), "touch -d {when}");
}

fn skew() {
    let mut world = World::new(|at| {
        small_repo(at);
        write(&at.join("skew/epoch.txt"), b"modified in 1970\n");
        write(&at.join("skew/future.txt"), b"modified in 2100\n");
        write(&at.join("skew/same-size.txt"), b"version A, 21 bytes.\n");
        write(&at.join("skew/touched.txt"), b"opened on this Mac, never edited\n");
        set_mtime(&at.join("skew/touched.txt"), "2026-01-02 00:00:00");
        set_mtime(&at.join("skew/epoch.txt"), "1970-01-02 00:00:00");
        set_mtime(&at.join("skew/future.txt"), "2100-01-01 00:00:00");
        set_mtime(&at.join("skew/same-size.txt"), "2026-01-01 00:00:00");
    });
    let (name, usable_ms) = moved(&mut world);
    let mtime = |root: &Path, file: &str| {
        std::fs::metadata(root.join("skew").join(file)).map(|meta| meta.mtime()).ok()
    };
    let times_kept = ["epoch.txt", "future.txt"]
        .iter()
        .all(|file| mtime(&world.local, file) == mtime(&world.remote, file));
    let synced = world.synced(&name, wait());
    // This Mac rewrites a file keeping its size and time (a clock set back, a tool that restores
    // times), and the machine edits it too: Bring Back must not drop this Mac's bytes unseen.
    write(&world.local.join("skew/same-size.txt"), b"version B, 21 bytes.\n");
    set_mtime(&world.local.join("skew/same-size.txt"), "2026-01-01 00:00:00");
    write(&world.remote.join("skew/same-size.txt"), b"the machine's edit of it\n");
    // A file this Mac only touched (the same bytes written again, its time put back: what a
    // `chmod` or an attribute Finder writes does to its change time) still takes the machine's.
    write(&world.local.join("skew/touched.txt"), b"opened on this Mac, never edited\n");
    set_mtime(&world.local.join("skew/touched.txt"), "2026-01-02 00:00:00");
    write(&world.remote.join("skew/touched.txt"), b"the machine edited the touched file\n");
    write(&world.remote.join("skew/epoch.txt"), b"the machine rewrote the 1970 file\n");
    let back = world.bring_back();
    let read = |file: &str| {
        std::fs::read_to_string(world.local.join("skew").join(file)).unwrap_or_default()
    };
    let beside: Vec<String> = files_below(&world.local.join("skew"))
        .into_iter()
        .filter(|path| path.contains("conflict"))
        .map(|path| read(&path))
        .collect();
    let mut kept = beside.clone();
    kept.push(read("same-size.txt"));
    let mac_edit_kept = kept.iter().any(|text| text == "version B, 21 bytes.\n");
    let touched_took = read("touched.txt") == "the machine edited the touched file\n";
    let machine_edit_kept = kept.iter().any(|text| text == "the machine's edit of it\n");
    row(json!({
        "scenario": "skew", "usable_ms": usable_ms, "synced_ms": synced,
        "mtimes_kept_on_machine": times_kept, "back_ok": back["ok"], "back_error": back["error"],
        "epoch_file_brought_back": read("epoch.txt") == "the machine rewrote the 1970 file\n",
        "same_size_same_time_mac_edit_kept": mac_edit_kept, "machine_edit_kept": machine_edit_kept,
        "mac_file_still_this_macs": read("same-size.txt") == "version B, 21 bytes.\n",
        "touched_file_took_the_machines": touched_took,
        "conflict_copies": beside.len(), "conflicts": back["conflicts"],
        "rechecked": back["rechecked"], "footprint": footprint(&world),
    }));
    assert!(times_kept, "skew: the machine shows other modification times");
    assert_eq!(back["ok"], true, "skew: bring back: {back}");
    assert!(machine_edit_kept, "skew: the machine's edit did not come back");
    assert!(
        mac_edit_kept && read("same-size.txt") == "version B, 21 bytes.\n",
        "skew: this Mac's edit (same size, same time) was overwritten with no conflict copy"
    );
    assert_eq!(beside.len(), 1, "skew: one conflict copy, of the machine's edit: {back}");
    assert!(touched_took, "skew: a file this Mac only touched did not take the machine's edit");
}

/// Writes `bytes` to `path` and puts its modification time back: an edit that keeps its time.
fn rewrite_keeping_time(path: &Path, bytes: &[u8]) {
    let modified = std::fs::metadata(path).unwrap().modified().unwrap();
    write(path, bytes);
    std::fs::OpenOptions::new().write(true).open(path).unwrap().set_modified(modified).unwrap();
}

fn back_cost() {
    let count = env_u64("MOVE_DURESS_BACK_FILES", 20_000);
    let edits = env_u64("MOVE_DURESS_BACK_EDITS", 200).clamp(2, count);
    let bytes_of = |index: u64| noise(index + 1, 64 + (index * 37 % 200) as usize);
    let path_of = |index: u64| format!("pkg/p{:05}/m{index:07}.js", index / 100);
    let mut world = World::new(|at| {
        for index in 0..count {
            write(&at.join(path_of(index)), &bytes_of(index));
        }
        extras(at);
    });
    let (name, usable_ms) = moved(&mut world);
    // The machine holds every file's bytes: what its edits start from.
    let synced = world.synced(&name, wait());
    let step = (count / edits).max(1);
    let edited: Vec<u64> = (0..edits).map(|edit| edit * step).collect();
    for index in &edited {
        let mut bytes = bytes_of(*index);
        bytes.extend_from_slice(b"\n// edited on the machine\n");
        write(&world.remote.join(path_of(*index)), &bytes);
    }
    // This Mac touches every second edited file (the same bytes, the same time), and rewrites
    // the first keeping its size and time.
    let mut touched = 0u64;
    for index in edited.iter().skip(1).step_by(2) {
        rewrite_keeping_time(&world.local.join(path_of(*index)), &bytes_of(*index));
        touched += 1;
    }
    let mut mine = bytes_of(0);
    mine.reverse();
    rewrite_keeping_time(&world.local.join(path_of(0)), &mine);
    let pulled = Instant::now();
    let back = world.bring_back();
    let back_ms = pulled.elapsed().as_millis();
    let conflicts = back["conflicts"].as_array().cloned().unwrap_or_default();
    let mine_kept = std::fs::read(world.local.join(path_of(0))).ok().as_deref() == Some(&mine[..]);
    let came = edited
        .iter()
        .skip(1)
        .filter(|index| {
            std::fs::read(world.local.join(path_of(**index)))
                .is_ok_and(|bytes| bytes.ends_with(b"// edited on the machine\n"))
        })
        .count() as u64;
    row(json!({
        "scenario": "back_cost", "files": count, "machine_edits": edits, "mac_touched": touched,
        "usable_ms": usable_ms, "synced_ms": synced, "back_ms": back_ms, "back_ok": back["ok"],
        "timings": back["timings"], "rechecked": back["rechecked"], "written": back["written"],
        "conflicts": conflicts.len(), "mac_edit_kept": mine_kept, "machine_edits_back": came,
        "footprint": footprint(&world),
    }));
    assert_eq!(back["ok"], true, "back_cost: bring back: {back}");
    assert!(mine_kept, "back_cost: this Mac's edit (same size, same time) was overwritten");
    assert_eq!(conflicts.len(), 1, "back_cost: one conflict, this Mac's edit: {conflicts:?}");
    assert_eq!(came, edits - 1, "back_cost: a machine edit did not come back");
    assert_eq!(back["rechecked"]["files"], touched + 1, "back_cost: {}", back["rechecked"]);
    assert_eq!(back["rechecked"]["changed_here"], 1, "back_cost: {}", back["rechecked"]);
}

fn round_trips() {
    let trips = env_u64("MOVE_DURESS_TRIPS", 5) as usize;
    let mut world = World::new(small_repo);
    let me = std::process::id();
    let (fds_before, rss_before) = (fds(me), rss_kb(me));
    let mut worst = (0u64, 0u128);
    let mut wrong = 0usize;
    let started = Instant::now();
    for trip in 0..trips {
        let (name, usable_ms) = moved(&mut world);
        // Every file this Mac holds, the earlier trips' too, reads the same on the machine.
        let diff = compare(&world.local, &world.remote);
        let path = format!("trips/t{trip:03}.txt");
        let text = format!("written on the machine on trip {trip}\n");
        write(&world.remote.join(&path), text.as_bytes());
        write(&world.remote.join("trips/latest.txt"), text.as_bytes());
        let pulled = Instant::now();
        let back = world.bring_back();
        let back_ms = pulled.elapsed().as_millis();
        worst = (worst.0.max(usable_ms), worst.1.max(back_ms));
        let ok = back["ok"] == true
            && diff.lost + diff.corrupt + diff.leaked == 0
            && std::fs::read_to_string(world.local.join(&path)).ok().as_deref()
                == Some(text.as_str())
            && std::fs::read_to_string(world.local.join("trips/latest.txt")).ok().as_deref()
                == Some(text.as_str());
        if !ok {
            wrong += 1;
            eprintln!("round_trips: trip {trip} ({name}): {back} {diff:?}");
        }
    }
    let all_there = (0..trips)
        .filter(|trip| world.local.join(format!("trips/t{trip:03}.txt")).exists())
        .count();
    std::thread::sleep(Duration::from_millis(500));
    world.switch.prune();
    let mounts = mounts_below(&world.home);
    let servers = world.servers().len();
    row(json!({
        "scenario": "round_trips", "trips": trips, "wrong_trips": wrong, "files_from_every_trip": all_there,
        "total_ms": started.elapsed().as_millis(), "worst_usable_ms": worst.0, "worst_back_ms": worst.1,
        "mounts_left": mounts, "servers_left": servers,
        "machine_fds_before": fds_before, "machine_fds_after": fds(me),
        "machine_rss_mb_before": rss_before / 1024, "machine_rss_mb_after": rss_kb(me) / 1024,
    }));
    assert_eq!(wrong, 0, "round_trips: a trip lost or changed bytes");
    assert_eq!(all_there, trips, "round_trips: a trip's file is gone");
    assert_eq!(
        (mounts, servers),
        (0, 0),
        "round_trips: a mount or a folder server was left behind"
    );
    assert!(
        fds(me) <= fds_before + 16,
        "round_trips: file descriptors leak: {fds_before} -> {}",
        fds(me)
    );
}

fn many_chats() {
    let chats = env_u64("MOVE_DURESS_CHATS", 4) as usize;
    let megabytes = env_u64("MOVE_DURESS_CHATS_MB", 32);
    let world = World::new(|at| plain_folder(at, megabytes, 0xC4A75));
    let started = Instant::now();
    let pushed: Vec<(PathBuf, Value, u128)> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..chats)
            .map(|chat| {
                let world = &world;
                scope.spawn(move || {
                    let remote = world.home.join("work").join(format!("Chat{chat:02}"));
                    let output = world
                        .cli()
                        .env("CMUX_PROJECTED_MOVES", "1")
                        .args(["link", "seed", "push", "--allow-large", "--socket"])
                        .arg(&world.socket)
                        .arg(&world.local)
                        .arg(&remote)
                        .output()
                        .unwrap();
                    let answer =
                        crate::move_rig::last_json(&String::from_utf8_lossy(&output.stdout));
                    let read = std::fs::read(remote.join("AGENTS.md")).is_ok();
                    (remote, json!({"answer": answer, "read": read}), started.elapsed().as_millis())
                })
            })
            .collect();
        handles.into_iter().map(|handle| handle.join().unwrap()).collect()
    });
    let projected = pushed
        .iter()
        .filter(|(_, got, _)| got["answer"]["mode"] == "projected" && got["read"] == true)
        .count();
    let usable_all_ms = pushed.iter().map(|(_, _, ms)| *ms).max().unwrap_or(0);
    let names: Vec<String> = pushed.iter().map(|(_, got, _)| name_of(&got["answer"])).collect();
    let deadline = Instant::now() + wait();
    let mut synced = 0;
    while Instant::now() < deadline {
        synced = names
            .iter()
            .filter(|name| world.status_over(&world.inside, name)["done"] == true)
            .count();
        if synced == chats {
            break;
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    let synced_all_ms = (synced == chats).then(|| started.elapsed().as_millis());
    let (mut lost, mut corrupt) = (0, 0);
    for (remote, _, _) in &pushed {
        let diff = compare(&world.local, remote);
        lost += diff.lost;
        corrupt += diff.corrupt;
    }
    row(json!({
        "scenario": "many_chats", "chats": chats, "megabytes_each": megabytes, "projected": projected,
        "usable_all_ms": usable_all_ms, "synced": synced, "synced_all_ms": synced_all_ms,
        "one_chat_alone_would_send_ms": megabytes * 1024 * 1024 * 1000 / crate::move_rig::Link::from_env().bytes_per_s,
        "lost": lost, "corrupt": corrupt, "footprint": footprint(&world),
    }));
    for (remote, _, _) in &pushed {
        let _ = world.cli().args(["link", "project", "stop", "--at"]).arg(remote).output();
        let _ = Command::new("fusermount3").args(["-u", "-z"]).arg(remote).status();
    }
    assert_eq!(projected, chats, "many_chats: a move was not projected or its first read failed");
    assert_eq!((lost, corrupt), (0, 0), "many_chats");
    assert_eq!(synced, chats, "many_chats: a chat's folder never finished syncing");
}

fn follow() {
    use std::io::{BufRead as _, BufReader};
    let megabytes = env_u64("MOVE_BENCH_DURESS_MB", 96);
    let mut world = World::new(|at| plain_folder(at, megabytes, 0xF0110));
    let (name, usable_ms) = moved(&mut world);
    let mut child = world
        .cli()
        .args([
            "link",
            "project",
            "sync-status",
            "--follow",
            "--every-ms",
            "200",
            "--name",
            &name,
            "--socket",
        ])
        .arg(&world.socket)
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let lines = BufReader::new(child.stdout.take().unwrap());
    let reader =
        std::thread::spawn(move || lines.lines().map_while(Result::ok).collect::<Vec<String>>());
    std::thread::sleep(Duration::from_millis(800));
    world.switch.cut();
    std::thread::sleep(Duration::from_secs(3));
    world.switch.resume();
    let ended = child.wait().unwrap();
    let lines = reader.join().unwrap();
    let parsed: Vec<Value> =
        lines.iter().filter_map(|line| serde_json::from_str(line).ok()).collect();
    let unreachable = parsed.iter().filter(|line| line["unreachable"] == true).count();
    let last_done = parsed.last().is_some_and(|line| line["status"]["full"]["done"] == true);
    finish(
        "follow",
        &world,
        &name,
        usable_ms,
        json!({
            "lines": parsed.len(), "unreachable_lines": unreachable, "exit_ok": ended.success(),
            "last_line_done": last_done,
        }),
    );
    assert!(ended.success() && last_done, "follow: it did not end at done: {lines:?}");
    assert_eq!(unreachable, 1, "follow: a cut link is said once: {lines:?}");
}

fn scenarios() {
    let chosen = std::env::var("MOVE_DURESS").unwrap_or_else(|_| {
        "tiny,huge,names,case_pairs,nested,git_half,writers,asleep,skew,back_cost,round_trips,\
         many_chats,follow"
            .into()
    });
    // `MOVE_DURESS_KEEP_GOING=1` runs every scenario and fails at the end: the whole table.
    let keep_going = std::env::var_os("MOVE_DURESS_KEEP_GOING").is_some();
    let mut failed = Vec::new();
    for scenario in chosen.split(',').map(str::trim).filter(|name| !name.is_empty()) {
        let run: fn() = match scenario {
            "tiny" => tiny,
            "huge" => huge,
            "names" => names,
            "case_pairs" => case_pairs,
            "nested" => nested,
            "git_half" => git_half,
            "writers" => writers,
            "asleep" => asleep,
            "skew" => skew,
            "back_cost" => back_cost,
            "round_trips" => round_trips,
            "many_chats" => many_chats,
            "follow" => follow,
            other => panic!("MOVE_DURESS: no scenario named {other}"),
        };
        if keep_going {
            if let Err(panic) = std::panic::catch_unwind(run) {
                let why = panic.downcast_ref::<String>().cloned().unwrap_or_default();
                row(json!({"scenario": scenario, "failed": why}));
                failed.push(scenario.to_owned());
            }
        } else {
            run();
        }
    }
    assert!(failed.is_empty(), "failed: {failed:?}");
}

/// In a process of its own, as the bench runs: the machine's state is this run's alone.
#[test]
fn the_projection_under_a_move_holds_up_under_duress() {
    if !fuse_here() {
        eprintln!("skipped: no FUSE here");
        return;
    }
    if std::env::var_os("MOVE_BENCH_INNER").is_some() {
        scenarios();
        return;
    }
    let state = tempfile::tempdir().unwrap();
    let status = Command::new(std::env::current_exe().unwrap())
        .env("MOVE_BENCH_INNER", "1")
        .env("CMUX_TUI_STATE_DIR", state.path())
        .args(["--exact", "--nocapture", "--test-threads", "1"])
        .arg(format!(
            "{}::the_projection_under_a_move_holds_up_under_duress",
            module_path!().split_once("::").map_or(module_path!(), |(_, module)| module)
        ))
        .status()
        .unwrap();
    assert!(status.success(), "the move duress suite failed: see its rows and panics above");
}
