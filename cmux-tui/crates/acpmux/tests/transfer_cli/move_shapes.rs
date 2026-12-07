//! The move's own harness: one chat per folder shape, moved to the other machine and back by the
//! real CLI, each hop's stage times printed (`session move --json` `stagesMs`, `frozenMs`).
//! Leo, 2026-12-01: "do we have a build or whatever ready for move to cloud and back and whatnot
//! and the speed for that?"; "i think it should be able to go faster end to end".
//!
//! Two real daemons, each the other's ssh peer `target` (the stand-in `ssh` of `session_move.rs`;
//! the folder scripts a move sends its target run here under that target's home). The shapes:
//!
//! - `plain`: a small folder that is no git checkout (its files go as a pack);
//! - `dirty`: a clone of a repository with an origin, with an uncommitted edit and two untracked
//!   files (carried by default);
//! - `no-origin`: a repository with commits and no origin, dirty the same way (its branches go as
//!   a bundle).
//!
//! Each hop prints `MOVESHAPE shape=… dir=there|back run=N ok=… wall_ms=… frozen_ms=… stages=…`,
//! and the run ends with `MOVESHAPES ok=K/N`. `MOVE_SHAPES_RUNS` (default 1) round trips per
//! shape, `MOVE_SHAPES_MB` (default 1) megabytes of committed (or plain) files in each folder:
//!
//! ```text
//! MOVE_SHAPES_RUNS=3 MOVE_SHAPES_MB=64 cargo test -p acpmux --release --test transfer_cli \
//!   move_shapes -- --nocapture
//! ```
use super::session_move::prompt;
use super::*;
use std::process::Command;
use std::time::Instant;

const GITHUB: &str = "https://github.com/shapes/project.git";

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("nice")
        .args(["-n", "19", "git"])
        .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"])
        .args(args)
        .current_dir(dir)
        .output()
        .expect("git");
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).into_owned()
}

fn env_number(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

/// `mb` megabytes that do not compress, in 1 MiB files under `dir/data`.
fn payload(dir: &Path, mb: usize) {
    let data = dir.join("data");
    std::fs::create_dir_all(&data).unwrap();
    let mut state = 0x9e37_79b9_7f4a_7c15_u64;
    for file in 0..mb {
        let mut bytes = Vec::with_capacity(1 << 20);
        while bytes.len() < 1 << 20 {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            bytes.extend_from_slice(&state.to_le_bytes());
        }
        std::fs::write(data.join(format!("{file}.bin")), bytes).unwrap();
    }
}

/// The three uncommitted changes of a dirty checkout: one tracked edit, two untracked files.
fn dirty(cwd: &Path) {
    std::fs::write(cwd.join("README.md"), "base\nedited, not committed\n").unwrap();
    std::fs::write(cwd.join("new-a.txt"), "untracked a\n").unwrap();
    std::fs::write(cwd.join("new-b.txt"), "untracked b\n").unwrap();
}

/// What a moved folder of `shape` must hold: `(file, its text)`.
fn expected(shape: &str) -> Vec<(&'static str, &'static str)> {
    match shape {
        "plain" => vec![("notes.txt", "plain notes\n")],
        _ => vec![
            ("README.md", "base\nedited, not committed\n"),
            ("new-a.txt", "untracked a\n"),
            ("new-b.txt", "untracked b\n"),
            ("target/nested/sentinel", "registered lane data\n"),
        ],
    }
}

/// The chat's folder of `shape` under `home`; `scratch` holds the bare origin.
fn folder(shape: &str, home: &Path, scratch: &Path, mb: usize) -> PathBuf {
    let cwd = home.join("project");
    match shape {
        "plain" => {
            std::fs::create_dir(&cwd).unwrap();
            std::fs::write(cwd.join("notes.txt"), "plain notes\n").unwrap();
            payload(&cwd, mb);
        }
        "dirty" => {
            let origin = scratch.join("origin.git");
            git(scratch, &["init", "--bare", origin.to_str().unwrap()]);
            git(scratch, &["clone", origin.to_str().unwrap(), cwd.to_str().unwrap()]);
            git(&cwd, &["remote", "set-url", "origin", GITHUB]);
            git(&cwd, &["config", &format!("url.{}.pushInsteadOf", origin.display()), GITHUB]);
            git(&cwd, &["checkout", "-b", "work"]);
            std::fs::write(cwd.join("README.md"), "base\n").unwrap();
            payload(&cwd, mb);
            git(&cwd, &["add", "-A"]);
            git(&cwd, &["commit", "-m", "base"]);
            git(&cwd, &["push", "-u", "origin", "work"]);
            dirty(&cwd);
        }
        "no-origin" => {
            std::fs::create_dir(&cwd).unwrap();
            git(&cwd, &["init"]);
            std::fs::write(cwd.join("README.md"), "base\n").unwrap();
            payload(&cwd, mb);
            git(&cwd, &["add", "-A"]);
            git(&cwd, &["commit", "-m", "base"]);
            dirty(&cwd);
        }
        other => panic!("no shape {other}"),
    }
    if shape != "plain" {
        std::fs::create_dir_all(cwd.join(".cmux")).unwrap();
        std::fs::create_dir_all(cwd.join("target/nested")).unwrap();
        std::fs::write(cwd.join(".cmux/lane-data.json"), br#"["target"]"#).unwrap();
        std::fs::write(cwd.join("target/nested/sentinel"), "registered lane data\n").unwrap();
    }
    cwd
}

/// An ssh in front of `from`'s stand-in one: the link's own commands go to it; a folder script
/// the move sends its target runs here under bash with the target's home, and clones of
/// [`GITHUB`] fetch the bare origin.
fn ssh_shim(from: &Daemon, to: &Daemon, scratch: &Path, tag: &str) -> PathBuf {
    ssh_shim_after(from, to, scratch, tag, None)
}

/// [`ssh_shim`] that, with `after` (a bash script), runs it once each folder script the move
/// sends has finished (the first six), and logs each call to `scratch/calls-TAG`: the source
/// changes while the move runs, as an agent still working would change it.
fn ssh_shim_after(
    from: &Daemon,
    to: &Daemon,
    scratch: &Path,
    tag: &str,
    after: Option<&Path>,
) -> PathBuf {
    let shim = scratch.join(format!("shim-{tag}"));
    std::fs::create_dir_all(&shim).unwrap();
    let script = format!(
        r#"#!/usr/bin/env python3
import os, sys
orig = {orig}
args = sys.argv[1:]
cmd = args[-1] if args else ''
known = ('-L' in args or '-W' in args or '-N' in args or '-O' in args
         or 'acpmux daemon status --json' in cmd or 'cat ~/.acpmux/config.json' in cmd)
if known:
    os.execv(orig, [orig] + args)
os.environ.update({{'HOME': {home}, 'GIT_CONFIG_COUNT': '1', 'GIT_CONFIG_KEY_0': {key},
                   'GIT_CONFIG_VALUE_0': {github}}})
import subprocess
hook = {hook}
log = {log}
done = subprocess.run(['bash', '-c', cmd]).returncode
with open(log, 'a') as f:
    f.write('call\n')
n = sum(1 for _ in open(log))
if hook and n <= 6:
    subprocess.run(['bash', hook, str(n)])
    with open(log, 'a') as f:
        f.write('hook %d\n' % n)
sys.exit(done)
"#,
        orig = json!(from.home.join("bin").join("ssh")),
        hook = json!(after.map(|p| p.display().to_string()).unwrap_or_default()),
        log = json!(scratch.join(format!("calls-{tag}")).display().to_string()),
        home = json!(to.home),
        // `file://`: the clone goes through git's pack transport, as one from a remote does (a
        // plain path is hardlinked).
        key = json!(format!("url.file://{}.insteadOf", scratch.join("origin.git").display())),
        github = json!(GITHUB),
    );
    let path = shim.join("ssh");
    std::fs::write(&path, script).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    shim
}

/// One hop's result: the receipt's row, how long the CLI ran, and why it failed (if it did).
struct Hop {
    wall_ms: u128,
    row: Value,
    error: Option<String>,
}

async fn hop(from: &Daemon, shim: &Path, scratch: &Path, id: &str, shape: &str) -> Hop {
    let mut rpc = Rpc::connect(&from.socket).await;
    let before = rpc.call("_acpmux/info", json!({"sessionId": id})).await;
    let source_cwd = PathBuf::from(before["cwd"].as_str().expect("source cwd"));
    drop(rpc);
    let mut command = daemon_env::tokio_command(&from.home, daemon_env::Agents::Deny);
    command.args(["--json", "session", "move", id, "--machine", "target"]);
    command
        .env(
            "PATH",
            format!(
                "{}:{}:{}",
                shim.display(),
                from.home.join("bin").display(),
                daemon_env::bare_path(&[])
            ),
        )
        .env("HOME", &from.home)
        .env("ACPMUX_HOME", &from.home)
        .env("ACPMUX_SOCKET", &from.socket)
        // The checkout a move made on the way there pushes to the bare origin on the way back.
        .env("GIT_CONFIG_COUNT", "1")
        .env(
            "GIT_CONFIG_KEY_0",
            format!("url.{}.pushInsteadOf", scratch.join("origin.git").display()),
        )
        .env("GIT_CONFIG_VALUE_0", GITHUB)
        .kill_on_drop(true);
    let started = Instant::now();
    let out = tokio::time::timeout(Duration::from_secs(300), command.output()).await;
    let wall_ms = started.elapsed().as_millis();
    let Ok(out) = out else {
        return Hop { wall_ms, row: Value::Null, error: Some("no answer in 300 s".into()) };
    };
    let out = out.expect("run session move");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let receipt = stdout
        .lines()
        .find_map(|line| serde_json::from_str::<Value>(line).ok().filter(|v| v["moves"].is_array()))
        .or_else(|| serde_json::from_str::<Value>(&stdout).ok())
        .unwrap_or(Value::Null);
    let row = receipt["moves"][0].clone();
    if row["moved"] == true {
        assert_eq!(row["receipt"]["schema"], "move-receipt/1", "{row}");
        assert_eq!(row["receipt"]["outcome"], "moved", "{row}");
        assert_eq!(row["receipt"]["source_retained"], false, "{row}");
        assert!(!source_cwd.exists(), "source checkout remains: {}: {row}", source_cwd.display());
        assert!(row["receipt"]["readback"].is_object(), "{row}");
        if shape != "plain" {
            assert!(row["receipt"]["bytes_copied"].as_u64().unwrap() > 0, "{row}");
            assert_eq!(row["receipt"]["lane_data"], json!(["target"]));
        }
    }
    let error = if out.status.success() && row["moved"] == true {
        None
    } else {
        let said = row["error"].as_str().map(str::to_owned).unwrap_or_else(|| {
            let err = String::from_utf8_lossy(&out.stderr);
            err.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("no reason").to_owned()
        });
        Some(said)
    };
    Hop { wall_ms, row, error }
}

/// Why the folder the chat got on `to` is not the one it left (`None`: it is).
async fn arrived_wrong(to: &Daemon, id: &str, shape: &str) -> Option<String> {
    let mut rpc = Rpc::connect(&to.socket).await;
    let info = rpc.call("_acpmux/info", json!({"sessionId": id})).await;
    let Some(cwd) = info["cwd"].as_str().map(PathBuf::from) else {
        return Some(format!("the chat has no folder there: {info}"));
    };
    for (file, text) in expected(shape) {
        match std::fs::read_to_string(cwd.join(file)) {
            Ok(found) if found == text => {}
            Ok(found) => return Some(format!("{file} in {} reads {found:?}", cwd.display())),
            Err(error) => return Some(format!("{file} in {}: {error}", cwd.display())),
        }
    }
    None
}

#[tokio::test]
async fn move_shapes_there_and_back_with_stage_times() {
    let runs = env_number("MOVE_SHAPES_RUNS", 1);
    let mb = env_number("MOVE_SHAPES_MB", 1);
    let (mut ok, mut total) = (0, 0);
    let mut failures = Vec::new();
    for (index, shape) in ["plain", "dirty", "no-origin"].into_iter().enumerate() {
        let scratch = tempfile::tempdir().unwrap();
        let (a, b) = (format!("shp{index}a"), format!("shp{index}b"));
        let first = Daemon::spawn(&a, Some(Daemon::place(&b)), json!({})).await;
        let second = Daemon::spawn(&b, Some(Daemon::place(&a)), json!({})).await;
        let sides = [first, second];
        let shims = [
            ssh_shim(&sides[0], &sides[1], scratch.path(), "a"),
            ssh_shim(&sides[1], &sides[0], scratch.path(), "b"),
        ];
        let cwd = folder(shape, &sides[0].home, scratch.path(), mb);
        let mut here = Rpc::connect(&sides[0].socket).await;
        let made = here.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
        let id = made["sessionId"].as_str().unwrap().to_owned();
        here.call("session/prompt", prompt(&id, "p-hi", "hi")).await;
        'runs: for run in 1..=runs {
            for (dir, from, to) in [("there", 0, 1), ("back", 1, 0)] {
                total += 1;
                let done = hop(&sides[from], &shims[from], scratch.path(), &id, shape).await;
                let error = match done.error {
                    Some(error) => Some(error),
                    None => arrived_wrong(&sides[to], &id, shape).await,
                };
                println!(
                    "MOVESHAPE shape={shape} dir={dir} run={run} ok={} wall_ms={} frozen_ms={} stages={}{}",
                    error.is_none(),
                    done.wall_ms,
                    done.row["frozenMs"],
                    done.row["stagesMs"],
                    error.as_ref().map(|e| format!(" error={e:?}")).unwrap_or_default(),
                );
                match error {
                    None => ok += 1,
                    Some(error) => {
                        failures.push(format!("{shape} {dir} run {run}: {error}"));
                        // The chat is wherever the failed hop left it: this shape's runs end.
                        break 'runs;
                    }
                }
            }
        }
    }
    println!("MOVESHAPES ok={ok}/{total} runs={runs} mb={mb}");
    assert!(failures.is_empty(), "moves that failed: {failures:#?}");
}

/// A change to the source folder that lands between the stage and the freeze reaches the target:
/// the folder made there before the freeze is brought up to date in place (a plain folder's new
/// file, a checkout's new commit with and without an origin). `late-1.txt` is made right after
/// the first folder script the move sends, and again after each later one, so the last stage
/// script is followed by a change too.
#[tokio::test]
async fn move_source_changes_between_staging_and_freeze_reach_the_target() {
    let mut failures = Vec::new();
    for (index, shape) in ["plain", "dirty", "no-origin"].into_iter().enumerate() {
        let scratch = tempfile::tempdir().unwrap();
        let (a, b) = (format!("lat{index}a"), format!("lat{index}b"));
        let first = Daemon::spawn(&a, Some(Daemon::place(&b)), json!({})).await;
        let second = Daemon::spawn(&b, Some(Daemon::place(&a)), json!({})).await;
        let cwd = folder(shape, &first.home, scratch.path(), 1);
        let hook = scratch.path().join("late.sh");
        let commit = if shape == "plain" {
            String::new()
        } else {
            "git -c user.name=t -c user.email=t@t add late-$1.txt \
             && git -c user.name=t -c user.email=t@t commit -q -m late-$1 -- late-$1.txt"
                .to_owned()
        };
        std::fs::write(
            &hook,
            format!("set -e\ncd '{}'\necho late > late-$1.txt\n{commit}\n", cwd.display()),
        )
        .unwrap();
        let shim = ssh_shim_after(&first, &second, scratch.path(), "a", Some(&hook));
        let mut here = Rpc::connect(&first.socket).await;
        let made = here.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
        let id = made["sessionId"].as_str().unwrap().to_owned();
        here.call("session/prompt", prompt(&id, "p-hi", "hi")).await;
        let done = hop(&first, &shim, scratch.path(), &id, shape).await;
        let calls = std::fs::read_to_string(scratch.path().join("calls-a")).unwrap_or_default();
        let hooks = calls.lines().filter(|l| l.starts_with("hook")).count();
        let error = match done.error {
            Some(error) => Some(error),
            None if hooks == 0 => Some("the source never changed during the move".to_owned()),
            None => {
                let mut rpc = Rpc::connect(&second.socket).await;
                let info = rpc.call("_acpmux/info", json!({"sessionId": id})).await;
                let there = info["cwd"].as_str().map(PathBuf::from);
                match there {
                    None => Some(format!("the chat has no folder there: {info}")),
                    Some(there) => match std::fs::read_to_string(there.join("late-1.txt")) {
                        Ok(text) if text == "late\n" => arrived_wrong(&second, &id, shape).await,
                        other => Some(format!("late-1.txt in {}: {other:?}", there.display())),
                    },
                }
            }
        };
        println!("MOVELATE shape={shape} hooks={hooks} ok={}", error.is_none());
        if let Some(error) = error {
            failures.push(format!("{shape}: {error}"));
        }
    }
    assert!(failures.is_empty(), "changes made during the move that did not arrive: {failures:#?}");
}
