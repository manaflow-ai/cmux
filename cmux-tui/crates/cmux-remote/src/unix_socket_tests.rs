use super::*;

/// Runs the test `name` of this program on its own, with `marker` set, and requires that it
/// ran and passed: a name that matches no test ends without an error too.
pub(crate) fn passes_in_its_own_process(name: &str, marker: &str) {
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture"])
        .env(marker, "1")
        .output()
        .unwrap();
    let said = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success() && said.contains("test result: ok. 1 passed;"),
        "{name} did not run and pass: {}\n{said}\n{}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
}

/// Uses up this process's file descriptors, so the next `accept` is refused with `EMFILE`.
/// Dropping the files gives them back. Only for a test with a process of its own.
pub(crate) fn use_up_file_descriptors() -> Vec<fs::File> {
    let mut limit = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    // SAFETY: `limit` is valid writable storage for one rlimit.
    let read = unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &raw mut limit) };
    assert_eq!(read, 0, "read the limit: {}", io::Error::last_os_error());
    limit.rlim_cur = limit.rlim_cur.min(128);
    // SAFETY: `limit` is a valid rlimit whose soft value is not above its hard one.
    let set = unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &raw const limit) };
    assert_eq!(set, 0, "lower the limit: {}", io::Error::last_os_error());

    let mut held = Vec::new();
    loop {
        match fs::File::open("/dev/null") {
            Ok(file) => held.push(file),
            Err(error) if error.raw_os_error() == Some(libc::EMFILE) => break,
            Err(error) => panic!("opening files ended with another error: {error}"),
        }
    }
    assert!(!held.is_empty(), "no descriptor was free to take");
    held
}

#[tokio::test]
async fn bind_preserves_an_existing_owner_controlled_directory() {
    let directory = tempfile::tempdir().unwrap();
    fs::set_permissions(directory.path(), fs::Permissions::from_mode(0o755)).unwrap();
    let socket = directory.path().join("daemon.sock");

    let listener = OwnedUnixListener::bind(socket.clone()).await.unwrap();

    assert_eq!(fs::metadata(directory.path()).unwrap().permissions().mode() & 0o777, 0o755);
    assert_eq!(fs::metadata(&socket).unwrap().permissions().mode() & 0o777, 0o600);
    drop(listener);
}
