use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};

use super::{DescriptorCleanup, mark_inherited_descriptors_close_on_exec};

#[test]
fn cleanup_examines_the_open_descriptors_not_the_whole_limit() {
    // Fork from a process that runs only this test. In the shared test
    // process the other tests' threads open, dup and close descriptors
    // while this one forks, and the report pipe came back empty 2 times
    // in 6 base runs (2026-12-13, 2026-12-14).
    const CHILD_ENV: &str = "CMUX_PTY_DESCRIPTOR_CLEANUP_CHILD";
    if std::env::var_os(CHILD_ENV).is_none() {
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .arg(
                "macos::descriptor_cleanup_tests::cleanup_examines_the_open_descriptors_not_the_whole_limit",
            )
            .arg("--exact")
            .arg("--nocapture")
            .arg("--test-threads=1")
            .env(CHILD_ENV, "1")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "descriptor cleanup test failed in its own process:\nstdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        // A filter that matches nothing passes with no test run.
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("test result: ok. 1 passed;"),
            "the test did not run in its own process:\n{}",
            String::from_utf8_lossy(&output.stdout)
        );
        return;
    }

    let source = File::open("/dev/null").unwrap();
    let high = unsafe { libc::fcntl(source.as_raw_fd(), libc::F_DUPFD, 200) };
    assert!(high >= 200);
    let _inherited = unsafe { File::from_raw_fd(high) };
    let mut cleanup = DescriptorCleanup::new(65_536);
    let mut report = [-1; 2];
    assert_eq!(unsafe { libc::pipe(report.as_mut_ptr()) }, 0);
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        // Only raw syscalls from here: the parent may have other threads.
        let code: u8 = match mark_inherited_descriptors_close_on_exec(&mut cleanup) {
            Ok(examined) => {
                let flags = unsafe { libc::fcntl(high, libc::F_GETFD) };
                if flags == -1 || flags & libc::FD_CLOEXEC == 0 {
                    2
                } else if examined > 1_000 {
                    3
                } else {
                    0
                }
            }
            Err(_) => 4,
        };
        unsafe {
            let written = libc::write(report[1], (&raw const code).cast(), 1);
            libc::_exit(if written == 1 { 0 } else { 5 });
        }
    }
    unsafe { libc::close(report[1]) };
    let mut code = 255_u8;
    let read = unsafe { libc::read(report[0], (&raw mut code).cast(), 1) };
    let read_error = io::Error::last_os_error();
    let mut status = 0;
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    unsafe { libc::close(report[0]) };
    assert_eq!(
        read, 1,
        "the child sent no report (read {read}, {read_error}; child wait status {status:#x})"
    );
    assert_ne!(code, 2, "the inherited descriptor {high} was left open across exec");
    assert_ne!(code, 4, "the descriptor cleanup failed");
    assert_eq!(
        code, 0,
        "the cleanup examined every descriptor number up to the 65,536 limit one by one"
    );
}
