use super::*;

#[test]
fn window_keeps_only_its_bytes_but_hashes_the_complete_output() {
    let source = "head café tail".as_bytes();
    let (first, more, first_window) = drain_window(source, 0, 8);
    let (second, more_second, second_window) = drain_window(source, 8, 8);
    assert!(more);
    assert!(!more_second);
    assert_eq!([first, second].concat(), source);
    let first_window = first_window.unwrap();
    let second_window = second_window.unwrap();
    assert_eq!(first_window.total_bytes, source.len() as u64);
    assert_eq!(first_window.read(4, 5).unwrap(), source[4..9]);
    assert_eq!(first_window.sha256, second_window.sha256);
    assert_eq!(
        first_window.sha256,
        "62d58f00ac6da603f09e3abd398469875f74f1ce760d50daca81b2cc89febf13"
    );
}

#[cfg(unix)]
#[test]
fn an_alternate_with_a_colon_or_quote_is_c_quoted() {
    assert_eq!(alternate_entry(Path::new("/r/.git/objects")), "/r/.git/objects");
    assert_eq!(alternate_entry(Path::new("/r:copy/objects")), "\"/r:copy/objects\"");
    assert_eq!(alternate_entry(Path::new("/a\"b\\c\nd")), "\"/a\\\"b\\\\c\\012d\"");
}

#[test]
fn the_cpu_bound_covers_the_deadline_on_a_few_threads() {
    assert_eq!(cpu_seconds(DEADLINE), 85);
    assert_eq!(cpu_seconds(Duration::ZERO), 5);
    assert_eq!(cpu_seconds(Duration::from_millis(1_500)), 9);
}

#[cfg(unix)]
#[test]
fn a_bounded_child_carries_the_kernel_cpu_limit() {
    let mut command = Command::new("/bin/sh");
    bound_cpu(&mut command, Duration::from_secs(2));
    let output = command.args(["-c", "ulimit -t"]).output().unwrap();
    assert!(output.status.success());
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "13");
}

#[cfg(unix)]
#[test]
fn a_busy_child_stops_on_its_cpu_bound_with_no_parent_watching() {
    use std::os::unix::process::ExitStatusExt;
    // Nothing here waits with a deadline or kills: only the kernel's bound
    // (5 CPU seconds for a zero deadline) ends the loop, as for an orphan.
    let mut command = Command::new("/bin/sh");
    bound_cpu(&mut command, Duration::ZERO);
    let status = command.args(["-c", "while :; do :; done"]).status().unwrap();
    assert!(
        matches!(status.signal(), Some(libc::SIGXCPU | libc::SIGKILL)),
        "stopped by {status:?}"
    );
}

#[test]
fn background_holds_for_the_guard_and_this_thread_only() {
    assert!(!in_background());
    {
        let _outer = background();
        assert!(in_background());
        {
            let _inner = background();
        }
        assert!(in_background(), "an inner guard restores the outer one's state");
        assert!(!thread::spawn(in_background).join().unwrap());
    }
    assert!(!in_background());
}

/// The child starts lowered, and what it starts in turn (git's
/// `pack-objects` under `bundle create`) inherits it: no renice after
/// the spawn to race.
#[cfg(target_os = "linux")]
#[test]
fn background_lowers_the_child_and_its_children_from_the_start() {
    let nice_of = |background: bool| {
        let _guard = background.then(super::background);
        let mut command = Command::new("sh");
        command.args(["-c", "sh -c 'cut -d\" \" -f19 /proc/$$/stat'"]);
        lower_command_if_background(&mut command);
        let output = command.output().unwrap();
        String::from_utf8(output.stdout).unwrap().trim().parse::<i32>().unwrap()
    };
    let base = nice_of(false);
    assert_eq!(nice_of(true), 19, "the grandchild runs at nice 19");
    // SAFETY: getpriority(2) on this process.
    let own = unsafe { libc::getpriority(libc::PRIO_PROCESS as _, 0) };
    assert_eq!(base, own, "outside the guard it is unchanged");
}
