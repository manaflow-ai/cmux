use super::*;

/// Leo, 2026-12-03: "why is it called cloud machine 7 anyways". A chat's new machine is named
/// after its repo or folder.
#[test]
fn a_new_machine_for_a_chat_is_named_after_its_folder() {
    let folder = Some("/nonexistent-start-chat-name/leo-workspace");
    assert_eq!(new_machine_name(["cloud-chats"], folder), "leo-workspace");
    assert_eq!(new_machine_name(["leo-workspace"], folder), "leo-workspace 2");
    // No folder: the chats name as before.
    assert_eq!(new_machine_name(["cloud-chats"], Some("relative")), "cloud-chats-2");
}
