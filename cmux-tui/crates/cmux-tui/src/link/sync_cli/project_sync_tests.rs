use super::*;
use cmux_projection::sync_status::{CopyState, Counts};

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

fn tree(name: &str, held: u64) -> TreeStatus {
    let counts = |held| Counts { files: 2, bytes: 20, held_files: held / 10, held_bytes: held };
    TreeStatus {
        name: name.into(),
        at: format!("/w/{name}"),
        ..TreeStatus::of(counts(held), counts(held), 0, &CopyState::default())
    }
}

#[test]
fn flags_parse_and_unknown_ones_are_refused() {
    let args = parse(&words("--socket /s --chat a --chat b --name n --json")).unwrap();
    assert_eq!(args.socket, Some(PathBuf::from("/s")));
    assert_eq!((args.chats, args.names, args.json), (words("a b"), words("n"), true));
    assert!(parse(&words("--bogus")).is_err());
    assert!(parse(&words("--chat")).is_err());
}

#[test]
fn the_names_asked_are_the_chats_and_names_given_or_every_record() {
    let recorded = words("chat-x p1");
    let given = parse(&words("--chat a --name chat-a --name z")).unwrap();
    assert_eq!(names_to_ask(&given, &recorded), words("chat-a z"));
    assert_eq!(names_to_ask(&SyncArgs::default(), &recorded), recorded);
    assert_eq!((chat_of("chat-a"), chat_of("p1")), ("a", "p1"));
}

#[test]
fn an_old_daemon_or_an_unmounted_folder_is_unknown_not_an_error() {
    let old = tree_of("chat-a", Err(json!({"ok": false, "error": "unknown command"})));
    let unknown = old.unwrap_err();
    assert_eq!(unknown["name"], "chat-a");
    assert!(unknown["error"].as_str().unwrap().contains("does not serve"));
    let gone = tree_of(
        "chat-a",
        Err(json!({"ok": false, "error_code": "projection.unknown", "error": "not mounted"})),
    );
    assert_eq!(gone.unwrap_err()["error"], "not mounted");
    let data = serde_json::to_value(SyncStatus::of(vec![tree("chat-a", 20)])).unwrap();
    let trees = tree_of("chat-a", Ok(json!({"ok": true, "data": data}))).unwrap();
    assert_eq!(trees.len(), 1);
}

#[test]
fn the_json_is_one_status_per_chat_and_a_line_each() {
    let mut chats = BTreeMap::new();
    chats.insert(
        "a".to_owned(),
        Chat { trees: vec![tree("chat-a", 20), tree("chat-a", 10)], unknown: Vec::new() },
    );
    chats.insert(
        "b".to_owned(),
        Chat { trees: Vec::new(), unknown: vec![json!({"name": "chat-b", "error": "old"})] },
    );
    let value = chats_json(&chats);
    assert_eq!(value["schema"], SCHEMA);
    assert_eq!(value["chats"][0]["chat"], "a");
    assert_eq!(value["chats"][0]["status"]["state"], "syncing");
    assert_eq!(value["chats"][0]["status"]["trees"].as_array().map(Vec::len), Some(2));
    assert_eq!(value["chats"][1]["status"], Value::Null);
    let line = chat_line("a", &chats["a"]);
    assert!(line.starts_with("a  syncing  working set 3/4 files"), "{line}");
    assert!(line.contains("full 75.0%"), "{line}");
    assert_eq!(chat_line("b", &chats["b"]), "b  unknown  (old)");
    let done = Chat { trees: vec![tree("chat-c", 20)], unknown: Vec::new() };
    assert!(chat_line("c", &done).contains("c  ready") && chat_line("c", &done).contains("done"));
}

#[test]
fn eta_reads_as_seconds_minutes_or_hours() {
    assert_eq!(
        (eta_text(45), eta_text(61), eta_text(3725)),
        ("45s".into(), "2m".into(), "1h 2m".into())
    );
}
