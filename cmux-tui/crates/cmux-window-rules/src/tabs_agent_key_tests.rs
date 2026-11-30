use super::*;

fn key(machine: &str, id: &str) -> AgentTabKey {
    AgentTabKey { machine: machine.into(), key: id.into() }
}

#[test]
fn only_a_colliding_id_of_a_named_machine_is_qualified() {
    let keys = [key("", "a"), key("m1", "a"), key("m1", "b"), key("m1", "b")];
    let duplicates = duplicate_ids(&keys);
    assert_eq!(duplicates, BTreeSet::from(["a".to_string()]));
    assert_eq!(key("m1", "a").relaunch_storage_key(&duplicates), "m1\0a");
    assert_eq!(key("", "a").relaunch_storage_key(&duplicates), "a");
    assert_eq!(key("m1", "b").relaunch_storage_key(&duplicates), "b");
}

#[test]
fn a_stored_key_reads_back_and_an_old_bare_key_is_local() {
    assert_eq!(AgentTabKey::from_relaunch_storage_key("m1\0a"), key("m1", "a"));
    assert_eq!(AgentTabKey::from_relaunch_storage_key("a"), key("", "a"));
    assert_eq!(AgentTabKey::from_relaunch_storage_key("\0a"), key("", "\0a"));
    assert_eq!(AgentTabKey::from_relaunch_storage_key("m\0a\0b"), key("m", "a\0b"));
    assert_eq!(key("m1", "a").relaunch_key_candidates(), ["m1\0a", "a"]);
    assert_eq!(key("", "a").relaunch_key_candidates(), ["a"]);
}
