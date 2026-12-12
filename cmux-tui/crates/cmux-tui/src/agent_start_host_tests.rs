use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;

use super::{
    CloudEtc, DAEMON_SOCKET_FILE, IMAGE_STAMP_FILE, read_daemon_socket,
    read_daemon_socket_with_fallback,
};

fn temp_etc(label: &str) -> (PathBuf, CloudEtc) {
    let dir = std::env::temp_dir().join(format!(
        "cmux-agent-start-host-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).expect("create temp etc");
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).expect("chmod dir");
    // SAFETY: getuid has no preconditions and cannot fail.
    let owner = unsafe { libc::getuid() };
    let etc = CloudEtc { top: dir.clone(), dir: dir.clone(), owner };
    (dir, etc)
}

#[test]
fn read_daemon_socket_reads_first_absolute_line_of_trusted_record() {
    let (dir, etc) = temp_etc("valid");
    let file = dir.join(DAEMON_SOCKET_FILE);
    std::fs::write(&file, "  /tmp/cmux-tui-1000/cloud.sock  \nignored second line\n").unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(read_daemon_socket(&etc), Some(PathBuf::from("/tmp/cmux-tui-1000/cloud.sock")));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn read_daemon_socket_rejects_missing_empty_relative_symlink_and_writable_records() {
    let (dir, etc) = temp_etc("reject");
    assert_eq!(read_daemon_socket(&etc), None, "missing file");

    let file = dir.join(DAEMON_SOCKET_FILE);
    std::fs::write(&file, "   \n").unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(read_daemon_socket(&etc), None, "empty record");

    std::fs::write(&file, "relative/cloud.sock\n").unwrap();
    assert_eq!(read_daemon_socket(&etc), None, "relative path");

    std::fs::write(&file, "/tmp/cmux-tui-1000/cloud.sock\n").unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o664)).unwrap();
    assert_eq!(read_daemon_socket(&etc), None, "group-writable record");

    let _ = std::fs::remove_file(&file);
    let target = dir.join("real-socket-file");
    std::fs::write(&target, "/tmp/cmux-tui-1000/cloud.sock\n").unwrap();
    std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o644)).unwrap();
    std::os::unix::fs::symlink(&target, &file).unwrap();
    assert_eq!(read_daemon_socket(&etc), None, "symlink record");

    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn read_daemon_socket_falls_back_to_cloud_socket_only_on_cloud_hosts() {
    let (dir, etc) = temp_etc("fallback");
    let fake_sock = dir.join("cloud.sock");
    std::fs::write(&fake_sock, "").unwrap();

    // Without a Cloud image marker, never falls back.
    assert_eq!(read_daemon_socket_with_fallback(&etc, || fake_sock.clone()), None);

    // With a trusted Cloud image stamp, falls back to the existing cloud.sock path.
    let stamp = dir.join(IMAGE_STAMP_FILE);
    std::fs::write(&stamp, "cmux-vm inputs=1\n").unwrap();
    std::fs::set_permissions(&stamp, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(
        read_daemon_socket_with_fallback(&etc, || fake_sock.clone()),
        Some(fake_sock.clone())
    );

    // If the fallback socket does not exist, returns None.
    assert_eq!(read_daemon_socket_with_fallback(&etc, || dir.join("missing.sock")), None);

    let _ = std::fs::remove_dir_all(dir);
}
