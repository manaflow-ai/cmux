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

#[test]
fn follow_flags_parse() {
    let args = parse(&words("--socket /s --chat a --follow --every-ms 250")).unwrap();
    assert!(args.follow);
    assert_eq!(args.every, Some(Duration::from_millis(250)));
    assert!(parse(&words("--follow --every-ms 0")).is_err());
    assert!(parse(&words("--follow --every-ms soon")).is_err());
}

fn answered(chat: &str, held: u64) -> BTreeMap<String, Chat> {
    let found = Chat { trees: vec![tree(&format!("chat-{chat}"), held)], unknown: Vec::new() };
    BTreeMap::from([(chat.to_owned(), found)])
}

#[test]
fn follow_prints_a_chat_only_when_its_answer_changed_and_ends_when_done() {
    let chats = words("a");
    let mut followed = Followed::default();
    let (first, ended) = followed.beat(&chats, Some(&answered("a", 10)));
    assert_eq!((first.len(), ended), (1, false));
    let line: Value = serde_json::from_str(&first[0]).unwrap();
    assert_eq!(
        (line["chat"].as_str(), line["status"]["full"]["held_bytes"].as_u64()),
        (Some("a"), Some(10))
    );
    let (same, ended) = followed.beat(&chats, Some(&answered("a", 10)));
    assert_eq!((same.len(), ended), (0, false), "an unchanged answer prints nothing");
    let (done, ended) = followed.beat(&chats, Some(&answered("a", 20)));
    assert_eq!((done.len(), ended), (1, true), "every byte held ends the follow");
}

#[test]
fn follow_says_unreachable_once_with_the_last_status_and_goes_on() {
    let chats = words("a");
    let mut followed = Followed::default();
    followed.beat(&chats, Some(&answered("a", 10)));
    let (gone, ended) = followed.beat(&chats, None);
    assert!(!ended, "an unreachable machine never ends the follow");
    let line: Value = serde_json::from_str(&gone[0]).unwrap();
    assert_eq!(line["unreachable"], true);
    assert_eq!(line["status"]["full"]["held_bytes"], 10, "the last status read stays");
    assert_eq!(followed.beat(&chats, None).0.len(), 0, "said once per episode");
    let (back, _) = followed.beat(&chats, Some(&answered("a", 10)));
    assert_eq!(back.len(), 1, "back: the line without `unreachable` is printed again");
    assert_eq!(serde_json::from_str::<Value>(&back[0]).unwrap().get("unreachable"), None);
}

#[test]
fn follow_ends_for_a_chat_the_machine_cannot_say() {
    let chats = words("a");
    let mut followed = Followed::default();
    let unknown = BTreeMap::from([("a".to_owned(), Chat::default())]);
    let (lines, ended) = followed.beat(&chats, Some(&unknown));
    assert_eq!((lines.len(), ended), (1, true));
    let never_reached = Followed::default().beat(&chats, None);
    assert_eq!(never_reached.1, false);
    assert!(never_reached.0[0].contains("\"unreachable\":true"));
}
