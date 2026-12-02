//! One writer per chat (section 2).

mod common;

use std::os::unix::net::UnixListener;

use common::*;
use optchat_host::*;

#[test]
fn a_second_open_is_refused_while_the_first_lives() {
    let dir = tempfile::tempdir().unwrap();
    let first = open(dir.path(), 128_000, instant(200));
    // Many probes: unaccepted connections would fill the backlog and make the
    // live lock look stale.
    for _ in 0..300 {
        let second = OptChat::open_with(
            dir.path(),
            config(128_000).0,
            instant(200),
            std::sync::Arc::new(SystemClock),
        );
        assert!(matches!(second, Err(Error::Locked)));
    }
    first.append(Kind::User, "still mine").unwrap();
    first.shutdown();
    assert!(matches!(
        first.append(Kind::User, "late"),
        Err(Error::Closed)
    ));
    // After shutdown the socket file is gone (a crash leaves it; see
    // a_stale_socket_is_taken_over).
    assert!(!dir.path().join("lock").exists());
    let second = open(dir.path(), 128_000, instant(200));
    assert_eq!(second.append(Kind::User, "now yours").unwrap(), 1);
}

#[test]
fn a_stale_socket_is_taken_over() {
    let dir = tempfile::tempdir().unwrap();
    // A dead owner leaves its socket file behind; the OS closed the socket.
    drop(UnixListener::bind(dir.path().join("lock")).unwrap());
    assert!(dir.path().join("lock").exists());
    let chat = open(dir.path(), 128_000, instant(200));
    assert!(matches!(
        OptChat::open_with(
            dir.path(),
            config(128_000).0,
            instant(200),
            std::sync::Arc::new(SystemClock)
        ),
        Err(Error::Locked)
    ));
    drop(chat);
    // No leftovers from the takeover; the closed chat removed its lock.
    let names: Vec<String> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|n| n.starts_with("lock"))
        .collect();
    assert!(names.is_empty(), "{names:?}");
}

#[test]
fn a_child_process_is_refused_too() {
    // Run this test binary as the second process: it tries to open the chat.
    if let Ok(dir) = std::env::var("OPTCHAT_LOCK_CHILD_DIR") {
        let r = OptChat::open_with(
            &dir,
            config(128_000).0,
            instant(200),
            std::sync::Arc::new(SystemClock),
        );
        std::process::exit(if matches!(r, Err(Error::Locked)) {
            3
        } else {
            4
        });
    }
    let dir = tempfile::tempdir().unwrap();
    let chat = open(dir.path(), 128_000, instant(200));
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["a_child_process_is_refused_too", "--exact", "--nocapture"])
        .env("OPTCHAT_LOCK_CHILD_DIR", dir.path())
        .status()
        .unwrap();
    assert_eq!(status.code(), Some(3));
    drop(chat);
}

/// A process forked while the chat was open holds a copy of the lock's
/// listening socket until it execs or exits (`Command` forks, so any test or
/// host thread that starts a process does this). Closing the chat must free
/// it anyway: the reopen right after a close (`optchat-chief import`, then
/// `browse`) failed with "the chat is open in another process" about one run
/// in five of the optchat-chief suite.
#[test]
fn a_closed_chat_is_free_while_a_forked_process_still_holds_its_socket() {
    let dir = tempfile::tempdir().unwrap();
    let first = open(dir.path(), 128_000, instant(200));
    // SAFETY: the child only sleeps and exits (async-signal-safe calls).
    let child = unsafe { libc::fork() };
    assert!(child >= 0, "fork failed");
    if child == 0 {
        unsafe {
            libc::sleep(3);
            libc::_exit(0);
        }
    }
    first.shutdown();
    drop(first);
    let second = OptChat::open_with(
        dir.path(),
        config(128_000).0,
        instant(200),
        std::sync::Arc::new(SystemClock),
    );
    let mut status = 0;
    unsafe { libc::waitpid(child, &mut status, 0) };
    let second = second.expect("the closed chat opens again");
    assert_eq!(second.append(Kind::User, "mine").unwrap(), 0);
}

/// A chat directory whose `lock` path does not fit `sun_path` (104 bytes on
/// macOS, 108 on Linux): a Chief home under a capture lease home or a long
/// user name stopped the host with "path must be shorter than SUN_LEN". The
/// lock binds a short alias instead and keeps one holder: another process is
/// refused, a symlinked spelling of the directory is refused, and a closed
/// chat opens again.
#[test]
fn a_chat_whose_lock_path_is_longer_than_sun_path_still_locks() {
    if let Ok(dir) = std::env::var("OPTCHAT_LONG_LOCK_CHILD_DIR") {
        let r = OptChat::open_with(
            &dir,
            config(128_000).0,
            instant(200),
            std::sync::Arc::new(SystemClock),
        );
        std::process::exit(match r {
            Err(Error::Locked) => 3,
            Ok(_) => 4,
            Err(_) => 5,
        });
    }
    let root = tempfile::tempdir().unwrap();
    let long = root
        .path()
        .join("a-very-long-capture-lease-home-0123456789abcdef")
        .join(".cmux/chief/isolated/a-long-build-tag-and-bundle-id-capslot1")
        .join("optchat/chat");
    std::fs::create_dir_all(&long).unwrap();
    let lock_path = std::fs::canonicalize(&long).unwrap().join("lock");
    let len = lock_path.as_os_str().len();
    assert!(len > 108, "the lock path is only {len} bytes");

    let first = open(&long, 128_000, instant(200));
    let socket = short_socket::path(&lock_path);
    assert!(short_socket::is_alias(&socket), "{}", socket.display());
    assert!(socket.as_os_str().len() <= short_socket::MAX_PATH_BYTES);
    assert!(std::os::unix::net::UnixStream::connect(&socket).is_ok());
    println!(
        "lock path {len} bytes: {}\nbound at {} ({} bytes)",
        lock_path.display(),
        socket.display(),
        socket.as_os_str().len()
    );
    {
        use std::os::unix::fs::MetadataExt;
        let alias_dir = std::fs::symlink_metadata(socket.parent().unwrap()).unwrap();
        assert_eq!(alias_dir.mode() & 0o777, 0o700);
        assert_eq!(alias_dir.uid(), unsafe { libc::getuid() });
    }

    // Another process, by the same path and by a symlinked spelling.
    let link = root.path().join("l");
    std::os::unix::fs::symlink(&long, &link).unwrap();
    for dir in [long.clone(), link.clone()] {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "a_chat_whose_lock_path_is_longer_than_sun_path_still_locks",
                "--exact",
                "--nocapture",
            ])
            .env("OPTCHAT_LONG_LOCK_CHILD_DIR", &dir)
            .status()
            .unwrap();
        assert_eq!(
            status.code(),
            Some(3),
            "a second holder at {}",
            dir.display()
        );
    }
    first.append(Kind::User, "still mine").unwrap();
    first.shutdown();
    drop(first);
    assert!(!socket.exists(), "the closed chat removed its socket");
    let second = open(&long, 128_000, instant(200));
    assert_eq!(second.append(Kind::User, "now yours").unwrap(), 1);
}

/// A host from before the alias bound `<dir>/lock` by a short spelling of a
/// directory whose canonical path is long: a new opener by that spelling
/// must see it as the holder, not bind the alias beside it.
#[test]
fn a_live_plain_lock_of_an_older_host_holds_a_long_chat() {
    let root = tempfile::tempdir().unwrap();
    let long = root
        .path()
        .join("a-very-long-capture-lease-home-0123456789abcdef")
        .join(".cmux/chief/isolated/a-long-build-tag-and-bundle-id-capslot1")
        .join("optchat/chat");
    std::fs::create_dir_all(&long).unwrap();
    let link = root.path().join("l");
    std::os::unix::fs::symlink(&long, &link).unwrap();
    // The older host: a live socket at the short spelling.
    let older = UnixListener::bind(link.join("lock")).unwrap();
    let r = OptChat::open_with(
        &link,
        config(128_000).0,
        instant(200),
        std::sync::Arc::new(SystemClock),
    );
    assert!(matches!(r, Err(Error::Locked)));
    // Once it is gone (its socket refuses), the chat opens.
    drop(older);
    let chat = open(&link, 128_000, instant(200));
    assert_eq!(chat.append(Kind::User, "mine").unwrap(), 0);
}
