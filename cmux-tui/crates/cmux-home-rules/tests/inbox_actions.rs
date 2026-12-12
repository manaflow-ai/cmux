//! The `inbox.group_actions_*` ops against HomeGroupActionsTests' and ChiefGroupChatActionsTests'
//! cases (the mock's "Launch" group is me (Lawrence), Aziz and Leo; Austin is a team contact).

use cmux_home_rules::ops::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("inbox.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn person(id: &str, name: &str) -> Value {
    json!({ "id": id, "kind": "human", "displayName": name, "membership": "active" })
}

fn chief(id: &str, name: &str) -> Value {
    json!({ "id": id, "kind": "agent", "displayName": name, "agentClass": "chief", "membership": "active" })
}

fn launch() -> Value {
    json!([person("user_aziz", "Aziz"), person("user_me", "Lawrence"), person("user_leo", "Leo")])
}

#[test]
fn names_split_on_commas_trimmed_without_empties() {
    for (text, names) in [
        ("Austin, leo@example.com ,user_leo", json!(["Austin", "leo@example.com", "user_leo"])),
        (" , Aziz,,", json!(["Aziz"])),
        ("", json!([])),
    ] {
        assert_eq!(op("group_actions_names", json!({ "list": text })), names, "{text:?}");
    }
}

#[test]
fn members_and_contacts_resolve_by_id_or_name() {
    let member =
        |text: &str| op("group_actions_member", json!({ "text": text, "participants": launch() }));
    assert_eq!(member("user_leo"), json!("user_leo"));
    assert_eq!(member("LEO"), json!("user_leo"));
    assert_eq!(member("Austin"), Value::Null);
    let contacts = json!([{ "id": "user_austin", "name": "Austin", "source": "team" }]);
    let contact = |text: &str, participants: Value| {
        op(
            "group_actions_contact",
            json!({ "text": text, "contacts": contacts, "participants": participants, "me": "user_me" }),
        )
    };
    assert_eq!(contact("austin", json!([])), json!("user_austin"));
    // Else an active person or Chief of another conversation, never me, an invitee or an agent.
    let known = json!([
        person("user_me", "Lawrence"),
        person("user_aziz", "Aziz"),
        chief("agent_mux", "Mux"),
        { "id": "agent_x", "kind": "agent", "displayName": "Helper", "agentClass": "agent", "membership": "active" },
        { "id": "user_inv", "kind": "human", "displayName": "Ines", "membership": "invited" },
    ]);
    assert_eq!(contact("aziz", known.clone()), json!("user_aziz"));
    assert_eq!(contact("MUX", known.clone()), json!("agent_mux"));
    assert_eq!(contact("Lawrence", known.clone()), Value::Null);
    assert_eq!(contact("Helper", known.clone()), Value::Null);
    assert_eq!(contact("Ines", known), Value::Null);
}

#[test]
fn info_orders_me_first_and_gates_rename_add_and_replies() {
    let info = |facts: Value| op("group_actions_info", facts);
    let group = info(
        json!({ "isGroup": true, "ownerCloud": true, "me": "user_me", "participants": launch() }),
    );
    assert_eq!(group["members"], json!(["user_me", "user_aziz", "user_leo"]));
    assert_eq!(group["canRename"], json!(true));
    assert_eq!(group["canAddPeople"], json!(true));
    // A group without a Chief shows no Chiefs Reply row; adding a Chief shows it.
    assert_eq!(group["showsChiefReplies"], json!(false));
    let mut with_chief = launch();
    with_chief.as_array_mut().unwrap().push(chief("agent_mux", "Mux"));
    let chiefs = info(
        json!({ "isGroup": true, "ownerCloud": true, "me": "user_me", "participants": with_chief }),
    );
    assert_eq!(chiefs["showsChiefReplies"], json!(true));
    // A local group's owner has no setting.
    let local = info(json!({ "isGroup": true, "me": "user_me", "participants": with_chief }));
    assert_eq!(local["showsChiefReplies"], json!(false));
    // A direct message: no rename, no adding.
    let direct = info(
        json!({ "me": "user_me", "participants": [person("user_me", "Lawrence"), person("user_austin", "Austin")] }),
    );
    assert_eq!(direct["canRename"], json!(false));
    assert_eq!(direct["canAddPeople"], json!(false));
    // My Cloud Chief's conversation takes people though it is no group; nobody renames it.
    let mine = json!({ "ownerCloud": true, "myChiefLine": true, "declaredChief": true, "me": "user_me", "participants": [] });
    let mine = info(mine);
    assert_eq!(mine["canAddPeople"], json!(true));
    assert_eq!(mine["canRename"], json!(false));
    assert_eq!(mine["isMyCloudChief"], json!(true));
    // Without a me, or locally, it is not mine.
    assert_eq!(
        info(json!({ "ownerCloud": true, "myChiefLine": true }))["isMyCloudChief"],
        json!(false)
    );
    assert_eq!(
        info(json!({ "myChiefLine": true, "me": "user_me" }))["isMyCloudChief"],
        json!(false)
    );
    // A declared Chief group is someone's Chief conversation: no row, no rename.
    let theirs = info(
        json!({ "isGroup": true, "declaredChief": true, "ownerCloud": true, "me": "user_me", "participants": with_chief }),
    );
    assert_eq!(theirs["showsChiefReplies"], json!(false));
    assert_eq!(theirs["canRename"], json!(false));
    assert_eq!(theirs["canAddPeople"], json!(false));
}

#[test]
fn addable_skips_members_and_agents_in_a_chief_conversation() {
    let contacts = json!([
        { "id": "user_austin", "name": "Austin", "source": "team" },
        { "id": "user_leo", "name": "Leo", "source": "team" },
        { "id": "agent_mux", "name": "Mux", "source": "agent" },
    ]);
    let present = json!(["user_leo"]);
    assert_eq!(
        op("group_actions_addable", json!({ "contacts": contacts, "present": present })),
        json!([0, 2])
    );
    assert_eq!(
        op(
            "group_actions_addable",
            json!({ "contacts": contacts, "present": present, "peopleOnly": true })
        ),
        json!([0])
    );
}
