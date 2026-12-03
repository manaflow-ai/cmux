use super::*;
use std::collections::HashMap;

fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
    let map: HashMap<String, String> =
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    move |key| map.get(key).cloned()
}

fn object(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

#[test]
fn only_an_agent_with_no_terminal_and_no_app_carries_calls() {
    let agent = env(&[("CMUX_AGENT_SESSION", "acp_1")]);
    assert_eq!(carried_session(&agent, false).as_deref(), Some("acp_1"));
    // An app owns the daemon (a Mac): it places the chat itself.
    assert_eq!(carried_session(&agent, true), None);
    // An agent in a terminal of this daemon is placed by its terminal.
    let in_terminal = env(&[("CMUX_AGENT_SESSION", "acp_1"), ("CMUX_TUI_TERMINAL_ID", "term_1")]);
    assert_eq!(carried_session(&in_terminal, false), None);
    // A person's shell, or an empty session.
    assert_eq!(carried_session(&env(&[]), false), None);
    assert_eq!(carried_session(&env(&[("CMUX_AGENT_SESSION", "")]), false), None);
}

#[test]
fn own_place_calls_are_carried_and_named_objects_stay_here() {
    let rename = object(
        json!({"machine":"current","session":"current","workspace":"current","name":"Build"}),
    );
    assert_eq!(forwarded("workspace.rename", &rename), Some(rename.clone()));
    let tab = object(json!({"tab":"caller","name":"Docs"}));
    assert!(forwarded("tab.rename", &tab).is_some());
    let notify = object(json!({"title":"Done","body":"tests pass"}));
    assert!(forwarded("notification.create", &notify).is_some());
    // An explicit id names an object of this machine: it runs here.
    for params in [
        json!({"workspace":"ws_1a","name":"x"}),
        json!({"workspace":"current","session":"other","name":"x"}),
        json!({"title":"t","body":"b","terminal_id":"term_9"}),
    ] {
        assert_eq!(forwarded("workspace.rename", &object(params.clone())), None, "{params}");
        assert_eq!(forwarded("notification.create", &object(params.clone())), None, "{params}");
    }
    // Everything else is never carried: it acts on this machine, as before.
    for operation in
        ["terminal.input.write", "pane.run", "workspace.create", "settings.set", "tab.focus"]
    {
        assert_eq!(
            forwarded(operation, &object(json!({"workspace":"current"}))),
            None,
            "{operation}"
        );
    }
}

#[test]
fn the_apps_answer_is_a_result_a_refusal_or_no_app() {
    assert_eq!(
        answer_of(&json!({"result":{"workspace_name":"Build"}})),
        Answer::Done(json!({"workspace_name":"Build"}))
    );
    assert_eq!(
        answer_of(&json!({"refused":{"code":"host_call.no_app","message":"x"}})),
        Answer::NoApp
    );
    let Answer::Refused(error) =
        answer_of(&json!({"refused":{"code":"cloud_policy.denied","message":"types on this Mac"}}))
    else {
        panic!("a refusal")
    };
    assert_eq!(error["code"], "cloud_policy.denied");
    assert_eq!(error["message"], "types on this Mac");
}
