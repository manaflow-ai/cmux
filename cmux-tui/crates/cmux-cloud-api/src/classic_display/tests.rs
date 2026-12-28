//! What the command of a display call does on the VM, run against a stand-in helper.

use std::os::unix::fs::PermissionsExt as _;

/// A helper that answers is used as it is: replacing it would end desktops another app started.
#[test]
fn a_helper_that_answers_is_never_replaced() {
    let home = tempfile::tempdir().unwrap();
    let helper = home.path().join(".cmux/cmux-display");
    std::fs::create_dir(helper.parent().unwrap()).unwrap();
    std::fs::write(&helper, "#!/bin/sh\necho \"asked $*\"\n").unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o700)).unwrap();
    let before = std::fs::read(&helper).unwrap();

    let script = super::RUN.replace("@ACTION@", "create --request-id press");
    let ran = std::process::Command::new("/bin/bash")
        .args(["-c", &script])
        .env("HOME", home.path())
        .output()
        .unwrap();

    assert!(ran.status.success());
    assert_eq!(String::from_utf8_lossy(&ran.stdout), "asked create --request-id press\n");
    assert_eq!(std::fs::read(&helper).unwrap(), before);
    assert!(!home.path().join(".cmux/display-service.log").exists());
}

/// The script travels inside single quotes.
#[test]
fn the_script_has_no_single_quote() {
    assert!(!super::RUN.contains('\''));
}
