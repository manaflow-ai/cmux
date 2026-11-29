use super::HostLauncher;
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

/// The small host binary next to acpmux serves only when it carries this build: a stale or
/// foreign file, a missing one, an unstamped build or the switch off keep acpmux itself.
#[test]
fn the_sibling_host_serves_only_with_the_same_build() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join(super::SIBLING);
    let mine = "0123abc 2026-11-29";
    assert!(!super::sibling_usable(&path, mine), "missing");
    std::fs::write(&path, b"\0\0acpmux 0.1.0 (0123abc 2026-11-29)\0").expect("write");
    assert!(super::sibling_usable(&path, mine), "same build");
    assert!(!super::sibling_usable(&path, "unstamped"), "unstamped");
    assert!(!super::sibling_usable(&path, "fedcba9 2026-11-28"), "other build");
    std::fs::write(&path, b"\0acpmux 0.1.0 (fedcba9 2026-11-28)\0\0\0").expect("rewrite");
    assert!(!super::sibling_usable(&path, mine), "replaced by another build");
    assert!(!super::sibling_usable(dir.path(), mine), "a directory");
}
