//! Move to Cloud and Bring Back Local, cancelled and resumed every which way (Leo, 2026-12-03:
//! "Make sure move to cloud and back is good and test it as thoroughly as you can cancelling it
//! resuming it in between every which way. This will form the other basis for autocloud.").
//!
//! Two real daemons, each the other's ssh peer `target` (the stand-in `ssh` of `session_move.rs`,
//! behind a shim that can stall or drop a named step of the move), and the stand-in `cmux` of
//! `place_duress.rs` for the Cloud steps. The chat lives on the holder: the Mac (to Cloud) or
//! the Cloud machine (bring back local). A cell is one direction x cancel point x what the
//! person does after x harness x folder:
//!
//! * points: `create` (the fresh machine starting; to Cloud only), `sync` (the folder's bulk copy
//!   on the target, the chat still running here), `carry` (the chat frozen, its changes carried),
//!   `landed` (the move ended: the agent starts there and the first reply is asked at once),
//!   `srcdie` (the holder's daemon killed mid-copy and started again: it takes the move up and
//!   it lands), `netdrop` (the link drops
//!   mid-copy);
//! * after: `resume` (the same ask again at once, while the cancel unwinds), `retry` (the same
//!   ask once the failure is read), `other` (Undo, the way back);
//! * the cancel is `_acpmux/place_cancel`; a point the chat is frozen at or past says why it
//!   cannot stop and the move lands.
//!
//! Each cell checks: history kept (no record lost or doubled on the machine that holds the chat),
//! the reply after comes from that machine, no Cloud machine left running with no chat (`vm new`
//! against `pause-machine`), the chat open on exactly one daemon, uncommitted work intact, and a
//! state the UI can show truthfully (`place_get` not `moving` once ended, the failure says why).
//! Every cell prints `MATRIX <direction> <point> <after> <harness> <folder> green|red: why`; a
//! test collects its red cells and asserts at the end.
use super::place_duress::{
    GITHUB, calls, die_and_restart, fake_cmux, git, moved_lines, repo, tally as raw_tally, verbs,
    wait_closed,
};
use super::session_move::prompt;
use super::*;
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Dir {
    Cloud,
    Local,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Point {
    Create,
    Sync,
    Carry,
    Landed,
    SrcDie,
    NetDrop,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum After {
    Resume,
    Retry,
    Other,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Folder {
    Repo,
    Worktree,
    Submodule,
    Plain,
}

#[derive(Clone, Copy, Debug)]
struct Cell {
    dir: Dir,
    point: Point,
    after: After,
    harness: &'static str,
    folder: Folder,
}

impl Cell {
    fn name(&self) -> String {
        let dir = if self.dir == Dir::Cloud { "to-cloud" } else { "bring-back" };
        let f = format!("{:?}", self.folder).to_lowercase();
        let (p, a) = (format!("{:?}", self.point).to_lowercase(), format!("{:?}", self.after));
        format!("{dir} {p} {} {} {f}", a.to_lowercase(), self.harness)
    }
    /// The move ends on the target whatever is asked at this point: only once it landed. Before
    /// the cut-over (the copy, the carry: the chat frozen, the bundle not all read) a Cancel
    /// gives the chat back here.
    /// A holder's daemon killed mid-copy (the app or the machine quit) takes the move up again
    /// as it starts, so it lands too.
    fn lands(&self) -> bool {
        matches!(self.point, Point::Landed | Point::SrcDie)
    }
}

fn harness_env(harness: &str) -> Value {
    if harness == "codex" {
        json!({"FAKE_PICKER": "1", "FAKE_PICKER_MODES": "1", "FAKE_MODELS": "gpt-a,opus"})
    } else {
        json!({"FAKE_PICKER": "1", "FAKE_PICKER_MODES": "claude"})
    }
}

/// `ssh` in front of the stand-in one. As `place_duress.rs`'s shim (a command it does not know
/// runs here under bash, as the target would), and a one-shot hook per named step of the move:
/// `hooks/<step>.hook` holds seconds to stall or `fail` (the link drops); `<step>.started` is
/// made when the step is reached. Steps: `sync` (the folder made on the target), `carry` (the
/// changes applied there, the chat frozen). `ssh.log` keeps every command it ran.
fn shim(dir: &Path, name: &str, home: &Path, hooks: &Path) -> PathBuf {
    let shim = dir.join(format!("shim-{name}"));
    std::fs::create_dir_all(&shim).unwrap();
    let script = format!(
        r#"#!/usr/bin/env python3
import os, sys, time
orig = {orig}
hooks = {hooks}
args = sys.argv[1:]
PLAIN = 'read -r d || exit 2; mkdir -p -- "$d"'
cmd = args[-1] if args else ''
known = ('-L' in args or '-W' in args or '-N' in args or '-O' in args or 'acpmux daemon status --json' in cmd
         or 'cat ~/.acpmux/config.json' in cmd or PLAIN in cmd)
if cmd and not any(f in args for f in ('-W', '-N', '-O', '-f')):
    with open(os.path.join(hooks, 'ssh.log'), 'a') as f:
        f.write(cmd[:200].replace('\n', ' ') + '\n')
step = None
if 'worktree add' in cmd or 'read -r repo; read -r branch' in cmd or PLAIN in cmd or 'tar -xzf "$b" -C "$d"' in cmd:
    step = 'sync'
elif 'the new worktree is at' in cmd:
    step = 'carry'
hook = os.path.join(hooks, (step or 'none') + '.hook')
if step and os.path.exists(hook):
    spec = open(hook).read().strip()
    try:
        os.remove(hook)
    except OSError:
        pass
    open(os.path.join(hooks, step + '.started'), 'w').write('1')
    if spec == 'fail':
        sys.stderr.write('ssh: connect to host target port 22: Network is unreachable\n')
        sys.exit(255)
    time.sleep(float(spec))
if known:
    os.execv(orig, [orig] + args)
os.environ.update({{'GIT_CONFIG_COUNT': '2', 'GIT_CONFIG_KEY_0': {key}, 'GIT_CONFIG_VALUE_0': {github},
                   'GIT_CONFIG_KEY_1': 'protocol.file.allow', 'GIT_CONFIG_VALUE_1': 'always'}})
os.execvp('bash', ['bash', '-c', cmd])
"#,
        orig = json!(home.join("bin").join("ssh")),
        hooks = json!(hooks),
        key = json!(format!("url.{}.insteadOf", dir.join("origin.git").display())),
        github = json!(GITHUB),
    );
    let path = shim.join("ssh");
    std::fs::write(&path, script).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    shim
}

/// What the folder holds, uncommitted work included: every file but git's own, by path.
fn snapshot(cwd: &Path) -> BTreeMap<String, String> {
    fn walk(root: &Path, dir: &Path, out: &mut BTreeMap<String, String>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if name == ".git" {
                continue;
            }
            if path.is_dir() {
                walk(root, &path, out);
            } else {
                let rel = path.strip_prefix(root).unwrap().to_string_lossy().into_owned();
                out.insert(rel, std::fs::read_to_string(&path).unwrap_or_default());
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(cwd, cwd, &mut out);
    out
}

/// The chat's folder in the shape `folder` names, with uncommitted work in it.
fn make_folder(folder: Folder, scratch: &Path, cwd: &Path) {
    match folder {
        Folder::Repo => repo(scratch, cwd),
        Folder::Plain => {
            std::fs::create_dir_all(cwd.join("src")).unwrap();
            std::fs::write(cwd.join("README.md"), "base\nedited, not committed\n").unwrap();
            std::fs::write(cwd.join("src/a.txt"), "plain a\n").unwrap();
            std::fs::write(cwd.join("new-b.txt"), "plain b\n").unwrap();
        }
        Folder::Worktree => {
            let base = scratch.join("base");
            repo(scratch, &base);
            git(&base, &["checkout", "--", "README.md"]);
            git(&base, &["worktree", "add", "-b", "wt", cwd.to_str().unwrap()]);
            std::fs::write(cwd.join("README.md"), "base\nedited, not committed\n").unwrap();
            std::fs::write(cwd.join("new-a.txt"), "untracked a\n").unwrap();
            std::fs::write(cwd.join("new-b.txt"), "untracked b\n").unwrap();
        }
        Folder::Submodule => {
            repo(scratch, cwd);
            let sub = scratch.join("sub");
            std::fs::create_dir_all(&sub).unwrap();
            git(&sub, &["init"]);
            std::fs::write(sub.join("lib.txt"), "lib\n").unwrap();
            git(&sub, &["add", "lib.txt"]);
            git(&sub, &["commit", "-m", "lib"]);
            git(
                cwd,
                &[
                    "-c",
                    "protocol.file.allow=always",
                    "submodule",
                    "add",
                    sub.to_str().unwrap(),
                    "libs/sub",
                ],
            );
            git(cwd, &["commit", "-m", "sub", "--", ".gitmodules", "libs/sub"]);
            git(cwd, &["push", "origin", "work"]);
        }
    }
}

struct Rig {
    scratch: daemon_env::Scratch,
    holder: Daemon,
    other: Daemon,
    holder_vars: Vec<(String, String)>,
    hooks: PathBuf,
    cwd: PathBuf,
    cell: Cell,
}

fn vars_of(cmux: &str, key: &str, shim: &Path, home: &Path) -> Vec<(String, String)> {
    let path = format!("{}:{}/bin:{}", shim.display(), home.display(), daemon_env::bare_path(&[]));
    [
        ("CMUX_BIN", cmux.to_owned()),
        ("GIT_CONFIG_COUNT", "1".to_owned()),
        ("GIT_CONFIG_KEY_0", key.to_owned()),
        ("GIT_CONFIG_VALUE_0", GITHUB.to_owned()),
        ("PATH", path),
    ]
    .map(|(k, v)| (k.to_owned(), v))
    .to_vec()
}

fn borrowed(vars: &[(String, String)]) -> Vec<(&str, &str)> {
    vars.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect()
}

async fn rig(cell: Cell, n: usize) -> Rig {
    let scratch = daemon_env::Scratch::new(&format!("pcm{n}"));
    let hooks = scratch.path().join("hooks");
    std::fs::create_dir_all(&hooks).unwrap();
    let (lt, ct) = (format!("pm{n}l"), format!("pm{n}c"));
    let ((lhome, _), (chome, _)) = (Daemon::place(&lt), Daemon::place(&ct));
    let (lshim, cshim) =
        (shim(scratch.path(), "l", &lhome, &hooks), shim(scratch.path(), "c", &chome, &hooks));
    let vm_delay = if cell.point == Point::Create { 14.0 } else { 1.0 };
    let mode = if cell.folder == Folder::Plain { "ok" } else { "carry" };
    let cmux = fake_cmux(scratch.path(), &chome.join("arrived"), &lshim, vm_delay, mode);
    let cmux = cmux.to_str().unwrap().to_owned();
    let key = format!("url.{}.pushInsteadOf", scratch.path().join("origin.git").display());
    let (lvars, cvars) =
        (vars_of(&cmux, &key, &lshim, &lhome), vars_of(&cmux, &key, &cshim, &chome));
    let env = harness_env(cell.harness);
    let local = Daemon::spawn_full(
        &lt,
        Some(Daemon::place(&ct)),
        env.clone(),
        "fake",
        false,
        None,
        &borrowed(&lvars),
        "approve-all",
    )
    .await;
    let cloud = Daemon::spawn_full(
        &ct,
        Some(Daemon::place(&lt)),
        env,
        "fake",
        false,
        None,
        &borrowed(&cvars),
        "approve-all",
    )
    .await;
    let (holder, other, holder_vars) = match cell.dir {
        Dir::Cloud => (local, cloud, lvars),
        Dir::Local => (cloud, local, cvars),
    };
    let cwd = holder.home.join("project");
    make_folder(cell.folder, scratch.path(), &cwd);
    Rig { scratch, holder, other, holder_vars, hooks, cwd, cell }
}

impl Rig {
    fn place(&self) -> Value {
        match self.cell.dir {
            Dir::Cloud => json!({"mode": "cloud"}),
            Dir::Local => {
                let mut p = json!({"mode": "machine", "machine": "target"});
                if self.cell.folder == Folder::Plain {
                    p["cwd"] = json!(self.other.home.join("arrived"));
                }
                p
            }
        }
    }

    async fn ask(&self, rpc: &mut Rpc, id: &str) -> Value {
        rpc.call(
            "_acpmux/place_set",
            json!({"sessionId": id, "place": self.place(), "confirm": true}),
        )
        .await
    }

    fn hook(&self, step: &str, spec: &str) {
        std::fs::write(self.hooks.join(format!("{step}.hook")), spec).unwrap();
    }

    async fn reached(&self, what: &str, limit: u64) -> bool {
        let deadline = Instant::now() + Duration::from_secs(limit);
        loop {
            let hit = match what {
                "vm new" => verbs(self.scratch.path()).iter().any(|v| v == "vm new"),
                step => self.hooks.join(format!("{step}.started")).exists(),
            };
            if hit {
                return true;
            }
            if Instant::now() > deadline {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    fn count(&self, verb: &str) -> usize {
        verbs(self.scratch.path()).iter().filter(|v| *v == verb).count()
    }
}

/// The conversation the chat holds: what was said and answered, not the move's bookkeeping lines.
async fn tally(rpc: &mut Rpc, id: &str) -> BTreeMap<String, usize> {
    let mut t = raw_tally(rpc, id).await;
    t.retain(|k, _| k.starts_with("in/"));
    t
}

async fn status_on(rpc: &mut Rpc, id: &str) -> Option<String> {
    rpc.try_call("_acpmux/info", json!({"sessionId": id}))
        .await
        .ok()
        .and_then(|v| v["status"].as_str().map(str::to_owned))
}

async fn open_on(rpc: &mut Rpc, id: &str) -> bool {
    status_on(rpc, id).await.is_some_and(|s| s != "closed")
}

/// The chat's place state until it is no longer a move in flight.
async fn settle(rpc: &mut Rpc, id: &str, limit: u64) -> Value {
    let deadline = Instant::now() + Duration::from_secs(limit);
    loop {
        let got = rpc.call("_acpmux/place_get", json!({"sessionId": id})).await;
        if !matches!(got["state"].as_str(), Some("moving" | "after_turn"))
            || Instant::now() > deadline
        {
            return got;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

/// The same ask again at once, as a person pressing the control while the cancel unwinds: a
/// refusal that the chat is moving still is waited out; anything else is the answer.
async fn ask_again(rig: &Rig, rpc: &mut Rpc, id: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(40);
    loop {
        let set = rig.ask(rpc, id).await;
        let busy = set["state"] == "refused"
            && set["reason"].as_str().is_some_and(|r| r.contains("already moving"));
        if !busy || Instant::now() > deadline {
            return set;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

async fn reply(rpc: &mut Rpc, id: &str, tag: &str) -> Result<(), String> {
    match rpc.try_call("session/prompt", prompt(id, tag, "are you there")).await {
        Ok(r) if r["stopReason"] == "end_turn" => Ok(()),
        Ok(r) => Err(format!("the reply ended {r}")),
        Err(e) => Err(format!("no reply: {e}")),
    }
}

fn snap_diff(a: &BTreeMap<String, String>, b: &BTreeMap<String, String>) -> String {
    let mut out = Vec::new();
    for (k, v) in a {
        match b.get(k) {
            None => out.push(format!("missing {k}")),
            Some(w) if w != v => out.push(format!("differs {k}")),
            _ => {}
        }
    }
    for k in b.keys().filter(|k| !a.contains_key(*k)) {
        out.push(format!("extra {k}"));
    }
    out.join(", ")
}

/// Work missing on the target: red for every folder shape (a plain folder's files go into the
/// folder the move names; a submodule is checked out in the new worktree).
fn work_gap(say: &mut impl FnMut(String), what: String) {
    say(format!("uncommitted work changed on the target: {what}"));
}

fn diff(a: &BTreeMap<String, usize>, b: &BTreeMap<String, usize>) -> String {
    format!("{a:?} vs {b:?}")
}

/// One cell: Ok, or every way it was red.
async fn cell(c: Cell, n: usize) -> Result<(), String> {
    let mut bad = String::new();
    let mut say = |s: String| {
        let _ = write!(bad, "{s}; ");
    };
    let mut rig = rig(c, n).await;
    let mut src = Rpc::connect(&rig.holder.socket).await;
    let mut dst = Rpc::connect(&rig.other.socket).await;
    let made = src.call("session/new", json!({"cwd": rig.cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    src.call("session/prompt", prompt(&id, "p-1", "first message")).await;
    src.call("session/prompt", prompt(&id, "p-2", "second message")).await;
    let before = tally(&mut src, &id).await;
    let snap = snapshot(&rig.cwd);
    match c.point {
        Point::Sync => rig.hook("sync", "14"),
        Point::Carry => rig.hook("carry", "14"),
        Point::SrcDie => rig.hook("sync", "40"),
        Point::NetDrop => rig.hook("sync", "fail"),
        Point::Create | Point::Landed => {}
    }
    let set = rig.ask(&mut src, &id).await;
    if !matches!(set["state"].as_str(), Some("moving" | "after_turn" | "refused")) {
        say(format!("the ask answered {set}"));
    }
    let mut asked_cancel = false;
    match c.point {
        Point::Create | Point::Sync | Point::Carry => {
            // Every point before the cut-over takes the Cancel, the chat frozen or not.
            let (at, limit) = match c.point {
                Point::Create => ("vm new", 30),
                Point::Sync => ("sync", 30),
                _ => ("carry", 40),
            };
            if !rig.reached(at, limit).await {
                say(format!("the move never reached {at}"));
            } else {
                let got = src.call("_acpmux/place_cancel", json!({"sessionId": id})).await;
                asked_cancel = true;
                if !got["reason"].as_str().unwrap_or("").contains("cancelling") {
                    say(format!("the cancel at {at} was not taken: {got}"));
                }
            }
        }
        Point::SrcDie => {
            if !rig.reached("sync", 30).await {
                say("the move never reached the copy".into());
            }
            drop(src);
            let vars = rig.holder_vars.clone();
            die_and_restart(&mut rig.holder, &borrowed(&vars)).await;
            src = Rpc::connect(&rig.holder.socket).await;
            tokio::time::sleep(Duration::from_secs(3)).await;
        }
        Point::NetDrop | Point::Landed => {}
    }
    if c.lands() {
        if wait_closed(&mut src, &id, Duration::from_secs(90)).await.is_none() {
            say("the chat never left the holder".into());
        }
        if c.point == Point::Landed {
            // Past every step: nothing to cancel, and it says so. The first reply is asked at once.
            let got = src.call("_acpmux/place_cancel", json!({"sessionId": id})).await;
            if got["reason"].as_str().is_none()
                || got["reason"] == "cancelling: the chat stays here"
            {
                say(format!("a cancel after the move did not say why it cannot stop: {got}"));
            }
        }
    }
    // A resume asks again while the cancel unwinds; the others read the state first.
    let mut resumed: Option<Value> = None;
    if c.after == After::Resume && !c.lands() {
        resumed = Some(ask_again(&rig, &mut src, &id).await);
    }
    if resumed.is_none() || c.lands() {
        let got = settle(&mut src, &id, 60).await;
        let gone = status_on(&mut src, &id).await.as_deref() == Some("closed");
        if gone != c.lands() {
            say(format!("landed {gone}, expected {}", c.lands()));
        }
        if !c.lands() {
            // The chat never left: open here only, history and work intact, and it says why.
            if open_on(&mut dst, &id).await {
                say("the chat is open on the target too".into());
            }
            let now = tally(&mut src, &id).await;
            if now != before {
                say(format!("history changed: {}", diff(&before, &now)));
            }
            if snapshot(&rig.cwd) != snap {
                say("uncommitted work changed".into());
            }
            if got["state"] != "pinned" || got["reason"].as_str().is_none_or(str::is_empty) {
                say(format!("the state after does not say why: {got}"));
            }
            if asked_cancel && !got["reason"].as_str().unwrap_or("").contains("cancel") {
                say(format!("a cancelled move does not say it was cancelled: {got}"));
            }
            let lines = moved_lines(&mut src, &id).await;
            let failed = lines.iter().filter(|l| l["failed"] == json!(true)).count();
            if failed != 1 {
                say(format!("{failed} failed lines: {lines:?}"));
            }
            if c.dir == Dir::Cloud {
                let (new, paused) = (rig.count("vm new"), rig.count("cloud pause-machine"));
                if new != paused {
                    say(format!("{new} machines made, {paused} paused"));
                }
            }
            if let Err(e) = reply(&mut src, &id, "p-3").await {
                say(format!("the chat does not answer where it is: {e}"));
            }
        }
    }
    let expect = tally(&mut src, &id).await;
    let mut again = resumed;
    match c.after {
        After::Retry if !c.lands() => again = Some(rig.ask(&mut src, &id).await),
        After::Resume | After::Retry => {
            // The move landed already: asking again moves nothing and makes no machine.
            let new = rig.count("vm new");
            let set = rig.ask(&mut src, &id).await;
            if set["state"] == "moving" || set["state"] == "after_turn" {
                say(format!("asked after it landed, it moved again: {set}"));
            }
            if rig.count("vm new") != new {
                say("asked after it landed, a machine was made".into());
            }
        }
        After::Other => {
            let undo = src.call("_acpmux/place_undo", json!({"sessionId": id})).await;
            if !c.lands() {
                if undo["state"] != "refused" || undo["reason"].as_str().is_none() {
                    say(format!("undo of a move that never happened: {undo}"));
                }
                let now = tally(&mut src, &id).await;
                if now.values().sum::<usize>() < expect.values().sum::<usize>() {
                    say("history lost after undo".into());
                }
            } else {
                // The chat is on the target: the way back is asked there.
                let want = json!({"mode": "machine", "machine": "target"});
                let back = dst
                    .call(
                        "_acpmux/place_set",
                        json!({"sessionId": id, "place": want, "confirm": true}),
                    )
                    .await;
                if back["state"] == "refused" {
                    say(format!("the way back was refused: {back}"));
                } else if wait_closed(&mut dst, &id, Duration::from_secs(90)).await.is_none() {
                    say(format!("the chat did not come back: {back}"));
                } else {
                    let home = tally(&mut src, &id).await;
                    if home != expect {
                        say(format!("history after the way back: {}", diff(&expect, &home)));
                    }
                    if !open_on(&mut src, &id).await {
                        say("the chat is not open at home after the way back".into());
                    } else if let Err(e) = reply(&mut src, &id, "p-5").await {
                        say(format!("no reply at home: {e}"));
                    }
                }
            }
        }
    }
    if let Some(set) = &again
        && !c.lands()
    {
        if !matches!(set["state"].as_str(), Some("moving" | "after_turn")) {
            say(format!("the ask again was not taken: {set}"));
        }
        if wait_closed(&mut src, &id, Duration::from_secs(90)).await.is_none() {
            say(format!(
                "the second try never landed; lines {:?}; ssh {:?}",
                moved_lines(&mut src, &id).await,
                std::fs::read_to_string(rig.hooks.join("ssh.log")).unwrap_or_default()
            ));
        } else {
            let there = tally(&mut dst, &id).await;
            if there != expect {
                say(format!("history on the target: {}", diff(&expect, &there)));
            }
            let info = dst.call("_acpmux/info", json!({"sessionId": id})).await;
            if info["status"] == "closed" {
                say("the chat is closed on the target too".into());
            }
            if let Some(cwd) = info["cwd"].as_str()
                && snapshot(Path::new(cwd)) != snap
            {
                work_gap(&mut say, snap_diff(&snap, &snapshot(Path::new(cwd))));
            }
            if let Err(e) = reply(&mut dst, &id, "p-4").await {
                say(format!("no reply from the target: {e}"));
            }
            let got = dst.call("_acpmux/place_get", json!({"sessionId": id})).await;
            if got["state"] == "moving" || got["state"] == "after_turn" {
                say(format!("a stale moving on the target: {got}"));
            }
            if c.dir == Dir::Cloud {
                let (new, paused) = (rig.count("vm new"), rig.count("cloud pause-machine"));
                if new.saturating_sub(paused) != 1 {
                    say(format!("{new} machines made, {paused} paused: one should hold the chat"));
                }
            }
        }
    }
    if c.lands() && c.after != After::Other {
        let there = tally(&mut dst, &id).await;
        if there != expect {
            say(format!("history on the target: {}", diff(&expect, &there)));
        }
        if let Some(cwd) = dst.call("_acpmux/info", json!({"sessionId": id})).await["cwd"].as_str()
            && snapshot(Path::new(cwd)) != snap
        {
            work_gap(&mut say, snap_diff(&snap, &snapshot(Path::new(cwd))));
        }
        if let Err(e) = reply(&mut dst, &id, "p-4").await {
            say(format!("no reply from the target: {e}"));
        }
        if open_on(&mut src, &id).await {
            say("the chat is still open on the holder".into());
        }
        if c.dir == Dir::Cloud
            && rig.count("vm new").saturating_sub(rig.count("cloud pause-machine")) != 1
        {
            say("not exactly one machine holds the chat".into());
        }
        let got = dst.call("_acpmux/place_get", json!({"sessionId": id})).await;
        if got["state"] == "moving" || got["state"] == "after_turn" {
            say(format!("a stale moving on the target: {got}"));
        }
    }
    let _ = calls(rig.scratch.path());
    if bad.is_empty() {
        return Ok(());
    }
    let ssh = std::fs::read_to_string(rig.hooks.join("ssh.log")).unwrap_or_default();
    let ssh: Vec<&str> = ssh.lines().map(|l| &l[..l.len().min(90)]).collect();
    let lines = moved_lines(&mut src, &id).await;
    let lines = serde_json::to_string(&lines).unwrap_or_default();
    Err(format!(
        "{bad} || verbs {:?} || ssh {ssh:?} || lines {}",
        verbs(rig.scratch.path()),
        &lines[..lines.len().min(900)]
    ))
}

async fn run(cells: Vec<Cell>, base: usize) {
    let mut red = Vec::new();
    for (i, c) in cells.into_iter().enumerate() {
        let n = base * 100 + i;
        let started = Instant::now();
        let outcome = match tokio::spawn(cell(c, n)).await {
            Ok(r) => r,
            Err(e) => Err(format!("panicked: {e}")),
        };
        let secs = started.elapsed().as_secs();
        match outcome {
            Ok(()) => eprintln!("MATRIX {} green ({secs}s)", c.name()),
            Err(why) => {
                eprintln!("MATRIX {} red: {why}", c.name());
                red.push(format!("{}: {why}", c.name()));
            }
        }
    }
    assert!(red.is_empty(), "red cells:\n{}", red.join("\n"));
}

fn cells(dir: Dir, point: Point, harness: &'static str, folder: Folder) -> Vec<Cell> {
    [After::Resume, After::Retry, After::Other]
        .map(|after| Cell { dir, point, after, harness, folder })
        .to_vec()
}

macro_rules! point_test {
    ($name:ident, $dir:expr, $point:expr, $base:expr) => {
        #[tokio::test]
        async fn $name() {
            run(cells($dir, $point, "claude", Folder::Repo), $base).await;
        }
    };
}

point_test!(to_cloud_cancelled_while_the_machine_starts, Dir::Cloud, Point::Create, 1);
point_test!(to_cloud_cancelled_during_the_copy, Dir::Cloud, Point::Sync, 2);
point_test!(to_cloud_cancelled_while_frozen_carrying, Dir::Cloud, Point::Carry, 3);
point_test!(to_cloud_cancelled_after_it_landed, Dir::Cloud, Point::Landed, 4);
point_test!(to_cloud_source_killed_during_the_copy, Dir::Cloud, Point::SrcDie, 5);
point_test!(to_cloud_network_drops_during_the_copy, Dir::Cloud, Point::NetDrop, 6);
point_test!(bring_back_cancelled_during_the_copy, Dir::Local, Point::Sync, 7);
point_test!(bring_back_cancelled_while_frozen_carrying, Dir::Local, Point::Carry, 8);
point_test!(bring_back_cancelled_after_it_landed, Dir::Local, Point::Landed, 9);
point_test!(bring_back_source_killed_during_the_copy, Dir::Local, Point::SrcDie, 10);
point_test!(bring_back_network_drops_during_the_copy, Dir::Local, Point::NetDrop, 11);

/// Codex-style agents: the copy cancel and the kill, both directions (the rest by Claude style).
#[tokio::test]
async fn codex_style_chats_cancel_and_resume() {
    let mut all = Vec::new();
    for (dir, point) in [
        (Dir::Cloud, Point::Sync),
        (Dir::Local, Point::Sync),
        (Dir::Cloud, Point::SrcDie),
        (Dir::Local, Point::NetDrop),
    ] {
        all.push(Cell { dir, point, after: After::Retry, harness: "codex", folder: Folder::Repo });
    }
    run(all, 12).await;
}

/// Other folder shapes (a git worktree, a repo with a submodule, a plain folder): the copy
/// cancelled and asked again at once, both directions.
macro_rules! folder_test {
    ($name:ident, $folder:expr, $base:expr) => {
        #[tokio::test]
        async fn $name() {
            let all = [Dir::Cloud, Dir::Local]
                .map(|dir| Cell {
                    dir,
                    point: Point::Sync,
                    after: After::Resume,
                    harness: "claude",
                    folder: $folder,
                })
                .to_vec();
            run(all, $base).await;
        }
    };
}

folder_test!(a_worktree_chat_cancels_the_copy_and_resumes, Folder::Worktree, 13);
folder_test!(a_submodule_chat_cancels_the_copy_and_resumes, Folder::Submodule, 14);
folder_test!(a_plain_folder_chat_cancels_the_copy_and_resumes, Folder::Plain, 15);

mod driver_cut {
    //! The same matrix with the move's driver cut instead of cancelled (one matrix, not two: this
    //! was `move_interrupt_matrix.rs`): the real `session move` CLI between two daemons, its
    //! process, its network or either daemon killed at each point, then the move asked again.
    //!
    //! Move to a machine and back, interrupted every way a person or a network can interrupt it
    //! (Leo, 2026-12-03: "Make sure move to cloud and back is good and test it as thoroughly as you
    //! can cancelling it resuming it in between every which way"). Two real daemons, each the other's
    //! ssh peer (the stand-in `ssh` of `session_move.rs`), the real `session move` CLI as the app
    //! runs it. Each case cuts one move at a point (after a delay, once the source froze the chat,
    //! once the target holds it), then requires, within a bound:
    //! - exactly ONE live chat (open on one side, none frozen `moving`, never open on both);
    //! - no lost message: the history count is what it was, and a prompt sent after is answered;
    //! - the move resumed (the CLI run again) lands, and the chat comes back the same way.
    //!
    //! The faults: the CLI ended (SIGTERM, SIGKILL: the app's Cancel or quit), the CLI and its ssh
    //! forwards killed together (a dropped network), the source daemon killed and restarted, the
    //! target daemon killed and restarted. Each case prints `MATRIX|fault|cut|way|...|ms`.
    use super::super::session_move::prompt;
    use super::super::session_move_live::{Side, pair};
    use super::super::*;
    use std::process::Stdio;
    use std::time::Instant;

    #[derive(Clone, Copy, Debug)]
    enum Cut {
        /// This many ms after the CLI started.
        After(u64),
        /// The source holds the chat frozen: the move is past its bulk copy.
        Frozen,
        /// The target holds the chat, the source has not committed.
        OnTarget,
    }

    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Fault {
        CliTerm,
        CliKill,
        NetDrop,
        SourceDaemon,
        TargetDaemon,
    }

    const CUTS: [Cut; 9] = [
        Cut::After(0),
        Cut::After(25),
        Cut::After(75),
        Cut::After(150),
        Cut::After(300),
        Cut::After(600),
        Cut::Frozen,
        Cut::OnTarget,
        Cut::After(1500),
    ];

    /// How long a cut move has to leave exactly one live chat and nothing "moving".
    const SETTLE: Duration = Duration::from_secs(60);

    /// `(open, moving)` of the chat on one daemon: a chat it never heard of is neither.
    async fn row(rpc: &mut Rpc, id: &str) -> (bool, bool) {
        let info = rpc.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
        let row = &info["rows"][0];
        let known = row["sessionId"] == id;
        (
            known && row["status"] != "closed" && row["movedTo"].is_null(),
            known && row["moving"] == true,
        )
    }

    /// Where the chat lives now: the one side that holds it open and not frozen.
    async fn live_side(sides: &[Side; 2], id: &str) -> Result<Option<usize>, String> {
        let mut seen = Vec::new();
        for side in sides {
            let mut rpc = Rpc::connect(&side.daemon.socket).await;
            seen.push(row(&mut rpc, id).await);
        }
        if seen.iter().any(|(_, moving)| *moving) {
            return Ok(None);
        }
        let live: Vec<usize> = (0..2).filter(|n| seen[*n].0).collect();
        match live[..] {
            [one] => Ok(Some(one)),
            [] => Ok(None),
            _ => Err(format!(
                "the chat is live on both sides: {seen:?}; rows {}{}",
                rows(sides, id).await,
                move_logs(sides)
            )),
        }
    }

    /// The chat's row on each side, for a failure to show where it stands.
    async fn rows(sides: &[Side; 2], id: &str) -> Value {
        let mut rows = Vec::new();
        for side in sides {
            let mut rpc = Rpc::connect(&side.daemon.socket).await;
            let info = rpc.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
            let r = &info["rows"][0];
            rows.push(json!({"id": r["sessionId"], "status": r["status"], "moving": r["moving"],
                "movedTo": r["movedTo"], "lane": r["lane"]["state"], "events": r["eventCount"],
                "residency": r["residency"]["resident"], "hidden": r["hidden"], "keys": r.as_object().map(|o| o.keys().filter(|k| k.contains("mov") || k.contains("rans") || k.contains("park") || k.contains("clos")).cloned().collect::<Vec<_>>())}));
        }
        Value::Array(rows)
    }

    /// Each daemon's log lines about moves, for a failure to show what each side did.
    fn move_logs(sides: &[Side; 2]) -> String {
        let mut out = String::new();
        for (n, side) in sides.iter().enumerate() {
            let log = std::fs::read_to_string(side.daemon.home.with_extension("stderr"))
                .unwrap_or_default();
            // Every line, not a filtered few: the moves' info lines name no fixed word.
            let lines: Vec<&str> = log.lines().collect();
            out.push_str(&format!(
                "\n--- side {n} log ({} lines, {} bytes):\n{}",
                lines.len(),
                log.len(),
                lines[lines.len().saturating_sub(80)..].join("\n")
            ));
        }
        out
    }

    /// Waits for one live chat and nothing frozen; the time it took.
    async fn settle(sides: &[Side; 2], id: &str) -> Result<(usize, Duration), String> {
        let started = Instant::now();
        loop {
            if let Some(side) = live_side(sides, id).await? {
                return Ok((side, started.elapsed()));
            }
            if started.elapsed() > SETTLE {
                return Err(format!(
                    "no live chat {SETTLE:?} after the cut (lost or stuck moving); rows {}{}",
                    rows(sides, id).await,
                    move_logs(sides)
                ));
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    fn spawn_move(from: &Side, to: &Side, id: &str) -> tokio::process::Child {
        // Launches allowed, as for the daemon: a CLI whose daemon died starts the next one on its
        // home, racing the test's own restart, and a daemon it starts with launches denied
        // refuses every later prompt ("agent launch is disabled").
        let mut command = daemon_env::tokio_command(&from.daemon.home, daemon_env::Agents::StandIn);
        command
            .args(["--json", "session", "move", id, "--machine", "target", "--cwd"])
            .arg(&to.folder)
            .env(
                "PATH",
                format!(
                    "{}:{}",
                    from.daemon.home.join("bin").display(),
                    daemon_env::bare_path(&[])
                ),
            )
            .env("ACPMUX_HOME", &from.daemon.home)
            .env("ACPMUX_SOCKET", &from.daemon.socket)
            .env("ACPMUX_AGENT_HOSTS", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .process_group(0)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        command.spawn().expect("start session move")
    }

    /// Kills the daemon and starts it again on the same home: a crash and a relaunch.
    async fn restart(daemon: &mut Daemon) {
        let _ = daemon.child.kill();
        let _ = daemon.child.wait();
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(daemon.home.with_extension("stderr"))
            .expect("daemon log");
        let mut command = daemon_env::command(&daemon.home, daemon_env::Agents::StandIn, &[]);
        command
            .env(
                "PATH",
                format!("{}:{}", daemon.home.join("bin").display(), daemon_env::bare_path(&[])),
            )
            .args(["daemon", "run", "--log", "info"])
            .env("ACPMUX_HOME", &daemon.home)
            .env("ACPMUX_SOCKET", &daemon.socket)
            .env("ACPMUX_AGENT_HOSTS", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .stdin(Stdio::null())
            // After the first run's lines, so a failure shows both lives of the daemon.
            .stdout(log.try_clone().expect("daemon log"))
            .stderr(log);
        daemon.child = command.spawn().expect("restart the daemon");
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if let Ok(stream) = tokio::net::UnixStream::connect(&daemon.socket).await {
                drop(stream);
                break;
            }
            assert!(Instant::now() < deadline, "the daemon never listened again");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        // Answers only once serving.
        tokio::time::timeout(Duration::from_secs(30), Rpc::connect(&daemon.socket))
            .await
            .expect("the daemon answered again");
    }

    /// A prompt after the move is answered, and the history is what it was plus that prompt.
    async fn healthy(
        sides: &[Side; 2],
        at: usize,
        id: &str,
        want: &mut usize,
        tag: &str,
    ) -> Result<(), String> {
        let mut rpc = Rpc::connect(&sides[at].daemon.socket).await;
        let had = rpc.texts(id, "user_message").await;
        if had.len() != *want {
            return Err(format!("history {} prompts, was {}: {had:?}", had.len(), want));
        }
        let text = format!("after {tag}");
        tokio::time::timeout(
            Duration::from_secs(30),
            rpc.call("session/prompt", prompt(id, &format!("p-{tag}"), &text)),
        )
        .await
        .map_err(|_| format!("the post-move prompt {text:?} never finished"))?;
        *want += 1;
        let replies = rpc.texts(id, "agent_message_chunk").await;
        if !replies.iter().any(|r| *r == format!("echo: {text}")) {
            return Err(format!("the post-move prompt was not answered: {replies:?}"));
        }
        Ok(())
    }

    async fn finish(child: tokio::process::Child, bound: Duration) -> Result<Value, String> {
        let out = tokio::time::timeout(bound, child.wait_with_output())
            .await
            .map_err(|_| format!("the move CLI ran past {bound:?}"))?
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(format!(
                "the move CLI failed: stdout={} stderr={}",
                String::from_utf8_lossy(&out.stdout),
                String::from_utf8_lossy(&out.stderr)
            ));
        }
        let receipt: Value = serde_json::from_slice(&out.stdout).map_err(|e| e.to_string())?;
        if receipt["moves"][0]["moved"] != true {
            return Err(format!("the move did not land: {receipt}"));
        }
        Ok(receipt)
    }

    /// A chat with `2` prompts on side `n % 2`, its move to the other side cut by `fault` at `cut`.
    async fn case(
        sides: &mut [Side; 2],
        n: usize,
        fault: Fault,
        cut: Cut,
    ) -> Result<String, String> {
        let (a, b) = (n % 2, 1 - n % 2);
        let mut here = Rpc::connect(&sides[a].daemon.socket).await;
        let made =
            here.call("session/new", json!({"cwd": sides[a].folder, "mcpServers": []})).await;
        let id = made["sessionId"].as_str().unwrap().to_owned();
        here.call("session/prompt", prompt(&id, "p1", "hi")).await;
        here.call("session/prompt", prompt(&id, "p2", "again")).await;
        let mut want = 2;
        let mut there = Rpc::connect(&sides[b].daemon.socket).await;

        let mut child = spawn_move(&sides[a], &sides[b], &id);
        let pid = child.id().unwrap() as i32;
        let started = Instant::now();
        let mut fired = "at";
        match cut {
            Cut::After(ms) => tokio::time::sleep(Duration::from_millis(ms)).await,
            Cut::Frozen | Cut::OnTarget => {
                // The move may be done before the point: then nothing is cut, and it must still hold.
                loop {
                    let (src_moving, on_target) =
                        (row(&mut here, &id).await.1, row(&mut there, &id).await.0);
                    if (matches!(cut, Cut::Frozen) && src_moving)
                        || (matches!(cut, Cut::OnTarget) && on_target)
                    {
                        break;
                    }
                    if child.try_wait().unwrap().is_some() {
                        fired = "past";
                        break;
                    }
                    if started.elapsed() > Duration::from_secs(30) {
                        return Err("the move never reached the cut point in 30 s".into());
                    }
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }
        }
        let cut_at = started.elapsed();
        // SAFETY: signals to the process (group) this test started.
        unsafe {
            match fault {
                Fault::CliTerm => drop(libc::kill(pid, libc::SIGTERM)),
                Fault::CliKill => drop(libc::kill(pid, libc::SIGKILL)),
                Fault::NetDrop => drop(libc::killpg(pid, libc::SIGKILL)),
                _ => {}
            }
        }
        drop((here, there));
        match fault {
            Fault::SourceDaemon => restart(&mut sides[a].daemon).await,
            Fault::TargetDaemon => restart(&mut sides[b].daemon).await,
            _ => {}
        }
        // The CLI ends (cut, or on its own when its daemon went): bounded.
        // Its output names the path it ended by (an abort, an unresolved finish), for a failure.
        let Ok(ended) =
            tokio::time::timeout(Duration::from_secs(60), child.wait_with_output()).await
        else {
            return Err("the move CLI still runs 60 s after the cut".into());
        };
        let said = ended.map_or_else(
            |e| format!("cut CLI: {e}"),
            |out| format!("cut CLI {}: {}", out.status, String::from_utf8_lossy(&out.stderr)),
        );
        let said = |why: String| format!("{why}; {said}");

        let (live, settled) = settle(sides, &id).await.map_err(said)?;
        let outcome = if live == a { "stayed" } else { "landed" };
        healthy(sides, live, &id, &mut want, "cut").await.map_err(said)?;

        // Resume: the move again, from where the chat is, to the other side.
        let (from, to) = (live, 1 - live);
        let resumed = Instant::now();
        if let Err(why) =
            finish(spawn_move(&sides[from], &sides[to], &id), Duration::from_secs(90)).await
        {
            return Err(format!(
                "{outcome}, then the resume failed: {why}; rows {}{}",
                rows(sides, &id).await,
                move_logs(sides)
            ));
        }
        let resume = resumed.elapsed();
        let (now, _) = settle(sides, &id).await?;
        if now != to {
            return Err(format!("the resumed move left the chat on side {now}, not {to}"));
        }
        healthy(sides, to, &id, &mut want, "resumed").await?;
        // And back: the round trip.
        let backed = Instant::now();
        finish(spawn_move(&sides[to], &sides[from], &id), Duration::from_secs(90)).await?;
        let back = backed.elapsed();
        let (now, _) = settle(sides, &id).await?;
        if now != from {
            return Err(format!("the move back left the chat on side {now}, not {from}"));
        }
        healthy(sides, from, &id, &mut want, "back").await?;
        Ok(format!(
            "{outcome} cut {fired} {cut_at:?} settled {settled:?} resume {resume:?} back {back:?}"
        ))
    }

    async fn matrix(tag: &str, fault: Fault) {
        let logs = tempfile::tempdir().unwrap();
        let mut sides = pair(tag, logs.path()).await;
        let mut failed = Vec::new();
        let only = std::env::var("MOVE_MATRIX_CUT").ok();
        for (n, cut) in CUTS.into_iter().enumerate() {
            if only.as_deref().is_some_and(|only| !format!("{cut:?}").contains(only)) {
                continue;
            }
            match case(&mut sides, n, fault, cut).await {
                Ok(line) => eprintln!("MATRIX|{fault:?}|{cut:?}|{n}|PASS|{line}"),
                Err(why) => {
                    eprintln!("MATRIX|{fault:?}|{cut:?}|{n}|FAIL|{why}");
                    failed.push(format!("{cut:?}: {why}"));
                }
            }
        }
        assert!(
            failed.is_empty(),
            "{fault:?}: {} of {} cases failed:\n{}",
            failed.len(),
            CUTS.len(),
            failed.join("\n")
        );
    }

    #[tokio::test]
    async fn a_cancelled_move_ends_with_one_live_chat_and_resumes() {
        matrix("mxt", Fault::CliTerm).await;
    }

    #[tokio::test]
    async fn a_move_whose_app_quit_ends_with_one_live_chat_and_resumes() {
        matrix("mxk", Fault::CliKill).await;
    }

    #[tokio::test]
    async fn a_move_over_a_dropped_network_ends_with_one_live_chat_and_resumes() {
        matrix("mxn", Fault::NetDrop).await;
    }

    #[tokio::test]
    async fn a_move_whose_source_daemon_dies_ends_with_one_live_chat_and_resumes() {
        matrix("mxs", Fault::SourceDaemon).await;
    }

    #[tokio::test]
    async fn a_move_whose_target_daemon_dies_ends_with_one_live_chat_and_resumes() {
        matrix("mxd", Fault::TargetDaemon).await;
    }

    /// Two moves of one chat at once: the same way twice, and both ways (a move back asked while
    /// the move out runs). Whatever each CLI answers, one chat lives and loses nothing.
    async fn overlap(tag: &str, opposite: bool, gap: u64) -> Result<String, String> {
        let logs = tempfile::tempdir().unwrap();
        let sides = pair(tag, logs.path()).await;
        let mut here = Rpc::connect(&sides[0].daemon.socket).await;
        let made =
            here.call("session/new", json!({"cwd": sides[0].folder, "mcpServers": []})).await;
        let id = made["sessionId"].as_str().unwrap().to_owned();
        here.call("session/prompt", prompt(&id, "p1", "hi")).await;
        here.call("session/prompt", prompt(&id, "p2", "again")).await;
        let mut want = 2;
        let started = Instant::now();
        let first = spawn_move(&sides[0], &sides[1], &id);
        tokio::time::sleep(Duration::from_millis(gap)).await;
        let second = if opposite {
            spawn_move(&sides[1], &sides[0], &id)
        } else {
            spawn_move(&sides[0], &sides[1], &id)
        };
        let bound = Duration::from_secs(90);
        let (one, two) = (finish(first, bound).await, finish(second, bound).await);
        let said = |r: &Result<Value, String>| if r.is_ok() { "moved" } else { "refused" };
        let (said_one, said_two) = (said(&one), said(&two));
        for r in [&one, &two] {
            if let Err(why) = r
                && why.contains("ran past")
            {
                return Err(why.clone());
            }
        }
        let (live, settled) = settle(&sides, &id).await?;
        healthy(&sides, live, &id, &mut want, "overlap").await?;
        // Usable after: it moves again, to the other side.
        finish(spawn_move(&sides[live], &sides[1 - live], &id), bound).await?;
        let (now, _) = settle(&sides, &id).await?;
        if now == live {
            return Err("the move after the overlap did not leave".into());
        }
        healthy(&sides, now, &id, &mut want, "after").await?;
        Ok(format!(
            "first {said_one} second {said_two} on side {live} settled {settled:?} total {:?}",
            started.elapsed()
        ))
    }

    #[tokio::test]
    async fn a_move_asked_twice_or_in_both_ways_at_once_leaves_one_live_chat() {
        let mut failed = Vec::new();
        for (n, (opposite, gap)) in [
            (false, 0),
            (false, 150),
            (false, 600),
            (true, 0),
            (true, 150),
            (true, 600),
            (true, 1500),
        ]
        .into_iter()
        .enumerate()
        {
            let way = if opposite { "opposite" } else { "same" };
            match overlap(&format!("mxo{n}"), opposite, gap).await {
                Ok(line) => eprintln!("MATRIX|Overlap|{way} +{gap}ms|PASS|{line}"),
                Err(why) => {
                    eprintln!("MATRIX|Overlap|{way} +{gap}ms|FAIL|{why}");
                    failed.push(format!("{way} +{gap}ms: {why}"));
                }
            }
        }
        assert!(failed.is_empty(), "{} overlap cases failed:\n{}", failed.len(), failed.join("\n"));
    }
}
