use super::*;

#[test]
fn a_ps_row_gives_the_parent_and_the_command() {
    assert_eq!(
        parse_row("  4021 /bin/sh -c kill -TERM 12\n"),
        Some((4021, "/bin/sh -c kill -TERM 12".into()))
    );
    assert_eq!(parse_row(""), None);
}

#[test]
fn this_process_is_described_with_its_command() {
    let text = describe(std::process::id() as i32);
    assert!(text.starts_with(&format!("pid {} (", std::process::id())), "{text}");
    assert!(!text.contains("already gone"), "{text}");
}

#[test]
fn loginwindow_command_matches_exact_system_binary_only() {
    assert!(is_loginwindow_command(
        "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
    ));
    assert!(is_loginwindow_command(
        "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow console"
    ));
    assert!(!is_loginwindow_command("/sbin/launchd"));
    assert!(!is_loginwindow_command("/tmp/loginwindow"));
    assert!(!is_loginwindow_command(
        "/bin/sh -c /System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
    ));
    assert!(!is_loginwindow_command(""));
}

#[test]
fn pid_one_launchd_is_never_ignored_as_subordinate_sweep() {
    assert!(!is_app_exit_subordinate_sweep(1));
    assert!(!is_app_exit_subordinate_sweep(0));
}

#[test]
fn host_signal_line_marks_ignored_vs_stopping() {
    let stop = host_signal_line("ses-1", None, false);
    assert!(stop.contains("(session ses-1) stopping: SIGTERM from an unknown sender"), "{stop}");
    let ignored = host_signal_line("ses-1", None, true);
    assert!(
        ignored.contains("(session ses-1) ignoring: SIGTERM from an unknown sender (macOS app-exit subordinate sweep)"),
        "{ignored}"
    );
}

#[test]
fn proc_row_reads_ppid_and_command_line() {
    let stat = "4242 (sys temd) (x)) S 1 4242 4242 0 -1 4194560 0 0";
    assert_eq!(
        proc_row(stat, b"/usr/bin/systemctl\0restart\0acpmux\0"),
        Some((1, "/usr/bin/systemctl restart acpmux".into()))
    );
    // A kernel thread has no command line: its name stands in.
    assert_eq!(proc_row("2 (kthreadd) S 0 0 0", b""), Some((0, "[kthreadd]".into())));
    assert_eq!(proc_row("garbage", b""), None);
}
