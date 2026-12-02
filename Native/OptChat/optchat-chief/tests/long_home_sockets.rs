//! A Chief home whose socket paths do not fit `sun_path` (104 bytes on macOS,
//! 108 on Linux) still runs: the host stopped with "opening the memory: path
//! must be shorter than SUN_LEN" under a capture lease home (117 bytes for the
//! memory's lock), and the tools socket next to it was as long. Both sockets
//! bind short aliases under `/tmp/optchat-<uid>/`: the memory keeps one
//! holder, and a client that names the home reaches the tools socket.

mod common;

use std::path::Path;

use common::open_chat;
use optchat_chief::paths::Paths;
use optchat_host::{Config, OptChat, SystemClock, short_socket};

#[test]
fn a_long_home_opens_its_memory_and_serves_its_tools() {
    let root = tempfile::tempdir().unwrap();
    // A capture lease home, then the Chief home of a long build tag and bundle id.
    let home = root
        .path()
        .join("cmux-capture/slots/1/lease-0123456789ab/home")
        .join(".cmux/chief/isolated/t3opus-a-long-build-tag-capslot1");
    let paths = Paths::new(&home);
    paths.create().unwrap();
    let lock = std::fs::canonicalize(&paths.chat).unwrap().join("lock");
    let tools_full = paths.root.join("tools.sock");
    for path in [&lock, &tools_full] {
        assert!(
            path.as_os_str().len() > 108,
            "{} is only {} bytes",
            path.display(),
            path.as_os_str().len()
        );
    }

    // The memory: opened, and a second opener is refused while it lives.
    let chat = open_chat(&paths.chat);
    let alias = short_socket::path(&lock);
    assert!(short_socket::is_alias(&alias));
    assert!(std::os::unix::net::UnixStream::connect(&alias).is_ok());
    let second = OptChat::open_with(
        &paths.chat,
        Config::default(),
        std::sync::Arc::new(common::Model),
        std::sync::Arc::new(SystemClock),
    );
    assert!(matches!(second, Err(optchat_host::Error::Locked)));

    // The tools socket: served at its alias, reached by the path clients compute.
    assert!(short_socket::is_alias(&paths.tools_socket));
    optchat_chief::tools::serve(&paths.tools_socket, chat.clone()).unwrap();
    let client = Paths::new(&home).tools_socket;
    assert_eq!(client, paths.tools_socket);
    let page = optchat_chief::tools::ask_browse(&client).unwrap();
    assert!(!page.is_empty());
    println!(
        "memory lock {} bytes -> {} ({} bytes); tools socket {} bytes -> {}",
        lock.as_os_str().len(),
        alias.display(),
        alias.as_os_str().len(),
        tools_full.as_os_str().len(),
        paths.tools_socket.display()
    );
    let mode = {
        use std::os::unix::fs::MetadataExt;
        std::fs::symlink_metadata(Path::new(alias.parent().unwrap()))
            .unwrap()
            .mode()
    };
    assert_eq!(mode & 0o777, 0o700);

    chat.shutdown();
    drop(chat);
    assert!(!alias.exists(), "the closed memory removed its socket");
    let _ = std::fs::remove_file(&paths.tools_socket);
}
