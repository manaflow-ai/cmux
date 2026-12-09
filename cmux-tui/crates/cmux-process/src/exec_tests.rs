use super::*;

#[test]
fn a_program_name_with_a_nul_is_refused_without_exec() {
    let error = exec_replace(Path::new("bad\0name"), ["x"], [("K", "V")]);
    assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
}

#[test]
fn a_missing_program_returns_the_exec_error() {
    let error = exec_replace(
        Path::new("/nonexistent/cmux-process-exec-test"),
        std::iter::empty::<&str>(),
        std::iter::empty::<(&str, &str)>(),
    );
    assert_eq!(error.raw_os_error(), Some(libc::ENOENT));
}

#[test]
fn a_failed_exec_leaves_an_open_descriptor_past_stdio_close_on_exec() {
    let mut fds = [0; 2];
    // SAFETY: pipe fills the two-element array it is given.
    assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
    for fd in fds {
        // SAFETY: fcntl reads and sets flags of a descriptor this test owns.
        unsafe { libc::fcntl(fd, libc::F_SETFD, 0) };
    }
    let _ = exec_replace(
        Path::new("/nonexistent/cmux-process-exec-test"),
        Vec::<&str>::new(),
        Vec::<(&str, &str)>::new(),
    );
    for fd in fds {
        // SAFETY: fcntl reads the flags of a descriptor this test owns.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
        assert!(flags >= 0 && flags & libc::FD_CLOEXEC != 0, "fd {fd} flags {flags}");
        // SAFETY: closes a descriptor this test owns, once.
        unsafe { libc::close(fd) };
    }
}
