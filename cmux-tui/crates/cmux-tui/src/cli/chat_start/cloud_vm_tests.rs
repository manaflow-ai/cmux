use serde_json::json;

use super::super::super::cloud_start_chat::Machine;
use super::super::{Parsed, cloud_words, parse};
use super::{cloud_vm, new_cloud_chat_words};

/// `--on cloud` with AutoCloud on (G2): the person's agent VM though it is paused, where off it
/// makes a new VM; one still being made is refused (retry), never a second.
#[test]
fn on_cloud_with_autocloud_on_resumes_the_paused_agent_vm() {
    let paused = json!({"account": {"signed_in": true, "user": "user_a"}, "loaded": true,
        "machines": [{"machine_id": "vm_agent", "title": "cloud-chats", "status": "paused",
            "created_by": "user_a"}]});
    assert_eq!(cloud_vm(&paused, true), Ok(Machine::Target("vm_agent".into())));
    assert_eq!(cloud_vm(&paused, false), Ok(Machine::New));
    let making = json!({"account": {"signed_in": true}, "loaded": true, "machines": [],
        "creating": [{"status": "creating"}]});
    assert_eq!(cloud_vm(&making, true).unwrap_err()["code"], "chat_target.vm_starting");
    let out = json!({"account": {"signed_in": false}, "machines": []});
    assert_eq!(cloud_vm(&out, true).unwrap_err()["code"], "chat_target.signed_out");
}

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

/// The app's New Cloud Chat with a prompt, run from the CLI, is `cmux chat --on vm:new` with the
/// same words: one start, so both make the machine the same way.
#[test]
fn new_cloud_chat_with_a_prompt_is_cmux_chat_on_a_new_vm() {
    let action = words(&["action", "palette-new-cloud-chat", "--prompt", "hi", "--wait"]);
    let chat = words(&["chat", "--on", "vm:new", "--prompt", "hi", "--wait"]);
    assert_eq!(&*new_cloud_chat_words(&action), chat.as_slice());
    // The same parsed start, and so the same `cloud start-chat` words.
    let start = |all: &[String]| match parse(&all[1..], None).unwrap() {
        Parsed::Run(start) => start,
        Parsed::Help => panic!("help"),
    };
    let (from_action, from_chat) = (start(&new_cloud_chat_words(&action)), start(&chat));
    assert_eq!(from_action, from_chat);
    assert_eq!(
        cloud_words(&from_action, &Machine::New).unwrap(),
        cloud_words(&from_chat, &Machine::New).unwrap()
    );
    // The global words before it stay, and every spelling of the prompt counts.
    let global = words(&["--socket", "/tmp/s", "action", "palette-new-cloud-chat", "-p", "hi"]);
    assert_eq!(
        &*new_cloud_chat_words(&global),
        words(&["--socket", "/tmp/s", "chat", "--on", "vm:new", "-p", "hi"]).as_slice()
    );
    let joined = words(&["action", "palette-new-cloud-chat", "--prompt=hi"]);
    assert_eq!(new_cloud_chat_words(&joined)[..3], words(&["chat", "--on", "vm:new"]));
}

/// With no prompt the app opens its New Cloud Chat tab. Another action, or a prompt after `--`, is
/// not this start.
#[test]
fn new_cloud_chat_without_a_prompt_stays_the_apps_action() {
    for same in [
        &["action", "palette-new-cloud-chat"][..],
        &["action", "palette-new-cloud-chat", "--", "--prompt"],
        &["action", "palette-new-agent-chat", "--prompt", "hi"],
        &["chat", "--on", "vm:new", "--prompt", "hi"],
    ] {
        let same = words(same);
        assert_eq!(&*new_cloud_chat_words(&same), same.as_slice());
    }
}
