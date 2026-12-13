use super::*;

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
fn pid_one_and_non_positive_pids_are_never_ignored() {
    assert!(!is_app_exit_subordinate_sweep(1));
    assert!(!is_app_exit_subordinate_sweep(0));
    assert!(!is_app_exit_subordinate_sweep(-1));
}
