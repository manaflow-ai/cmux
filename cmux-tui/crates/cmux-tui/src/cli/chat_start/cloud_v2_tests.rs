use super::super::super::cloud_start_chat::ChatName;
use super::*;

fn request(words: &[&str]) -> Request {
    let words: Vec<String> = words.iter().map(|word| (*word).to_owned()).collect();
    match cloud_start_chat::parse(&words, || Ok(String::new())) {
        Ok(Parsed::Run(request)) => *request,
        _ => panic!("not a start: {words:?}"),
    }
}

#[test]
fn every_option_reaches_the_bridge_or_is_refused_before_a_start() {
    let mut asked = request(&["--prompt", "-v is broken\nfix it", "--model", "opus", "--wait"]);
    asked.size = Some("md".into());
    asked.repo = Some(("acme/web".into(), Some("main".into())));
    asked.chat_name = Some(ChatName { name: "fix".into(), force: false });
    asked.timeout = Duration::from_secs(90);
    assert!(not_possible(&asked).is_none());
    let words = bridge_words(&asked, Some("m_1"));
    assert_eq!(&words[..4], ["cloud", "start-chat", "--json", "--machine=m_1"]);
    for word in [
        "--prompt=-v is broken\nfix it",
        "--model=opus",
        "--size=md",
        "--repo=acme/web",
        "--ref=main",
        "--title=fix",
        "--wait",
        "--timeout=90",
    ] {
        assert!(words.iter().any(|given| given == word), "{word}: {words:?}");
    }
    assert!(!bridge_words(&request(&["--prompt", "hi"]), None).contains(&"--wait".to_owned()));

    let refused = |change: fn(&mut Request)| {
        let mut asked = request(&["--prompt", "hi"]);
        change(&mut asked);
        not_possible(&asked).map(|error| error.0)
    };
    assert_eq!(refused(|_| ()), None);
    for (option, change) in [
        ("--cwd", (|asked| asked.cwd = Some("/srv".into())) as fn(&mut Request)),
        ("--snapshot", |asked| asked.snapshot = Some("s".into())),
        ("--team", |asked| asked.team = Some("t".into())),
        ("--account", |asked| asked.account = Some("user:u".into())),
        ("--topic", |asked| asked.topic = Some("t".into())),
        ("--make-room", |asked| asked.make_room = true),
        ("--on vm:new:NAME", |asked| asked.machine = Machine::Named("dev".into())),
    ] {
        let said = refused(change).unwrap_or_default();
        assert!(said.starts_with(option) && said.contains("nothing was started"), "{said}");
    }
}

#[test]
fn a_vm_is_named_by_the_id_cloud_v2_gave_it() {
    let listed = json!({"machines": [
        {"machine_id": "vm-1", "title": "dev", "workspace": "cv2-m_abc"},
        {"machine_id": "vm-2", "title": "old", "workspace": null},
    ]});
    let on = |id: &str| on_machine(&Machine::Target(id.into()), &listed);
    assert_eq!(on("vm-1").unwrap().as_deref(), Some("m_abc"));
    assert_eq!(on_machine(&Machine::New, &Value::Null).unwrap(), None);
    let refused = on("vm-2").unwrap_err();
    assert_eq!(refused["code"], "chat_target.vm_without_chats");
    assert!(refused["message"].as_str().unwrap().starts_with("old "), "{refused}");
}

#[test]
fn the_answer_has_the_fields_a_cloud_start_always_had() {
    let asked = request(&["--prompt", "hi", "--model", "opus", "--wait"]);
    let said = json!({"thread_id": "th_1", "session_id": "s-1", "machine_id": "m_1", "sent": true,
                      "state": "ended", "reply": "Hello", "timed_out": false, "exit": 0});
    let answer = read_answer(&asked, Some(0), &said.to_string(), "").unwrap();
    for (key, value) in [
        ("target", json!("machine:m_1")),
        ("session_id", json!("s-1")),
        ("machine_id", json!("m_1")),
        ("reply", json!("Hello")),
        ("folder", json!("fresh")),
        ("model", json!("opus")),
        ("tab_id", Value::Null),
    ] {
        assert_eq!(answer[key], value, "{key}: {answer}");
    }
    assert!(answer.get("exit").is_none());

    let failed = |change: Value, code: i32| {
        let mut said = said.clone();
        for (key, value) in change.as_object().unwrap() {
            said[key.as_str()] = value.clone();
        }
        read_answer(&asked, Some(code), &said.to_string(), "").unwrap_err()
    };
    let late = failed(json!({"state": "running", "timed_out": true, "exit": 3}), 3);
    assert_eq!((&late["code"], &late["exit"]), (&json!("chat.wait_timeout"), &json!(3)));
    // The chat is there, so the caller learns its id with the failure.
    assert_eq!(late["details"]["answer"]["session_id"], "s-1");
    let lost = failed(json!({"state": "failed", "error": "no credits", "exit": 1}), 1);
    assert_eq!(
        (&lost["code"], &lost["message"]),
        (&json!("chat.turn_failed"), &json!("no credits"))
    );

    let refusal =
        r#"{"error": {"code": "cloud_machine_limit", "message": "You have 3 of 3 VMs."}}"#;
    let refused = read_answer(&asked, Some(1), "", refusal).unwrap_err();
    assert_eq!(refused["message"], "You have 3 of 3 VMs.");
    let silent = read_answer(&asked, None, "", "killed").unwrap_err();
    assert_eq!((&silent["code"], &silent["exit"]), (&json!("chat.cloud_unreachable"), &json!(1)));
}
