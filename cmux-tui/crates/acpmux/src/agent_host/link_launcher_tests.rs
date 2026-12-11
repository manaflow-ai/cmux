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
