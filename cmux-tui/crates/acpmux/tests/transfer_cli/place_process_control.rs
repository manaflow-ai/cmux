//! Process control for the stand-in-machine fixtures, with no host process census.
//!
//! Every controlled launcher owns an unreaped watchdog/group and a private control
//! socket. The launcher stays outside that group, so STOP cannot stop its server.
//! The test names a home, never a PID found on the host. The requested state is
//! durable before the socket walk: a concurrently starting launcher applies it too.
use super::*;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;

const LAUNCHER: &str = r#"#!/usr/bin/env python3
import fcntl, os, select, signal, socket, subprocess, sys, time, uuid
if sys.argv[1] != '--server':
    home = os.environ.get('ACPMUX_HOME', '')
    if not home or not os.path.isfile(os.path.join(home, 'duress-control', 'active')):
        os.execvp(sys.argv[2], sys.argv[2:])
# The production owner's group may kill its direct launcher. Keep the control
# server outside that group, with EOF on a pipe as its parent's death event.
# Thus even a STOPped actual command is killed/reaped by a running server.
if sys.argv[1] != '--server':
    lifetime, keepalive = os.pipe()
    server = subprocess.Popen([sys.executable, __file__, '--server', str(lifetime)] + sys.argv[1:],
        pass_fds=(lifetime,), preexec_fn=lambda: os.setpgid(0, 0), close_fds=True)
    os.close(lifetime)
    try:
        result = server.wait()
    finally:
        os.close(keepalive)
    sys.exit(result if result >= 0 else 128 - result)
lifetime = int(sys.argv[2])
kind, argv = sys.argv[3], sys.argv[4:]
home = os.environ.get('ACPMUX_HOME', '')
controls = os.path.join(home, 'duress-control')
active = os.path.join(controls, 'active')
if not home or not os.path.isfile(active):
    raise RuntimeError('controlled launcher lost its private home')
if kind != 'daemon' and os.environ.get('DURESS_CONTROL_HOME') == home:
    root = os.environ['DURESS_CONTROL_ROOT']
else:
    with open(active) as f:
        root = os.path.join(controls, f.read().strip())
# Old descendants retain their old KILL epoch across daemon restart. A moved
# harness selects its new daemon's ACPMUX_HOME instead of the source's epoch.
os.environ['DURESS_CONTROL_HOME'] = home
os.environ['DURESS_CONTROL_ROOT'] = root
path = os.path.join(root, kind + '-' + uuid.uuid4().hex[:8] + '.sock')
# Held from before the socket exists until this server and its group's anchor
# have both exited: the production owner may SIGKILL every process under the
# launcher, so no finally runs and the socket stays with no listener. A free
# lock is then the proof that none of them runs (the anchor's last act is
# SIGKILL to its whole group). The actual command never holds it.
lock = os.open(path[:-len('.sock')] + '.lock', os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(lock, fcntl.LOCK_EX)
# A watchdog is the group leader and is not reaped before the last signal.
# Its only trigger writer belongs to this supervisor (never its children).
read, trigger = os.pipe()
anchor = subprocess.Popen(['/bin/sh', '-c', 'read -r x; kill -9 0'],
    stdin=read, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    preexec_fn=lambda: os.setpgid(0, 0), close_fds=True, pass_fds=(lock,))
os.close(read)
listener = socket.socket(socket.AF_UNIX)
child = None
current = None
stopping = False
# A production owner may terminate this launcher: clean its owned group first.
def stop(signum, frame):
    global stopping
    stopping = True
for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(sig, stop)
def desired():
    with open(os.path.join(root, 'state')) as f:
        return f.read().strip()
def apply(state):
    number = {'RUN': signal.SIGCONT, 'STOP': signal.SIGSTOP, 'KILL': signal.SIGKILL}[state]
    os.killpg(anchor.pid, number)
try:
    listener.bind(path)
    listener.listen(8)
    child = subprocess.Popen(argv, preexec_fn=lambda: os.setpgid(0, anchor.pid), close_fds=True)
    current = desired()
    apply(current)
    killed_at = time.monotonic() if current == 'KILL' else None
    while True:
        state = 'KILL' if stopping else desired()
        if state != current:
            apply(state)
            current = state
            if state == 'KILL':
                killed_at = time.monotonic()
        # The group leader still reserves the PGID even if the direct child exited.
        status = child.poll()
        if status is not None:
            break
        if killed_at is not None and time.monotonic() - killed_at > 3:
            raise RuntimeError('owned child did not exit after KILL')
        ready = select.select([listener, lifetime], [], [], .02)[0]
        if lifetime in ready:
            if os.read(lifetime, 1) == b'':
                stopping = True
            continue
        if listener in ready:
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(1)
                request = conn.makefile('rb').read(16).decode().strip()
                apply(request)
                current = request
                if request == 'KILL':
                    killed_at = time.monotonic()
                conn.sendall((str(anchor.pid) + '\n').encode())
finally:
    # A prior KILL may leave only zombie members (Darwin reports EPERM).
    # Accept that only after the earlier KILL and known direct child's exit.
    # The anchor remains unreaped throughout; never signal a recycled PGID.
    if current == 'KILL' and child is not None:
        child.wait(timeout=3)
    try:
        os.killpg(anchor.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        if current != 'KILL' or child is None or child.returncode is None:
            raise
    if child is not None:
        child.wait(timeout=3)
    anchor.wait(timeout=3)
    os.close(trigger)
    os.close(lifetime)
    listener.close()
    if os.path.exists(path):
        os.unlink(path)
    os.unlink(path[:-len('.sock')] + '.lock')
sys.exit(status if status >= 0 else 128 - status)
"#;

pub(super) fn install(home: &Path) {
    std::fs::create_dir_all(home.join("duress-control")).expect("private process controls");
    std::fs::write(home.join("duress-control.py"), LAUNCHER).expect("owned launcher");
}

pub(super) fn enabled(home: &Path) -> bool {
    home.join("duress-control.py").is_file()
}

/// Called before a fresh daemon, after the old launchers have acknowledged KILL.
pub(super) fn command(home: &Path) -> std::process::Command {
    let controls = home.join("duress-control");
    let epoch = format!("e{}", &uuid::Uuid::new_v4().simple().to_string()[..8]);
    std::fs::create_dir(controls.join(&epoch)).expect("new process-control epoch");
    std::fs::write(controls.join(&epoch).join("state"), "RUN").expect("process control state");
    std::fs::write(controls.join("active.next"), epoch).expect("new active epoch");
    std::fs::rename(controls.join("active.next"), controls.join("active")).expect("publish epoch");
    let mut cmd = daemon_env::command_at(
        &home.join("duress-control.py"),
        home,
        daemon_env::Agents::StandIn,
        &[],
    );
    // Execute through the known interpreter; the script needs no executable bit.
    let env: Vec<_> =
        cmd.get_envs().map(|(k, v)| (k.to_owned(), v.map(|v| v.to_owned()))).collect();
    cmd = std::process::Command::new("python3");
    cmd.env_clear();
    for (key, value) in env {
        if let Some(value) = value {
            cmd.env(key, value);
        } else {
            cmd.env_remove(key);
        }
    }
    cmd.arg(home.join("duress-control.py")).arg("daemon").arg(daemon_env::bin());
    cmd
}

pub(super) fn profile(home: &Path, profile: &mut Value, fake: &str) {
    // ACPMUX_HOME is set by the launching daemon, including after a cut-over.
    // An ordinary target without controls execs the fake directly.
    profile["argv"] = json!(["python3", home.join("duress-control.py"), "agent", "python3", fake]);
}

pub(super) fn signal(home: &Path, state: &str) -> Vec<u32> {
    let controls = home.join("duress-control");
    let epoch = std::fs::read_to_string(controls.join("active")).expect("active epoch");
    let root = controls.join(epoch);
    // Atomic state publication: launchers never read an empty/truncated request.
    std::fs::write(root.join("state.next"), state).expect("next process state");
    std::fs::rename(root.join("state.next"), root.join("state")).expect("publish process state");
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut groups = std::collections::BTreeSet::new();
    let mut daemon_ack = false;
    loop {
        let mut live = 0;
        for entry in std::fs::read_dir(&root).expect("owned process controls") {
            let path = entry.expect("process control entry").path();
            if path.extension().and_then(|s| s.to_str()) != Some("sock") {
                continue;
            }
            let request = || -> std::io::Result<u32> {
                let mut stream = UnixStream::connect(&path)?;
                let remaining = deadline.saturating_duration_since(Instant::now());
                assert!(!remaining.is_zero(), "owned signal deadline elapsed");
                let timeout = remaining.min(Duration::from_secs(1));
                stream.set_read_timeout(Some(timeout))?;
                stream.set_write_timeout(Some(timeout))?;
                stream.write_all(state.as_bytes())?;
                stream.shutdown(std::net::Shutdown::Write)?;
                let mut reply = String::new();
                stream.read_to_string(&mut reply)?;
                reply.trim().parse().map_err(|_| {
                    std::io::Error::new(
                        std::io::ErrorKind::UnexpectedEof,
                        "missing owned group acknowledgement",
                    )
                })
            };
            match request() {
                Ok(group) => {
                    groups.insert(group);
                    daemon_ack |=
                        path.file_name().unwrap().to_string_lossy().starts_with("daemon-");
                }
                Err(error) if state == "KILL" => {
                    // Durable KILL can be applied before this connection is read.
                    // Disappearance after the supervisor's finally completes proves
                    // that its group was killed and its children reaped. The owner
                    // may SIGKILL the supervisor first (no finally, the socket stays):
                    // then its lock, held by it and its group's anchor from before the
                    // socket existed until both exit, is free, and nothing of it runs.
                    let lock = path.with_extension("lock");
                    let gone = || {
                        !path.exists()
                            || std::fs::File::open(&lock).is_ok_and(|f| f.try_lock().is_ok())
                    };
                    while !gone() && Instant::now() < deadline {
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    assert!(gone(), "KILL {} was not acknowledged: {error}", path.display());
                    // A killed supervisor's leftovers: no later walk meets them.
                    let _ = std::fs::remove_file(&path);
                    let _ = std::fs::remove_file(&lock);
                    continue;
                }
                Err(error) => panic!("{state} {} was not acknowledged: {error}", path.display()),
            }
            live += 1;
        }
        if state != "KILL" || live == 0 {
            assert!(state == "KILL" || daemon_ack, "the daemon must acknowledge {state}");
            return groups.into_iter().collect();
        }
        assert!(Instant::now() < deadline, "owned launchers did not exit after KILL");
        std::thread::sleep(Duration::from_millis(20));
    }
}

use std::time::Instant;

/// The pids under `root`, by parent, from one `ps` listing: what the production owner of a
/// direct agent (`ChildAgent::terminate`, `agent_host::tree::descendants`) takes before it
/// signals the agent's group.
fn under(root: u32) -> Vec<u32> {
    let out = std::process::Command::new("ps").args(["-axww", "-o", "pid=,ppid="]).output();
    let table: Vec<(u32, u32)> = String::from_utf8_lossy(&out.expect("ps").stdout)
        .lines()
        .filter_map(|line| {
            let mut f = line.split_whitespace();
            Some((f.next()?.parse().ok()?, f.next()?.parse().ok()?))
        })
        .collect();
    let (mut found, mut frontier) = (Vec::new(), vec![root]);
    while let Some(parent) = frontier.pop() {
        for &(pid, _) in table.iter().filter(|(_, ppid)| *ppid == parent) {
            found.push(pid);
            frontier.push(pid);
        }
    }
    found
}

/// The production owner SIGKILLs every process it found under an agent's launcher once the
/// group signal is out (cx-n3uid): this control server too, so its `finally` never runs and
/// its socket stays, listener closed. KILL must still be acknowledged, and only once no
/// process of that launcher runs (place_cancel_matrix's "was not acknowledged: Connection
/// refused" flake).
#[test]
fn kill_is_acknowledged_after_the_owner_kills_every_launcher_process() {
    // Short, under /tmp: the socket path must stay under the macOS limit.
    let home = daemon_env::Scratch::under(Path::new("/tmp"), "amx-pcx", false);
    install(&home);
    let controls = home.join("duress-control");
    std::fs::create_dir(controls.join("e0")).expect("epoch");
    std::fs::write(controls.join("e0").join("state"), "RUN").expect("state");
    std::fs::write(controls.join("active"), "e0").expect("active epoch");
    let mut launcher = std::process::Command::new("python3")
        .arg(home.join("duress-control.py"))
        .args(["agent", "sleep", "60"])
        .env("ACPMUX_HOME", home.path())
        .env_remove("DURESS_CONTROL_HOME")
        .env_remove("DURESS_CONTROL_ROOT")
        .process_group(0)
        .spawn()
        .expect("agent launcher");
    let sock = || {
        std::fs::read_dir(controls.join("e0"))
            .expect("epoch entries")
            .filter_map(|e| e.ok().map(|e| e.path()))
            .find(|p| p.extension().and_then(|s| s.to_str()) == Some("sock"))
    };
    let deadline = Instant::now() + Duration::from_secs(20);
    // Its server, anchor and the actual command all run: the server listens, then spawns.
    let mut taken = under(launcher.id());
    while sock().is_none() || taken.len() < 3 {
        assert!(Instant::now() < deadline, "the controlled launcher did not start");
        std::thread::sleep(Duration::from_millis(20));
        taken = under(launcher.id());
    }
    // The owner's order at its worst: the processes under the launcher end before its
    // server sees the launcher go.
    for pid in &taken {
        unsafe { libc::kill(*pid as i32, libc::SIGKILL) };
    }
    unsafe { libc::killpg(launcher.id() as i32, libc::SIGTERM) };
    let _ = launcher.wait();
    signal(&home, "KILL");
    assert!(sock().is_none(), "a killed supervisor's socket stays for the next walk");
}
