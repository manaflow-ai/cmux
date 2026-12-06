use super::*;

fn w(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn parses_every_place_and_refuses_the_rest() {
    for on in ["local", "cloud", "auto", "AutoCloud", "here"] {
        let parsed = parse_in(&w(&format!("s-1 --on {on}")), None).unwrap();
        assert_eq!(
            parsed,
            Parsed::Run { session: "s-1".into(), on: on.into(), reason: None, wait: false }
        );
    }
    assert!(parse_in(&w("s-1 --on mars"), None).is_err());
    assert!(parse_in(&w("s-1"), None).is_err());
    assert!(parse_in(&w("--on cloud"), None).is_err());
    assert_eq!(parse_in(&w("--help"), None).unwrap(), Parsed::Help);
    assert_eq!(
        parse_in(&w("s-1 --to cloud --reason why"), None).unwrap(),
        Parsed::Run {
            session: "s-1".into(),
            on: "cloud".into(),
            reason: Some("why".into()),
            wait: false
        }
    );
}

#[test]
fn an_agents_shell_moves_its_own_chat_with_no_session() {
    let own = || Some("@".to_owned());
    assert_eq!(
        parse_in(&w("--on auto"), own()).unwrap(),
        Parsed::Run { session: "@".into(), on: "auto".into(), reason: None, wait: false }
    );
    // A named chat is that chat, in a chat too.
    assert_eq!(
        parse_in(&w("s-2 --on local"), own()).unwrap(),
        Parsed::Run { session: "s-2".into(), on: "local".into(), reason: None, wait: false }
    );
    assert!(parse_in(&w("--on cloud"), None).is_err(), "outside a chat SESSION is required");
}

#[test]
fn a_move_off_the_mac_with_no_cloud_machine_is_found_in_acpmuxs_error() {
    // acpmux's error carries the store's reason inside its message text.
    let error = serde_json::json!({"code":"acpmux.failed","message":"cmux acp session place s-1 --on cloud --json: {\"error\":{\"code\":\"runtime\",\"data\":{\"reason\":\"auto.no_machine\",\"retryable\":false}}}","details":{},"retryable":false});
    assert!(no_machine(&error));
    assert!(!no_machine(&serde_json::json!({"code":"acpmux.failed","message":"auto.fenced"})));
    for on in ["cloud", "auto", "AutoCloud", "auto-cloud"] {
        assert!(goes_off_the_mac(on), "{on}");
    }
    for on in ["local", "here", "mac", "laptop"] {
        assert!(!goes_off_the_mac(on), "{on}");
    }
}

#[test]
fn a_machine_setup_made_or_found_lets_the_move_run_again() {
    assert!(machine_ready(&serde_json::json!({"state":"ok"})));
    assert!(machine_ready(&serde_json::json!({"state":"changed"})));
    for state in ["needs_user", "planned", "not_applicable", "failed"] {
        assert!(!machine_ready(&serde_json::json!({"state": state})), "{state}");
    }
}

#[test]
fn no_machine_yet_says_what_the_person_does() {
    let setup = serde_json::json!({"state":"needs_user","user_action":{"kind":"wait","text":"The Cloud machine is on its way","command":"cmux setup cloud-machine"}});
    let answer = needs_machine(&serde_json::json!({"code":"acpmux.failed"}), setup);
    assert_eq!(answer["code"], "chat_move.no_machine");
    assert_eq!(answer["details"]["needs_person"], true);
    assert_eq!(answer["details"]["fix"], "cmux setup cloud-machine");
    assert!(answer["message"].as_str().unwrap().contains("on its way"));
    let failed = needs_machine(
        &serde_json::json!({}),
        serde_json::json!({"state":"failed","message":"no app"}),
    );
    assert!(failed["message"].as_str().unwrap().contains("no app"));
}

#[test]
fn wait_waits_for_the_persons_answer() {
    assert_eq!(
        parse_in(&w("s-1 --on cloud --wait"), None).unwrap(),
        Parsed::Run { session: "s-1".into(), on: "cloud".into(), reason: None, wait: true }
    );
}

#[test]
fn every_spelling_of_auto_is_autocloud_behind_the_labs_flag() {
    for on in ["auto", "AutoCloud", "auto-cloud", "auto_cloud"] {
        assert!(is_auto(on), "{on}");
    }
    for on in ["local", "cloud", "here", "mac"] {
        assert!(!is_auto(on), "{on}");
    }
    assert!(!USAGE.contains("auto"), "the usage offers only local and cloud");
}

fn info(moving: serde_json::Value, here: bool) -> serde_json::Value {
    serde_json::json!({"autoSession": {"moving": moving, "here": here}, "moveProgress": null})
}

#[test]
fn wait_reads_the_chat_until_its_move_is_over() {
    let first = serde_json::json!({"status": "moving", "to": "cloud"});
    let mut answers = vec![
        info("cloud".into(), true),
        info("cloud".into(), true),
        info(serde_json::Value::Null, false),
    ]
    .into_iter();
    let mut reads = 0;
    let landed = wait_landed(&first, "cloud", Duration::from_secs(5), Duration::ZERO, || {
        reads += 1;
        Ok(answers.next().unwrap())
    })
    .unwrap();
    assert_eq!(reads, 3);
    assert_eq!(landed["status"], "moved");
    assert_eq!(landed["autoSession"]["here"], false);
}

#[test]
fn wait_says_when_the_chat_stayed_or_is_still_moving() {
    let first = serde_json::json!({"status": "moving", "to": "cloud"});
    let stayed = wait_landed(&first, "cloud", Duration::from_secs(5), Duration::ZERO, || {
        Ok(info(serde_json::Value::Null, true))
    })
    .unwrap_err();
    assert_eq!(stayed["code"], "chat_move.not_moved");
    let still =
        wait_landed(&first, "cloud", Duration::from_millis(30), Duration::from_millis(10), || {
            Ok(info("cloud".into(), true))
        })
        .unwrap_err();
    assert_eq!(still["code"], "chat_move.still_moving");
    // Home to the Mac: here is where it lands.
    let home = serde_json::json!({"status": "moving", "to": "local"});
    let landed = wait_landed(&home, "local", Duration::from_secs(5), Duration::ZERO, || {
        Ok(serde_json::json!({"result": info(serde_json::Value::Null, true)}))
    })
    .unwrap();
    assert_eq!(landed["status"], "moved");
}
