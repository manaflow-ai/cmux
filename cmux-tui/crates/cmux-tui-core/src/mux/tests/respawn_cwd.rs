//! #87354: after a plain `ssh` in a local terminal, a loss of the terminal
//! host respawned the terminal into the remote shell's folder
//! (`respawn-failed: enter /home/...: No such file or directory`). A respawn
//! starts in its relaunch record's folder, so that record must keep the last
//! folder the shell reported for this host while another host's shell
//! reports, and a respawn must start in the default folder once that folder
//! is gone.

use super::*;
use crate::mux::terminal_respawn::launch::respawn_cwd;

fn home() -> Option<String> {
    crate::platform::home_dir().map(|home| home.to_string_lossy().into_owned())
}

#[test]
fn cmux_next_a_respawn_starts_in_the_last_local_folder_not_another_hosts() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    let terminal = surface.terminal_public_id().cloned().unwrap();
    let recorded = || {
        let registry = mux.workspace_registry.lock().unwrap();
        let host = registry.terminal_host_id(&terminal).unwrap().unwrap();
        registry.terminal_relaunch_record(&host).unwrap().expect("a relaunch record").cwd
    };
    let report = |bytes: &[u8]| {
        surface.apply_stream_output_for_test(bytes).unwrap();
        surface.publish_pending_directory();
        recorded()
    };
    let local = std::env::temp_dir().join(crate::workspace_registry::new_uuid_v4());
    std::fs::create_dir(&local).unwrap();
    let local = std::fs::canonicalize(&local).unwrap().to_string_lossy().into_owned();
    assert_eq!(
        report(format!("\x1b]7;file://localhost{local}\x07").as_bytes()),
        Some(local.clone())
    );

    // `ssh` to a fish or iTerm-integrated shell. `/usr` exists here too, so
    // only the host tells it is not this machine's.
    assert_eq!(report(b"\x1b]7;file://other.invalid/usr\x07"), Some(local.clone()));
    assert_eq!(report(b"\x1b]1337;RemoteHost=user@other.invalid\x07"), Some(local.clone()));
    assert_eq!(report(b"\x1b]1337;CurrentDir=/usr\x07"), Some(local.clone()));
    // A second foreign report, even from a different shell integration,
    // must not make the following bare path local.
    assert_eq!(report(b"\x1b]7;kitty-shell-cwd://other.invalid/usr\x07"), Some(local.clone()));
    assert_eq!(report(b"\x1b]1337;CurrentDir=/usr\x07"), Some(local.clone()));
    // A host announcement alone leaves the foreign /usr in the VT.
    // Flush each read before the next one: an intermediate publication
    // would replace the last local directory for good.
    assert_eq!(report(b"\x1b]1337;RemoteHost=user@localhost\x07"), Some(local.clone()));
    assert_eq!(surface.inherited_cwd(), None);
    assert_eq!(report(b"prompt\x1b]1337;CurrentDir=/us"), Some(local.clone()));
    assert_eq!(surface.presented_directory(), None);
    assert_eq!(report(b"r\x07"), Some("/usr".into()));
    assert_eq!(
        report(format!("\x1b]7;file://localhost{local}\x07").as_bytes()),
        Some(local.clone())
    );

    // A hostless report of a folder that is not on this machine.
    let missing = std::env::temp_dir().join(crate::workspace_registry::new_uuid_v4());
    let hostless = format!(
        "\x1b]1337;RemoteHost=user@localhost\x07\x1b]1337;CurrentDir={}\x07",
        missing.display()
    );
    assert_eq!(report(hostless.as_bytes()), Some(local.clone()));
    // The host was lost while the remote shell ran: the respawn starts locally.
    assert_eq!(respawn_cwd(None, recorded().as_deref()), Some(local.clone()));

    // The local folder was deleted before the respawn: the default folder.
    std::fs::remove_dir(&local).unwrap();
    assert_eq!(respawn_cwd(None, recorded().as_deref()), home());
}

#[test]
fn cmux_next_a_respawn_skips_a_deleted_folder_for_the_last_one_that_exists() {
    let gone = std::env::temp_dir().join(crate::workspace_registry::new_uuid_v4());
    let gone = gone.to_string_lossy().into_owned();
    let kept = std::env::temp_dir().to_string_lossy().into_owned();
    assert_eq!(respawn_cwd(Some(&gone), Some(&kept)), Some(kept.clone()));
    assert_eq!(respawn_cwd(Some(&kept), Some(&gone)), Some(kept.clone()));
    assert_eq!(respawn_cwd(Some(&gone), Some(&gone)), home());
    assert_eq!(respawn_cwd(Some("/home/user-of-another-host"), None), home());
    assert_eq!(respawn_cwd(None, None), home());
}
