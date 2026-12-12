use std::io::Read;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

use crate::Command;

/// A descriptor that already sits at the number the child should get it
/// at, close-on-exec (as every descriptor the daemon owns is), still
/// reaches the child (finding 2 of PL-daemon's review: `adddup2(fd, fd)`
/// keeps close-on-exec on macOS, and CLOEXEC_DEFAULT then closes it).
#[test]
fn a_descriptor_already_at_its_target_number_reaches_the_child() {
    const AT: i32 = 777;
    let mut fds = [0; 2];
    // SAFETY: pipe fills two descriptors.
    assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
    // SAFETY: two new descriptors the test owns.
    let (read, write) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
    // SAFETY: dup2 onto a number no other test uses; F_SETFD on it.
    let at = unsafe {
        assert_eq!(libc::dup2(write.as_raw_fd(), AT), AT);
        assert_eq!(libc::fcntl(AT, libc::F_SETFD, libc::FD_CLOEXEC), 0);
        OwnedFd::from_raw_fd(AT)
    };
    drop(write);
    let mut command = Command::new("/bin/sh");
    command.args(["-c", "echo at-777 >&777"]);
    // Placed directly: `inherit_fd` would duplicate it to another number.
    command.inherit.push((at, AT));
    let mut child = command.spawn().unwrap();
    drop(command);
    assert!(child.wait().unwrap().success(), "the child could not write to 777");
    let mut got = String::new();
    std::fs::File::from(read).read_to_string(&mut got).unwrap();
    assert_eq!(got, "at-777\n");
}

/// A child that exited before `wait_timeout` registered its kqueue event
/// (a zombie: `EV_ADD` fails with ESRCH) is seen at once and reaped, not
/// waited on until the limit (finding 1 of PL-daemon's review).
#[test]
fn a_child_that_exited_before_the_registration_is_seen_at_once() {
    let mut child = Command::new("/usr/bin/true").spawn().unwrap();
    let pid = child.id() as libc::pid_t;
    // Block until it exited, without reaping it (WNOWAIT): a zombie.
    // SAFETY: zeroed siginfo is valid output storage for waitid.
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    // SAFETY: waitid writes one siginfo for this child.
    assert_eq!(
        unsafe {
            libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOWAIT)
        },
        0
    );
    let started = std::time::Instant::now();
    crate::child::exit_event_within(pid, std::time::Duration::from_secs(30)).unwrap();
    assert!(
        started.elapsed() < std::time::Duration::from_secs(5),
        "waited {:?} for a child that had exited",
        started.elapsed()
    );
    assert!(child.try_wait().unwrap().expect("reaped after the event").success());
}

#[test]
fn current_dir_fd_changes_child_cwd_without_path_lookup() {
    use std::os::fd::AsFd;
    let dir = std::env::temp_dir().join(format!("cmux-proc-fchdir-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let canonical = std::fs::canonicalize(&dir).unwrap();
    let file = std::fs::File::open(&dir).unwrap();
    let mut cmd = Command::new("/bin/pwd");
    cmd.current_dir_fd(file.as_fd()).unwrap();
    let out = cmd.output().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    assert!(out.status.success());
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), canonical.to_string_lossy());
}

#[test]
fn nice_floor_and_clear_darwin_bg_spawn_suspended_and_resume() {
    // SAFETY: reads this process's nice.
    let ours = unsafe { libc::getpriority(libc::PRIO_PROCESS, 0) };
    let target = ours.max(11);
    let mut cmd = Command::new("/bin/sh");
    cmd.args(["-c", "ps -o nice= -p $$"]).nice_floor(target).clear_darwin_bg();
    let out = cmd.output().unwrap();
    assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
    let got: i32 = String::from_utf8_lossy(&out.stdout).trim().parse().unwrap();
    assert_eq!(got, target);
}

/// Puts a helper child into **external** `PRIO_DARWIN_BG` (`TASK_POLICY_EXTERNAL`) from this test
/// process and verifies that a grandchild spawned by that helper without `.clear_darwin_bg()`
/// inherits background priority (`pri <= 4`), while one spawned with `.clear_darwin_bg()` starts
/// at normal priority (`pri > 4`).
#[test]
fn clear_darwin_bg_clears_inherited_external_darwin_bg() {
    use crate::Stdio;
    use std::io::{BufRead, BufReader, Write};

    const ROLE_ENV: &str = "CMUX_PROCESS_TEST_DARWIN_BG_ROLE";
    if std::env::var(ROLE_ENV).as_deref() == Ok("parent") {
        let mut stdout = std::io::stdout().lock();
        writeln!(stdout, "READY").unwrap();
        stdout.flush().unwrap();
        drop(stdout);
        let mut line = String::new();
        std::io::stdin().read_line(&mut line).unwrap();

        let read_pri = |clear_bg: bool| -> i32 {
            let mut cmd = Command::new("/bin/sh");
            cmd.args(["-c", "ps -o pri= -p $$"]);
            if clear_bg {
                cmd.clear_darwin_bg();
            }
            let out = cmd.output().unwrap();
            assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
            String::from_utf8_lossy(&out.stdout).trim().parse().unwrap()
        };
        let bg_pri = read_pri(false);
        let normal_pri = read_pri(true);
        assert!(bg_pri <= 4, "expected inherited external PRIO_DARWIN_BG pri <= 4, got {bg_pri}");
        assert!(
            normal_pri > 4,
            "expected clear_darwin_bg() to restore normal pri > 4, got {normal_pri}"
        );
        return;
    }

    let exe = std::env::current_exe().unwrap();
    let mut helper = Command::new(exe);
    helper
        .args([
            "--exact",
            "spawn_apple::daemon_spawn::clear_darwin_bg_clears_inherited_external_darwin_bg",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(ROLE_ENV, "parent")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = helper.spawn().unwrap();
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    let mut skipped = String::new();
    let mut line = String::new();
    let mut ready = false;
    loop {
        line.clear();
        if reader.read_line(&mut line).unwrap() == 0 {
            break;
        }
        if line.trim() == "READY" {
            ready = true;
            break;
        }
        skipped.push_str(&line);
    }
    if !ready {
        let mut stderr = String::new();
        child.stderr.take().unwrap().read_to_string(&mut stderr).unwrap();
        let status = child.wait().unwrap();
        panic!("helper exited before READY ({status}): stdout={skipped:?} stderr={stderr:?}");
    }
    // SAFETY: put our unreaped child process into external PRIO_DARWIN_BG (`TASK_POLICY_EXTERNAL`).
    let rc = unsafe {
        libc::setpriority(libc::PRIO_DARWIN_PROCESS, child.id() as libc::id_t, libc::PRIO_DARWIN_BG)
    };
    assert_eq!(rc, 0, "setpriority(PRIO_DARWIN_BG) failed: {}", std::io::Error::last_os_error());
    child.stdin.as_mut().unwrap().write_all(b"GO\n").unwrap();
    drop(child.stdin.take());
    // Drain stdout and stderr concurrently so the helper can never block on a full pipe.
    let stdout_drain = std::thread::spawn(move || {
        let mut rest = String::new();
        let _ = reader.read_to_string(&mut rest);
        rest
    });
    let mut stderr = String::new();
    child.stderr.take().unwrap().read_to_string(&mut stderr).unwrap();
    let rest_stdout = stdout_drain.join().unwrap_or_default();
    let status = child.wait().unwrap();
    assert!(status.success(), "helper failed ({status}): stdout={rest_stdout:?} stderr={stderr:?}");
}
