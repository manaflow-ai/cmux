use super::*;

fn temp(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cmux-trust-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(dir).unwrap()
}

/// A no-folder start on the owner's own Cloud VM, and a prewarm of the same tab, both run in the
/// chat's own `~/chats/<id>`: the prewarm makes it, and the start that follows gets the same path,
/// so acpmux's pooled agent (keyed by its folder) is the start's.
#[test]
fn a_no_folder_owner_start_and_its_prewarm_share_the_chats_own_folder() {
    let home = temp("chat-cwd");
    let warmed = owner_cloud_cwd_in(Some(&home), true, None, false, 7).expect("the chat's folder");
    assert_eq!(warmed, home.join("chats/7").to_string_lossy());
    assert!(super::super::agent_session_folders::private_owned_dir(&home.join("chats/7")));
    let started = owner_cloud_cwd_in(Some(&home), true, None, false, 7);
    assert_eq!(started.as_deref(), Some(warmed.as_str()), "the start reuses the warmed folder");
    // An older caller's unconfirmed home folder is the same no-folder choice.
    let home_text = home.to_string_lossy().into_owned();
    assert_eq!(owner_cloud_cwd_in(Some(&home), true, Some(&home_text), false, 7), started);
    let _ = std::fs::remove_dir_all(home);
}

#[test]
fn a_picked_folder_a_confirmed_home_or_another_caller_keeps_its_own_folder() {
    let home = temp("chat-cwd-kept");
    let work = home.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let home_text = home.to_string_lossy().into_owned();
    let work_text = work.to_string_lossy().into_owned();
    assert_eq!(owner_cloud_cwd_in(Some(&home), true, Some(&work_text), false, 8), None);
    assert_eq!(owner_cloud_cwd_in(Some(&home), true, Some(&home_text), true, 8), None);
    assert_eq!(owner_cloud_cwd_in(Some(&home), false, None, false, 8), None);
    assert_eq!(owner_cloud_cwd_in(None, true, None, false, 8), None);
    assert!(!home.join("chats").exists(), "nothing is made for them");
    let _ = std::fs::remove_dir_all(home);
}

/// The machine's reserved warm folder (acpmux `hub/pool/reserved.rs`) is the first no-folder
/// chat's: its prewarm and its start both get it, so the start finds the session already running
/// there, and the next chat gets its own `~/chats/<id>`.
#[test]
fn the_first_no_folder_chat_starts_in_the_machines_reserved_warm_folder() {
    use std::os::unix::fs::PermissionsExt as _;
    let home = temp("chat-cwd-reserved");
    let name = "r0123456789abcdef0123456789abcdef";
    let reserved = home.join("chats").join(name);
    std::fs::create_dir_all(&reserved).unwrap();
    for dir in [home.join("chats"), reserved.clone()] {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(
        home.join("chats").join(super::super::agent_session_folders::RESERVED_TICKET),
        name,
    )
    .unwrap();
    let warmed =
        owner_cloud_cwd_in(Some(&home), true, None, false, 7).expect("the reserved folder");
    assert_eq!(warmed, reserved.to_string_lossy());
    let started = owner_cloud_cwd_in(Some(&home), true, None, false, 7);
    assert_eq!(started.as_deref(), Some(warmed.as_str()), "the start reuses the warm folder");
    assert!(!home.join("chats/7").exists(), "no fresh folder for the chat that took the warm one");
    let second = owner_cloud_cwd_in(Some(&home), true, None, false, 8).expect("its own folder");
    assert_eq!(second, home.join("chats/8").to_string_lossy());
    let _ = std::fs::remove_dir_all(home);
}

#[test]
fn the_owner_rule_is_recorded_in_acpmux_only_where_it_answered_and_acpmux_had_not() {
    let ruled = |auto: &str| json!({"cwd": "/home/u/chats/7", "level": "trusted", "decided": true, "auto": auto});
    for auto in ["cloud_chat", "cloud_work"] {
        assert_eq!(
            owner_cloud_record(false, &ruled(auto)),
            Some(json!({"cwd": "/home/u/chats/7", "level": "trusted"})),
            "{auto}"
        );
        // acpmux's own decision (a person's) is never written over.
        assert_eq!(owner_cloud_record(true, &ruled(auto)), None, "{auto}");
    }
    // acpmux's own rules (a project root, a worktree) already answer its gate.
    assert_eq!(owner_cloud_record(false, &ruled("root")), None);
    // No rule, or not trusted: nothing to record.
    assert_eq!(
        owner_cloud_record(false, &json!({"cwd": "/w", "level": "trusted", "decided": true})),
        None
    );
    assert_eq!(
        owner_cloud_record(false, &json!({"cwd": "/w", "level": "unknown", "auto": "cloud_work"})),
        None
    );
    assert_eq!(owner_cloud_record(false, &json!({"level": "trusted", "auto": "cloud_work"})), None);
}
