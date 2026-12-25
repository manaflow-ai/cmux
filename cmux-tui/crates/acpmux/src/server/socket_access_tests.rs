#![cfg(acpmux_tests_server)]
//! The daemon's unix socket admits this user only: bound owner-only, its own directory narrowed
//! to 0700 when it already existed wider, and each peer's uid checked at accept.
//!
//! ```text
//! cargo test -p acpmux --lib socket_access
//! ```
use std::os::unix::fs::{MetadataExt, PermissionsExt};

use super::unix_bind::tighten_socket_dir_for_uid;
use super::{bind_daemon_unix, bind_unix, peer_uid_allowed, stream_peer_uid, tighten_socket_dir};

fn mode(path: &std::path::Path) -> u32 {
    std::fs::symlink_metadata(path)
        .unwrap_or_else(|e| panic!("stat {}: {e}", path.display()))
        .mode()
        & 0o777
}

fn set_mode(path: &std::path::Path, m: u32) {
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(m))
        .unwrap_or_else(|e| panic!("chmod {}: {e}", path.display()));
}

#[test]
fn only_this_user_or_root_is_a_peer() {
    assert!(peer_uid_allowed(Some(501), 501));
    assert!(peer_uid_allowed(Some(0), 501), "the provisioner");
    assert!(!peer_uid_allowed(Some(502), 501));
    assert!(!peer_uid_allowed(Some(65534), 501));
    assert!(!peer_uid_allowed(None, 501), "a peer whose uid cannot be read");
}

/// A client that wrote its request and closed before the accept still reads as this user: on
/// macOS tokio's `peer_cred` failed such a peer (`LOCAL_PEEREPID`, `ENOTCONN`) and the daemon
/// refused it unread (customize-composer-nightly, walk 46193898742).
#[tokio::test]
async fn a_peer_that_closed_before_the_accept_is_still_this_user() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let path = tmp.path().join("s.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap_or_else(|e| panic!("bind: {e}"));
    {
        use std::io::Write;
        let mut client = std::os::unix::net::UnixStream::connect(&path)
            .unwrap_or_else(|e| panic!("connect: {e}"));
        client.write_all(b"{}\n").unwrap_or_else(|e| panic!("write: {e}"));
    } // closed here, before the accept
    let (stream, _) = listener.accept().await.unwrap_or_else(|e| panic!("accept: {e}"));
    // SAFETY: geteuid has no preconditions.
    let own = unsafe { libc::geteuid() };
    assert_eq!(stream_peer_uid(&stream), Some(own));
    assert!(peer_uid_allowed(stream_peer_uid(&stream), own));
}

#[test]
fn acpmuxs_own_directory_is_narrowed_and_a_named_one_is_left() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let own = tmp.path().join("acpmux-test");
    let named = tmp.path().join("project");
    for dir in [&own, &named] {
        std::fs::create_dir(dir).unwrap_or_else(|e| panic!("mkdir: {e}"));
        set_mode(dir, 0o775);
    }
    tighten_socket_dir(&own).unwrap_or_else(|e| panic!("tighten: {e}"));
    tighten_socket_dir(&named).unwrap_or_else(|e| panic!("tighten: {e}"));
    assert_eq!(mode(&own), 0o700);
    assert_eq!(mode(&named), 0o775, "a directory the person named is never changed");
    // A symlink named like ours is rejected without following or changing its target.
    let link = tmp.path().join("acpmux-link");
    std::os::unix::fs::symlink(&named, &link).unwrap_or_else(|e| panic!("symlink: {e}"));
    let err = tighten_socket_dir(&link).expect_err("symlinked acpmux dir must fail closed");
    assert!(
        format!("{err:#}").contains("not a symlink or non-directory"),
        "unexpected error: {err:#}"
    );
    assert_eq!(mode(&named), 0o775);
}

#[tokio::test]
async fn symlinked_socket_dir_is_rejected_by_tighten_and_bind() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let target = tmp.path().join("target");
    std::fs::create_dir(&target).unwrap_or_else(|e| panic!("mkdir: {e}"));
    set_mode(&target, 0o775);
    let link = tmp.path().join("acpmux-test");
    std::os::unix::fs::symlink(&target, &link).unwrap_or_else(|e| panic!("symlink: {e}"));

    assert!(tighten_socket_dir(&link).is_err(), "tighten_socket_dir must reject symlink");
    assert!(
        bind_unix(&link.join("a.sock")).await.is_err(),
        "bind_unix must reject symlinked acpmux parent dir"
    );
    assert_eq!(mode(&target), 0o775, "symlink target mode must remain untouched");
    let entries: Vec<_> =
        std::fs::read_dir(&target).unwrap_or_else(|e| panic!("read_dir: {e}")).collect();
    assert!(entries.is_empty(), "nothing may be staged or bound in symlink target: {entries:?}");
}

#[tokio::test]
async fn trailing_slash_dot_and_parent_traversal_socket_paths_are_rejected() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let target = tmp.path().join("target");
    std::fs::create_dir(&target).unwrap_or_else(|e| panic!("mkdir: {e}"));
    set_mode(&target, 0o775);
    let link = tmp.path().join("acpmux-test");
    std::os::unix::fs::symlink(&target, &link).unwrap_or_else(|e| panic!("symlink: {e}"));

    let trailing_slash = std::path::PathBuf::from(format!("{}/", link.display()));
    let err = tighten_socket_dir(&trailing_slash)
        .expect_err("trailing slash on symlinked acpmux dir must fail closed");
    assert!(
        format!("{err:#}").contains("not a symlink or non-directory"),
        "unexpected error: {err:#}"
    );

    let trailing_dot = link.join(".");
    let err = tighten_socket_dir(&trailing_dot)
        .expect_err("trailing dot on symlinked acpmux dir must fail closed");
    assert!(
        format!("{err:#}").contains("not a symlink or non-directory"),
        "unexpected error: {err:#}"
    );

    let parent_dir = link.join("sub/..");
    let err = tighten_socket_dir(&parent_dir)
        .expect_err("parent traversal in socket dir must fail closed");
    assert!(format!("{err:#}").contains("parent directory traversal"), "unexpected error: {err:#}");

    let err = bind_unix(&link.join("sub/../a.sock"))
        .await
        .expect_err("bind_unix must reject parent directory traversal before create_dir_all");
    assert!(format!("{err:#}").contains("parent directory traversal"), "unexpected error: {err:#}");

    assert_eq!(mode(&target), 0o775, "symlink target mode must remain untouched");
    let entries: Vec<_> =
        std::fs::read_dir(&target).unwrap_or_else(|e| panic!("read_dir: {e}")).collect();
    assert!(
        entries.is_empty(),
        "nothing may be created inside symlink target when traversal is rejected: {entries:?}"
    );
}

#[tokio::test]
async fn symlink_ancestor_with_real_leaf_socket_dir_succeeds() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let real_parent = tmp.path().join("private-tmp");
    std::fs::create_dir(&real_parent).unwrap_or_else(|e| panic!("mkdir: {e}"));
    let parent_link = tmp.path().join("tmp");
    std::os::unix::fs::symlink(&real_parent, &parent_link)
        .unwrap_or_else(|e| panic!("symlink: {e}"));
    let leaf = parent_link.join("acpmux-leaf");
    std::fs::create_dir(&leaf).unwrap_or_else(|e| panic!("mkdir: {e}"));
    set_mode(&leaf, 0o755);

    let socket = leaf.join("a.sock");
    let _listener = bind_unix(&socket).await.unwrap_or_else(|e| panic!("bind: {e:#}"));
    assert_eq!(mode(&leaf), 0o700);
    assert_eq!(mode(&socket), 0o600);
}

#[test]
fn foreign_owned_and_non_directory_socket_dirs_are_rejected() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let foreign = tmp.path().join("acpmux-foreign");
    std::fs::create_dir(&foreign).unwrap_or_else(|e| panic!("mkdir: {e}"));
    set_mode(&foreign, 0o775);

    // SAFETY: geteuid has no preconditions.
    let own = unsafe { libc::geteuid() };
    let other_uid = own.wrapping_add(1);
    let err = tighten_socket_dir_for_uid(&foreign, other_uid)
        .expect_err("foreign-owned acpmux dir must fail closed");
    assert!(format!("{err:#}").contains("owned by uid"), "unexpected error: {err:#}");
    assert_eq!(mode(&foreign), 0o775, "foreign-owned dir mode must remain untouched");

    let file = tmp.path().join("acpmux-file");
    std::fs::write(&file, b"").unwrap_or_else(|e| panic!("write: {e}"));
    let err = tighten_socket_dir(&file).expect_err("non-directory acpmux path must fail closed");
    assert!(
        format!("{err:#}").contains("not a symlink or non-directory"),
        "unexpected error: {err:#}"
    );
}

#[tokio::test]
async fn the_socket_is_owner_only_and_its_existing_directory_narrowed() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let dir = tmp.path().join("acpmux-sock");
    std::fs::create_dir(&dir).unwrap_or_else(|e| panic!("mkdir: {e}"));
    set_mode(&dir, 0o755);
    let socket = dir.join("a.sock");
    let _listener = bind_unix(&socket).await.unwrap_or_else(|e| panic!("bind: {e:#}"));
    assert_eq!(mode(&socket), 0o600);
    assert_eq!(mode(&dir), 0o700);
    // This user still connects.
    tokio::net::UnixStream::connect(&socket).await.unwrap_or_else(|e| panic!("connect: {e}"));
}

/// The bind never sets the process umask (it is process-wide: a folder another thread made
/// during the bind came out 0600, so binding a socket in it failed "Permission denied"), and the
/// private staging folder it binds in is gone afterwards.
#[tokio::test]
async fn the_bind_leaves_the_umask_and_no_staging_folder() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let socket = tmp.path().join("acpmux.sock");
    // SAFETY: umask has no preconditions; read and put back at once.
    let before = unsafe { libc::umask(0o022) };
    unsafe { libc::umask(before) };
    let _listener = bind_unix(&socket).await.unwrap_or_else(|e| panic!("bind: {e:#}"));
    // SAFETY: as above.
    let after = unsafe { libc::umask(before) };
    assert_eq!(after, before, "bind_unix left the umask as it found it");
    assert_eq!(mode(&socket), 0o600);
    let left: Vec<_> = std::fs::read_dir(tmp.path())
        .unwrap_or_else(|e| panic!("read_dir: {e}"))
        .filter_map(|e| e.ok().map(|e| e.file_name()))
        .collect();
    assert_eq!(left, vec![std::ffi::OsString::from("acpmux.sock")], "{left:?}");
    tokio::net::UnixStream::connect(&socket).await.unwrap_or_else(|e| panic!("connect: {e}"));
}

/// A take-over start whose socket answers from a listener this process holds (the copy the old
/// daemon handed it), or from the daemon it took over from, replaces the socket. It used to bail
/// "another acpmux daemon owns" and the daemon died at every update. A listener of any other live
/// process is still refused (`tests/daemon_single_owner.rs`).
#[tokio::test]
async fn the_daemon_replaces_a_socket_that_answers_from_its_own_copy() {
    let tmp = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let socket = tmp.path().join("acpmux.sock");
    let copy = bind_unix(&socket).await.unwrap_or_else(|e| panic!("bind: {e:#}"));
    let refused = bind_unix(&socket).await.err().map(|e| format!("{e:#}")).unwrap_or_default();
    assert!(refused.contains("another acpmux daemon owns"), "{refused}");
    let other = bind_daemon_unix(&socket, |_| false).await.err().map(|e| format!("{e:#}"));
    assert!(other.unwrap_or_default().contains("another acpmux daemon owns"));
    let ours = |pid| pid == std::process::id();
    let listener = bind_daemon_unix(&socket, ours).await.unwrap_or_else(|e| panic!("bind: {e:#}"));
    drop(copy);
    let _client = tokio::net::UnixStream::connect(&socket).await.unwrap_or_else(|e| panic!("{e}"));
    let accepted = tokio::time::timeout(std::time::Duration::from_secs(5), listener.accept()).await;
    assert!(matches!(accepted, Ok(Ok(_))), "the new listener serves the socket");
}
