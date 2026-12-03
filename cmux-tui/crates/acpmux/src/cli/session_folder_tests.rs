use super::*;

/// A session on a peer started with no --cwd runs in a folder the peer
/// picked: the created line names the machine and that folder, so the
/// person knows where the agent works.
#[test]
fn the_created_line_names_the_folder_a_peer_picked() {
    let scratch = "/tmp/acpmux-peer-scratch-1000-01a1/api-work";
    assert_eq!(
        created_line("api-work", "01a17621d3c67800", Some("box-codex-lane-1"), Some(scratch)),
        format!("created api-work (01a17621) on box-codex-lane-1 in {scratch}")
    );
    // A peer that did not say: the machine only.
    assert_eq!(
        created_line("api-work", "01a17621d3c67800", Some("box-codex-lane-1"), None),
        "created api-work (01a17621) on box-codex-lane-1"
    );
    // Here, as before: the folder is the one the person is in.
    assert_eq!(created_line("x", "abc", None, Some("/home/u/p")), "created x (abc)");
}

#[test]
fn a_peer_start_with_no_cwd_sends_none() {
    assert_eq!(new_session_cwd(Some("box-codex-lane-1"), None).unwrap(), None);
    let given = PathBuf::from("/home/cmux/Projects/x");
    assert_eq!(new_session_cwd(Some("h"), Some(given.clone())).unwrap(), Some(given));
}

/// A session never takes acpmux's state folder (or a folder in it) as its own: the daemon's
/// gateway ran `acpmux new` there and the chat's trust card asked to trust `~/.acpmux`.
#[test]
fn the_state_folder_is_never_an_implicit_session_folder() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join(".acpmux");
    let inner = state.join("chats");
    let project = root.path().join("project");
    for dir in [&inner, &project] {
        std::fs::create_dir_all(dir).unwrap();
    }
    assert!(implicit_cwd(state.clone(), &state).is_err());
    assert!(implicit_cwd(inner, &state).is_err());
    assert_eq!(implicit_cwd(project.clone(), &state).unwrap(), project);
    // A sibling that only shares the name's prefix is not inside it.
    let sibling = root.path().join(".acpmux-old");
    std::fs::create_dir_all(&sibling).unwrap();
    assert_eq!(implicit_cwd(sibling.clone(), &state).unwrap(), sibling);
}
