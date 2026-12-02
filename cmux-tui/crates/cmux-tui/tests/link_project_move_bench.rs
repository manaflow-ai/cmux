//! Move to Cloud and Bring Back of a chat's folder, timed end to end and under duress, on one
//! harness (Leo, 2026-12-01: "we ought to do that as the bridging steps i think it should be able
//! to go faster end to end").
//!
//! Both ends are real, as in `link_project_chaos.rs`: this Mac's side is the real `cmux link seed
//! push` (what Move to Cloud runs for the folder) and `cmux link seed pull --or-copy` (Bring Back);
//! the machine is `cmux_tui_core`'s real `FsService` and `projection-v1` server (FUSE). The link
//! between them has a round trip and a rate ([`Link`]) and can be cut ([`Switch`]).
//!
//! Scenarios (`MOVE_BENCH`, a comma list; the default is all but `big`), each printing `MOVE
//! {json}` rows:
//!
//! - `small`, `nongit`, `big`: one row per arm, `copy` (projection off for moves: the folder is
//!   copied before the chat can use it) and `projected`. `usable_ms` is from the ask to the first
//!   file read on the machine; `synced_ms` is from the ask to the whole folder held there.
//!   `back_ms` is one Bring Back of 20 files the machine wrote. `big` clones the repository
//!   `MOVE_BENCH_BIG_REPO` names.
//! - `cuts_up`: the link is cut ten times while the folder syncs up behind a projected move.
//! - `cuts_back`: the link is cut ten times during Bring Back.
//! - `offline`: the Mac is unreachable for `MOVE_BENCH_OFFLINE_S` seconds (30) mid-sync: a read of
//!   a file not there yet fails within a bound, the status says the copy waits for the Mac, and
//!   the sync finishes once it is back. (Before this test the copy stayed stopped until the next
//!   mount: `synced_after_back_ms` was null.)
//!
//! Every scenario ends by comparing each file both ways: `lost` and `corrupt` must be 0, and what
//! stays on the Mac (`.env`, `node_modules`) must not have arrived.
//!
//! ```text
//! cargo test -p cmux-tui --test it -- link_project_move_bench:: --nocapture
//! MOVE_BENCH=big MOVE_BENCH_BIG_REPO=/path/to/a/2GB/checkout MOVE_BENCH_WAIT_S=1800 cargo test ... (as above)
//! ```
#![cfg(target_os = "linux")]

use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::move_rig::{
    World, big_repo, compare, env_u64, files_below, folder_size, fuse_here, name_of, plain_folder,
    row, small_repo,
};

/// Both arms of one folder: the projection, then the copy. `MOVE_BENCH_COPY_CAP_S` gives up on a
/// copy that takes longer (its row then says `copy_unfinished_after_ms` and nothing else).
fn timed(scenario: &str, fill: &dyn Fn(&Path), wait: Duration) {
    let cap = std::env::var("MOVE_BENCH_COPY_CAP_S")
        .ok()
        .and_then(|cap| cap.parse().ok())
        .map(Duration::from_secs);
    for projected in [true, false] {
        let mut world = World::new(fill);
        let (files, bytes) = folder_size(&world.local);
        let Some(answer) = world.push_within(projected, cap.filter(|_| !projected)) else {
            let arrived = folder_size(&world.remote);
            row(json!({
                "scenario": scenario, "arm": "copy", "files": files, "bytes": bytes,
                "copy_unfinished_after_ms": world.since_ask(),
                "files_arrived": arrived.0, "bytes_arrived": arrived.1,
            }));
            continue;
        };
        let pushed_ms = world.since_ask();
        let usable_ms = world.first_read();
        let synced_ms = if projected {
            assert_eq!(answer["mode"], "projected", "{answer}");
            world.synced(&name_of(&answer), wait)
        } else {
            assert_ne!(answer["mode"], "projected", "{answer}");
            Some(pushed_ms)
        };
        let diff = compare(&world.local, &world.remote);
        let written = world.machine_writes(20, 16 * 1024, 7);
        let back_started = Instant::now();
        let back = world.bring_back();
        let back_ms = back_started.elapsed().as_millis();
        let (back_lost, back_corrupt) = world.back_diff(&written);
        row(json!({
            "scenario": scenario, "arm": if projected { "projected" } else { "copy" },
            "mode": answer["mode"], "files": files, "bytes": bytes,
            "pushed_ms": pushed_ms, "usable_ms": usable_ms, "synced_ms": synced_ms,
            "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
            "back_ok": back["ok"], "back_ms": back_ms,
            "back_lost": back_lost, "back_corrupt": back_corrupt,
        }));
        assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "{scenario}: {diff:?}");
        assert_eq!(back["ok"], true, "{scenario}: bring back: {back}");
        assert_eq!((back_lost, back_corrupt), (0, 0), "{scenario}: bring back");
        assert!(synced_ms.is_some(), "{scenario}: the folder never finished syncing");
    }
}

/// The link is cut `CUTS` times while the folder syncs up behind a projected move.
fn cuts_up() {
    let megabytes = env_u64("MOVE_BENCH_DURESS_MB", 96);
    let mut world = World::new(|at| plain_folder(at, megabytes, 0xC0FFEE));
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    let name = name_of(&answer);
    let usable_ms = world.first_read();
    // `MOVE_BENCH_CUT_GAP_MS` (350): how long the link is up between cuts. Long enough (1500) and
    // the copy moves between them, so each cut lands mid-copy at another place.
    let gap = Duration::from_millis(env_u64("MOVE_BENCH_CUT_GAP_MS", 350));
    let mut held_at_cut = Vec::new();
    for _ in 0..CUTS {
        std::thread::sleep(gap);
        held_at_cut.push(world.status_over(&world.inside, &name)["held_bytes"].clone());
        world.switch.cut();
        std::thread::sleep(Duration::from_millis(350));
        world.switch.resume();
    }
    let synced_ms = world.synced(&name, Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 180)));
    let diff = compare(&world.local, &world.remote);
    row(json!({
        "scenario": "cuts_up", "cuts": CUTS, "megabytes": megabytes, "usable_ms": usable_ms,
        "held_bytes_at_each_cut": held_at_cut, "synced_ms": synced_ms,
        "files": diff.files, "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
    }));
    assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "cuts_up: {diff:?}");
    assert!(synced_ms.is_some(), "cuts_up: the folder never finished syncing after the cuts");
}

const CUTS: usize = 10;

/// The link is cut `CUTS` times during Bring Back, each a little later into it.
fn cuts_back() {
    let mut world = World::new(small_repo);
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    let written = world.machine_writes(200, 48 * 1024, 11);
    let mut applied_under_cut = 0;
    std::thread::scope(|scope| {
        for cut in 0..CUTS {
            let pull = scope.spawn(|| world.bring_back());
            std::thread::sleep(Duration::from_millis(60 + 45 * cut as u64));
            world.switch.cut();
            if pull.join().unwrap()["ok"] == true {
                applied_under_cut += 1;
            }
            world.switch.resume();
            std::thread::sleep(Duration::from_millis(150));
        }
    });
    let mut tries = 0;
    let mut last = Value::Null;
    let started = Instant::now();
    while tries < 8 && last["ok"] != true {
        tries += 1;
        last = world.bring_back();
        if last["ok"] != true {
            std::thread::sleep(Duration::from_millis(400));
        }
    }
    let (lost, corrupt) = world.back_diff(&written);
    let torn = files_below(&world.local).iter().filter(|path| path.contains(".cmux-tmp")).count();
    row(json!({
        "scenario": "cuts_back", "cuts": CUTS, "files": written.len(),
        "applied_under_cut": applied_under_cut, "tries_after": tries,
        "back_ok": last["ok"], "back_ms_after": started.elapsed().as_millis(),
        "lost": lost, "corrupt": corrupt, "torn": torn,
    }));
    assert_eq!(last["ok"], true, "cuts_back: bring back never applied: {last}");
    assert_eq!((lost, corrupt, torn), (0, 0, 0), "cuts_back");
}

/// The Mac is unreachable for a while mid-sync.
fn offline() {
    let megabytes = env_u64("MOVE_BENCH_DURESS_MB", 96);
    let seconds = env_u64("MOVE_BENCH_OFFLINE_S", 30);
    let mut world = World::new(|at| plain_folder(at, megabytes, 0x0FF11E));
    let answer = world.push(true);
    assert_eq!(answer["mode"], "projected", "{answer}");
    let name = name_of(&answer);
    world.first_read();
    std::thread::sleep(Duration::from_millis(500));
    world.switch.cut();
    let gone = Instant::now();
    // The last file of the listing: the copy, which walks in order, has not reached it.
    let far =
        files_below(&world.local).into_iter().rev().find(|path| path.starts_with("data/")).unwrap();
    let read_started = Instant::now();
    let read = std::fs::read(world.remote.join(&far));
    let read_ms = read_started.elapsed().as_millis();
    let read_error = read.as_ref().err().map(ToString::to_string);
    std::thread::sleep(Duration::from_secs(seconds).saturating_sub(gone.elapsed()));
    let while_gone = world.status_over(&world.inside, &name);
    world.switch.resume();
    let back = Instant::now();
    let synced = world.synced(&name, Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 180)));
    let resumed_ms = synced.map(|_| back.elapsed().as_millis());
    let diff = compare(&world.local, &world.remote);
    row(json!({
        "scenario": "offline", "offline_s": seconds, "megabytes": megabytes,
        "read_failed": read.is_err(), "read_ms": read_ms, "read_error": read_error,
        "status_while_gone": {"paused": while_gone["paused"], "done": while_gone["done"],
            "held_bytes": while_gone["held_bytes"], "bytes": while_gone["bytes"]},
        "synced_after_back_ms": resumed_ms,
        "files": diff.files, "lost": diff.lost, "corrupt": diff.corrupt, "leaked": diff.leaked,
    }));
    assert!(read.is_err(), "offline: a read of a file not synced yet answered with the Mac gone");
    // The link's drop grace (20 s) and the read's own retries: about 35 s, never the whole absence.
    assert!(read_ms < 60_000, "offline: the read took {read_ms} ms to fail");
    assert_eq!(while_gone["paused"], "away", "offline: the status does not say the Mac is away");
    assert_eq!((diff.lost, diff.corrupt, diff.leaked), (0, 0, 0), "offline: {diff:?}");
    assert!(synced.is_some(), "offline: the sync did not finish once the Mac was back");
}

fn scenarios() {
    let wait = Duration::from_secs(env_u64("MOVE_BENCH_WAIT_S", 180));
    let chosen = std::env::var("MOVE_BENCH")
        .unwrap_or_else(|_| "small,nongit,cuts_up,cuts_back,offline".into());
    for scenario in chosen.split(',').map(str::trim).filter(|name| !name.is_empty()) {
        match scenario {
            "small" => timed("small", &small_repo, wait),
            "nongit" => {
                let megabytes = env_u64("MOVE_BENCH_NONGIT_MB", 48);
                timed("nongit", &|at| plain_folder(at, megabytes, 0xF01DE4), wait);
            }
            "big" => {
                let source = std::env::var("MOVE_BENCH_BIG_REPO")
                    .expect("MOVE_BENCH_BIG_REPO names the repository to clone");
                timed("big", &|at| big_repo(at, &source), wait);
            }
            "cuts_up" => cuts_up(),
            "cuts_back" => cuts_back(),
            "offline" => offline(),
            other => panic!("MOVE_BENCH: no scenario named {other}"),
        }
    }
}

/// Runs the scenarios in a process of its own, whose machine keeps its state in a folder of its
/// own (`CMUX_TUI_STATE_DIR`), so no run reads another's content store.
#[test]
fn move_to_cloud_and_back_end_to_end_and_under_duress() {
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
            "{}::move_to_cloud_and_back_end_to_end_and_under_duress",
            module_path!().split_once("::").map_or(module_path!(), |(_, module)| module)
        ))
        .status()
        .unwrap();
    assert!(status.success(), "the move bench failed: see its rows and panics above");
}
