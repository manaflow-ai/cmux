use super::HostLauncher;
use super::agents_no_new_privs;
use std::path::PathBuf;

/// A daemon whose binary an update replaced still starts agent hosts: on
/// Linux its own binary is exec'd from the open inode, never `PATH
/// (deleted)`, and argv0 stays the path (a copy named `acpmux` runs as
/// acpmux by it). Another binary is exec'd as given.
#[test]
fn the_host_starts_from_the_open_inode_on_linux() {
    let launcher = HostLauncher::current().expect("launcher");
    let exe = std::env::current_exe().expect("current exe");
    assert_eq!(launcher.exe, exe);
    if cfg!(target_os = "linux") {
        assert_eq!(launcher.program(), PathBuf::from("/proc/self/exe"));
    } else {
        assert_eq!(launcher.program(), exe);
    }
    let other = HostLauncher { exe: PathBuf::from("/opt/cmux/bin/acpmux"), prefix: Vec::new() };
    assert_eq!(other.program(), PathBuf::from("/opt/cmux/bin/acpmux"));
}

/// The agents-without-sudo flag is on only for a root-owned regular file; a missing
/// one, or one a non-root user made, leaves agents as before.
#[cfg(unix)]
#[test]
fn the_no_new_privs_flag_needs_a_root_owned_file() {
    let dir = tempfile::tempdir().expect("tempdir");
    let flag = dir.path().join("agents-no-new-privs");
    assert!(!agents_no_new_privs(&flag), "missing");
    std::fs::write(&flag, b"").expect("write flag");
    // SAFETY: geteuid has no preconditions.
    let root = unsafe { libc::geteuid() } == 0;
    assert_eq!(agents_no_new_privs(&flag), cfg!(target_os = "linux") && root);
}

/// With the flag on, the host starts with no_new_privs: a setuid `sudo` under it gains nothing.
#[cfg(target_os = "linux")]
#[test]
fn a_host_started_with_the_flag_has_no_new_privs() {
    use std::os::unix::process::CommandExt;
    let mut cmd = std::process::Command::new("/bin/sh");
    cmd.args(["-c", "grep NoNewPrivs /proc/self/status"]);
    // SAFETY: set_no_new_privs is one prctl, async-signal-safe.
    unsafe {
        cmd.pre_exec(super::set_no_new_privs);
    }
    let out = cmd.output().expect("run sh");
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("NoNewPrivs:\t1"), "{text}");
}

/// A host is responsible for itself on macOS, never the app that started the daemon: a force quit of the
/// cmux GUI (or of the terminal that ran the daemon) signals every process it is responsible for, and with
/// that every agent session.
/// The host is started as `spawn_with_fds` starts it ([`super::detach_host`]); `sleep` stands in for it.
#[cfg(target_os = "macos")]
#[tokio::test]
async fn a_host_is_responsible_for_itself_on_macos() {
    unsafe extern "C" {
        fn responsibility_get_pid_responsible_for_pid(pid: libc::pid_t) -> libc::pid_t;
    }
    let mut cmd = tokio::process::Command::new("/bin/sleep");
    cmd.arg("30")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    super::detach_host(&mut cmd, std::ffi::OsStr::new("/bin/sleep"), Vec::new(), false)
        .expect("detach");
    let mut child = cmd.spawn().expect("spawn the stand-in host");
    let pid = child.id().expect("pid") as libc::pid_t;
    // The responsible pid is set at spawn; poll briefly so a slow exec is not read mid-flight.
    let mut seen = 0;
    for _ in 0..50 {
        // SAFETY: a read of a live child's responsible pid.
        seen = unsafe { responsibility_get_pid_responsible_for_pid(pid) };
        if seen == pid {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    // SAFETY: getpid has no preconditions.
    let me = unsafe { libc::getpid() };
    let _ = child.start_kill();
    let _ = child.wait().await;
    assert_eq!(
        seen, pid,
        "the host's responsible process is {seen}, not itself (this test is {me})"
    );
}
