//! The `cloud_*` tools (mcp/cloud_tools.rs): which app actions each runs, with which target and
//! arguments, and the take-over refusal.

use super::*;

fn answers(list: &[(&str, Result<Value, Value>)]) -> BTreeMap<String, Result<Value, Value>> {
    list.iter().map(|(action, answer)| ((*action).to_owned(), answer.clone())).collect()
}

fn exec(stdout: &str) -> Result<Value, Value> {
    Ok(json!({"exit_code": 0, "stdout": stdout, "stderr": ""}))
}

fn holder(holder: &str) -> Result<Value, Value> {
    Ok(json!({"machine": "vm-1", "holder": holder, "since_ms": 1_700_000_000_000_i64}))
}

/// The `action.run` params the app got, in order.
fn app_runs(server: &Server<Fake>) -> Vec<Value> {
    sent_of(server, "app")
        .into_iter()
        .filter(|sent| sent["method"] == "action.run")
        .map(|sent| sent["params"].clone())
        .collect()
}

fn serve(fake: Fake) -> Server<Fake> {
    Server::new(fake, None)
}

#[test]
fn the_cloud_tools_are_listed_with_short_descriptions() {
    let mut server = serve(Fake::default());
    let tools = server.list();
    for name in [
        "cloud_machines",
        "cloud_chat_start",
        "cloud_chat_send",
        "cloud_chat_status",
        "cloud_computer",
        "cloud_computer_control",
    ] {
        let tool =
            tools.iter().find(|tool| tool["name"] == name).unwrap_or_else(|| panic!("{name}"));
        assert!(tool["description"].as_str().unwrap().len() < 300, "{name}");
        assert_eq!(tool["inputSchema"]["additionalProperties"], false, "{name}");
    }
}

#[test]
fn cloud_machines_lists_the_apps_machines_and_no_chief_computer() {
    let fake = Fake {
        action_answers: answers(&[(
            "cloud list-machines",
            Ok(json!({"loaded": true, "account": {"signed_in": true}, "machines": [
                {"machine_id": "vm-1", "target": "machine:vm-1", "title": "dev", "status": "running",
                 "workspaces": [{"id": "w"}]},
            ]})),
        )]),
        ..Fake::default()
    };
    let mut server = serve(fake);
    let listed = call(&mut server, "cloud_machines", json!({}));
    assert_eq!(listed["isError"], false, "{listed}");
    let content = &listed["structuredContent"];
    // Chief computers are out of scope for now (local chiefs only); revisit later.
    assert!(content.get("computer").is_none(), "{content}");
    assert_eq!(content["signed_in"], true);
    assert_eq!(
        content["machines"],
        json!([{"machine_id": "vm-1", "target": "machine:vm-1", "title": "dev", "status": "running"}])
    );
    let run = &app_runs(&server)[0];
    assert_eq!(
        (run["action"].as_str(), run["cli"].as_bool()),
        (Some("cloud list-machines"), Some(true))
    );
    assert_eq!(run["origin"], "mcp");
}

#[test]
fn an_input_op_reads_the_lease_then_drives_cmux_cua_on_the_named_machine() {
    let fake = Fake {
        action_answers: answers(&[
            ("cloud.computerControl", holder("chief")),
            ("cloud exec", exec("{\"ok\":true}")),
        ]),
        ..Fake::default()
    };
    let mut server = serve(fake);
    let clicked = call(
        &mut server,
        "cloud_computer",
        json!({"op": "click", "machine": "machine:vm-1", "x": 10, "y": 20}),
    );
    assert_eq!(clicked["isError"], false, "{clicked}");
    assert_eq!(clicked["structuredContent"]["machine"], "machine:vm-1");
    assert_eq!(clicked["structuredContent"]["result"], json!({"ok": true}));
    let runs = app_runs(&server);
    assert_eq!(runs.len(), 2, "{runs:?}");
    assert_eq!(runs[0]["action"], "cloud.computerControl");
    assert!(runs[0].get("cli").is_none(), "the lease is run by its action id");
    assert_eq!(runs[0]["args"], json!({"machine": "vm-1", "action": "status"}));
    assert_eq!(runs[1]["action"], "cloud exec");
    assert_eq!(runs[1]["target"], "machine:vm-1");
    let script = runs[1]["args"]["command"].as_str().unwrap();
    assert!(script.contains("sudo -n systemctl start cmux-agent-cua.service"), "{script}");
    assert!(script.contains("set_config '{\"capture_scope\":\"desktop\"}'"), "{script}");
    assert!(script.ends_with("cua click '{\"button\":\"left\",\"x\":10,\"y\":20}'"), "{script}");

    // Named keys and typed text are one quoted JSON word each.
    let mut server = serve(Fake {
        action_answers: answers(&[
            ("cloud.computerControl", holder("chief")),
            ("cloud exec", exec("")),
        ]),
        ..Fake::default()
    });
    let typed = call(
        &mut server,
        "cloud_computer",
        json!({"op": "type", "machine": "machine:vm-2", "text": "it's $HOME"}),
    );
    assert_eq!(typed["isError"], false, "{typed}");
    let keyed = call(
        &mut server,
        "cloud_computer",
        json!({"op": "key", "machine": "vm-2", "keys": "ctrl+L"}),
    );
    assert_eq!(keyed["isError"], false, "{keyed}");
    let execs = app_runs(&server)
        .into_iter()
        .filter(|run| run["action"] == "cloud exec")
        .collect::<Vec<_>>();
    assert_eq!(execs[0]["target"], "machine:vm-2");
    assert!(
        execs[0]["args"]["command"]
            .as_str()
            .unwrap()
            .ends_with("cua_win '' type_text '{\"text\":\"it'\\''s $HOME\"}'"),
        "{}",
        execs[0]["args"]["command"]
    );
    assert!(
        execs[1]["args"]["command"]
            .as_str()
            .unwrap()
            .ends_with("cua_win '' hotkey '{\"keys\":[\"ctrl\",\"l\"]}'"),
        "{}",
        execs[1]["args"]["command"]
    );
}

#[test]
fn while_the_person_has_control_every_op_is_refused_screenshots_too() {
    let fake = Fake {
        action_answers: answers(&[
            ("cloud.computerControl", holder("human")),
            ("cloud exec", exec("")),
            ("cloud file-read", Ok(json!({"data_base64": "iVBORw0K"}))),
        ]),
        ..Fake::default()
    };
    let mut server = serve(fake);
    for arguments in [
        json!({"op": "click", "machine": "vm-1", "x": 1, "y": 1}),
        json!({"op": "type", "machine": "vm-1", "text": "x"}),
        json!({"op": "open_url", "machine": "vm-1", "url": "https://example.com"}),
        json!({"op": "screenshot", "machine": "vm-1"}),
        json!({"op": "list_windows", "machine": "vm-1"}),
    ] {
        let refused = call(&mut server, "cloud_computer", arguments.clone());
        assert_eq!(refused["isError"], true, "{arguments}");
        let error = &refused["structuredContent"]["error"];
        assert_eq!(error["code"], "computer.human_has_control", "{arguments}");
        assert_eq!(error["details"]["control"]["holder"], "human");
        assert_eq!(refused["structuredContent"]["state"], "not_run");
    }
    assert!(
        app_runs(&server).iter().all(|run| run["action"] == "cloud.computerControl"),
        "nothing reached the machine"
    );
}

#[test]
fn a_screenshot_reads_the_lease_then_the_chief_holding_it_gets_the_image() {
    let fake = Fake {
        action_answers: answers(&[
            ("cloud.computerControl", holder("chief")),
            ("cloud exec", exec("")),
            ("cloud file-read", Ok(json!({"data_base64": "iVBORw0K"}))),
        ]),
        ..Fake::default()
    };
    let mut server = serve(fake);
    let shot = call(&mut server, "cloud_computer", json!({"op": "screenshot", "machine": "vm-1"}));
    assert_eq!(shot["isError"], false, "{shot}");
    assert_eq!(
        shot["content"][1],
        json!({"type": "image", "data": "iVBORw0K", "mimeType": "image/png"})
    );
    let runs = app_runs(&server);
    assert_eq!(runs.len(), 3, "{runs:?}");
    assert_eq!(runs[0]["action"], "cloud.computerControl");
    assert_eq!(runs[0]["args"], json!({"machine": "vm-1", "action": "status"}));
    assert_eq!(runs[1]["action"], "cloud exec");
    assert!(runs[1]["args"]["command"].as_str().unwrap().contains("get_desktop_state"));
    assert_eq!(runs[2]["action"], "cloud file-read");
    assert_eq!(runs[2]["target"], "machine:vm-1");
}

#[test]
fn an_app_without_the_lease_runs_input_and_another_failure_refuses_it() {
    let missing = json!({"code": "action.not_found", "message": "unknown action"});
    let mut server = serve(Fake {
        action_answers: answers(&[
            ("cloud.computerControl", Err(missing)),
            ("cloud exec", exec("")),
        ]),
        ..Fake::default()
    });
    let moved = call(
        &mut server,
        "cloud_computer",
        json!({"op": "move", "machine": "vm-1", "x": 5, "y": 6}),
    );
    assert_eq!(moved["isError"], false, "{moved}");

    let down = json!({"code": "cloud.unavailable", "message": "the app is restarting"});
    let mut server = serve(Fake {
        action_answers: answers(&[("cloud.computerControl", Err(down)), ("cloud exec", exec(""))]),
        ..Fake::default()
    });
    let refused = call(
        &mut server,
        "cloud_computer",
        json!({"op": "move", "machine": "vm-1", "x": 5, "y": 6}),
    );
    assert_eq!(refused["isError"], true);
    assert!(app_runs(&server).iter().all(|run| run["action"] != "cloud exec"));

    // No machine named: nothing runs (a Chief has no computer of its own to default to).
    let mut server = serve(Fake::default());
    let unnamed = call(&mut server, "cloud_computer", json!({"op": "screenshot"}));
    assert_eq!(unnamed["structuredContent"]["error"]["code"], "validation.invalid");
    assert!(app_runs(&server).is_empty());
}

#[test]
fn computer_control_asks_the_person_and_hands_back_through_the_apps_lease() {
    let mut server = serve(Fake {
        action_answers: answers(&[("cloud.computerControl", holder("human"))]),
        ..Fake::default()
    });
    let asked = call(
        &mut server,
        "cloud_computer_control",
        json!({"action": "request_human", "machine": "vm-1", "reason": "Sign in to Gmail"}),
    );
    assert_eq!(asked["isError"], false, "{asked}");
    assert_eq!(asked["structuredContent"]["holder"], "human");
    let back = call(
        &mut server,
        "cloud_computer_control",
        json!({"action": "hand_back", "machine": "machine:vm-3"}),
    );
    assert_eq!(back["isError"], false, "{back}");
    let runs = app_runs(&server);
    assert_eq!(
        runs[0]["args"],
        json!({"machine": "vm-1", "action": "request_human", "reason": "Sign in to Gmail"})
    );
    assert_eq!(runs[1]["args"], json!({"machine": "vm-3", "action": "hand_back"}));
    for arguments in [
        json!({"action": "take_over", "machine": "vm-1"}),
        json!({"action": "status", "machine": "vm-1", "reason": "x"}),
        json!({"action": "status"}),
    ] {
        let refused = call(&mut server, "cloud_computer_control", arguments.clone());
        assert_eq!(
            refused["structuredContent"]["error"]["code"], "validation.invalid",
            "{arguments}"
        );
    }
}

/// Chief computers are out of scope for now (local chiefs only); revisit later.
/// A Chief reaches no computer of its own: `chief:<id>` is no machine, nothing runs, and the app's
/// `cloud.chiefComputer` is no MCP tool.
#[test]
fn a_chief_cannot_reach_a_chief_computer() {
    let mut server = serve(Fake::default());
    for (tool, arguments) in [
        ("cloud_computer", json!({"op": "screenshot", "machine": "chief:conv_mario"})),
        ("cloud_computer", json!({"op": "click", "x": 3, "y": 4})),
        ("cloud_computer_control", json!({"action": "status", "machine": "chief:conv_mario"})),
    ] {
        let refused = call(&mut server, tool, arguments.clone());
        assert_eq!(refused["isError"], true, "{arguments}");
        assert_eq!(
            refused["structuredContent"]["error"]["code"], "validation.invalid",
            "{arguments}"
        );
    }
    assert!(app_runs(&server).is_empty());
}

// Chief computers are out of scope for now (local chiefs only); revisit later.
// /// A Chief of this Mac's own computer (engine.json `computer` `chief:<id>`): every op goes to the
// /// app's `cloud.chiefComputer`, which asks the Worker as the signed-in owner; nothing runs `cloud exec`.
// #[test]
// fn the_chiefs_own_computer_runs_each_op_through_the_apps_own_computer_action() {
//     let mut server = serve(Fake {
//         chief_computer: Some("chief:conv_mario".into()),
//         action_answers: answers(&[(
//             "cloud.chiefComputer",
//             Ok(
//                 json!({"done": "click", "image": "/9j/4AAQ", "screen": {"width": 1280, "height": 800}, "windows": [{"title": "Chrome"}]}),
//             ),
//         )]),
//         ..Fake::default()
//     });
//     let listed = call(&mut server, "cloud_machines", json!({}));
//     assert_eq!(listed["structuredContent"]["computer"], "chief:conv_mario", "{listed}");
//     let clicked = call(&mut server, "cloud_computer", json!({"op": "click", "x": 3, "y": 4}));
//     assert_eq!(clicked["isError"], false, "{clicked}");
//     assert_eq!(clicked["structuredContent"]["machine"], "chief:conv_mario");
//     let shot = call(&mut server, "cloud_computer", json!({"op": "screenshot"}));
//     assert_eq!(
//         shot["content"][1],
//         json!({"type": "image", "data": "/9j/4AAQ", "mimeType": "image/jpeg"})
//     );
//     let windows = call(&mut server, "cloud_computer", json!({"op": "list_windows"}));
//     assert_eq!(windows["structuredContent"]["result"], json!([{"title": "Chrome"}]));
//     let opened = call(
//         &mut server,
//         "cloud_computer",
//         json!({"op": "open_url", "url": "https://example.com"}),
//     );
//     assert_eq!(opened["isError"], false, "{opened}");
//     let runs: Vec<Value> = app_runs(&server)
//         .into_iter()
//         .filter(|run| run["action"] != "cloud list-machines")
//         .collect();
//     assert!(runs.iter().all(|run| run["action"] == "cloud.chiefComputer"), "{runs:?}");
//     let args: Vec<(Value, Value)> = runs
//         .iter()
//         .map(|run| {
//             let fields: Value =
//                 serde_json::from_str(run["args"]["args"].as_str().unwrap()).unwrap();
//             (run["args"]["op"].clone(), fields)
//         })
//         .collect();
//     assert_eq!(runs[0]["args"]["chief"], "chief:conv_mario");
//     assert_eq!(args[0], (json!("click"), json!({"x": 3, "y": 4, "shot": false})));
//     assert_eq!(args[1], (json!("screenshot"), json!({})));
//     assert_eq!(args[2], (json!("windows"), json!({})));
//     assert_eq!(args[3], (json!("open"), json!({"url": "https://example.com", "shot": false})));
//     // A machine named in the call still goes to that machine, not the Chief's own computer.
//     let mut server = serve(Fake {
//         chief_computer: Some("chief:conv_mario".into()),
//         action_answers: answers(&[
//             ("cloud.computerControl", holder("chief")),
//             ("cloud exec", exec("")),
//         ]),
//         ..Fake::default()
//     });
//     let moved = call(
//         &mut server,
//         "cloud_computer",
//         json!({"op": "move", "machine": "machine:vm-1", "x": 5, "y": 6}),
//     );
//     assert_eq!(moved["isError"], false, "{moved}");
//     assert!(app_runs(&server).iter().all(|run| run["action"] != "cloud.chiefComputer"));
// }
//
// /// While the person holds the Chief's own computer the Worker refuses every op, and the tool says so;
// /// the lease tool asks and hands back through the same action.
// #[test]
// fn the_chiefs_own_computer_is_refused_while_the_person_holds_it_and_its_lease_goes_through_the_app()
// {
//     let held = json!({"code": "computer.human_has_control", "message": "the person is using your computer"});
//     let mut server = serve(Fake {
//         chief_computer: Some("chief:conv_mario".into()),
//         action_answers: answers(&[("cloud.chiefComputer", Err(held))]),
//         ..Fake::default()
//     });
//     let refused = call(&mut server, "cloud_computer", json!({"op": "type", "text": "x"}));
//     assert_eq!(refused["isError"], true);
//     assert_eq!(
//         refused["structuredContent"]["error"]["code"], "computer.human_has_control",
//         "{refused}"
//     );
//
//     let mut server = serve(Fake {
//         chief_computer: Some("chief:conv_mario".into()),
//         action_answers: answers(&[(
//             "cloud.chiefComputer",
//             Ok(json!({"control": {"holder": "human", "by": "chief"}})),
//         )]),
//         ..Fake::default()
//     });
//     let asked = call(
//         &mut server,
//         "cloud_computer_control",
//         json!({"action": "request_human", "reason": "Sign in"}),
//     );
//     assert_eq!(asked["isError"], false, "{asked}");
//     assert_eq!(asked["structuredContent"]["control"]["holder"], "human");
//     let status = call(&mut server, "cloud_computer_control", json!({"action": "status"}));
//     assert_eq!(status["isError"], false, "{status}");
//     let runs = app_runs(&server);
//     assert_eq!(runs[0]["args"]["op"], "request_human");
//     assert_eq!(runs[0]["args"]["args"], json!({"reason": "Sign in"}).to_string());
//     assert_eq!(runs[1]["args"]["op"], "control");
// }

#[test]
fn chat_send_and_status_run_acp_on_the_machine() {
    let mut server = serve(Fake {
        action_answers: answers(&[(
            "cloud exec",
            exec(
                "@@history\n{\"turns\":[{\"seq\":4,\"status\":\"completed\",\"endedAt\":9}]}\n\
                 @@send\nqueued\n@@exit 0\n",
            ),
        )]),
        ..Fake::default()
    });
    let sent = call(
        &mut server,
        "cloud_chat_send",
        json!({"machine": "machine:vm-1", "session": "sess-1", "prompt": "next"}),
    );
    assert_eq!(sent["isError"], false, "{sent}");
    assert_eq!(sent["structuredContent"]["after"], 4);
    assert_eq!(sent["structuredContent"]["sent"], true);
    let run = &app_runs(&server)[0];
    assert_eq!(
        (run["action"].as_str(), run["target"].as_str()),
        (Some("cloud exec"), Some("machine:vm-1"))
    );
    assert!(run["args"]["command"].as_str().unwrap().contains("acp send --no-wait sess-1 -"));

    let mut server = serve(Fake {
        action_answers: answers(&[(
            "cloud exec",
            exec(
                "@@wait 0\n@@history\n{\"turns\":[{\"seq\":5,\"status\":\"completed\",\"endedAt\":9}]}\n\
                 @@last\n{\"replies\":[\"done\"]}\n@@lastexit 0\n",
            ),
        )]),
        ..Fake::default()
    });
    let status = call(
        &mut server,
        "cloud_chat_status",
        json!({"machine": "vm-1", "session": "sess-1", "after": 4, "wait_s": 20}),
    );
    assert_eq!(status["isError"], false, "{status}");
    assert_eq!(status["structuredContent"]["state"], "ended");
    assert_eq!(status["structuredContent"]["reply"], "done");
    assert!(
        app_runs(&server)[0]["args"]["command"]
            .as_str()
            .unwrap()
            .contains("acp wait sess-1 --timeout 20")
    );
    // The turn before `after` is not this prompt's.
    let older = call(
        &mut server,
        "cloud_chat_status",
        json!({"machine": "vm-1", "session": "sess-1", "after": 5}),
    );
    assert_eq!(older["structuredContent"]["state"], "starting");
}

#[test]
fn chat_start_runs_the_start_chat_chain_through_the_apps_actions() {
    let mut server = serve(Fake {
        action_answers: answers(&[
            ("cloud list-machines", Ok(json!({"account": {"signed_in": true}, "machines": []}))),
            (
                "cloud start-session",
                Ok(json!({"machine_id": "vm-1", "session_id": "sess-1", "workspace_id": "ws_1",
                          "tab_id": "tab-1"})),
            ),
            ("cloud exec", exec("@@history\n{\"turns\":[]}\n@@send\nqueued\n@@exit 0\n")),
        ]),
        ..Fake::default()
    });
    let started = call(
        &mut server,
        "cloud_chat_start",
        json!({"prompt": "Run the tests", "machine": "machine:vm-1", "agent": "codex"}),
    );
    assert_eq!(started["isError"], false, "{started}");
    let content = &started["structuredContent"];
    assert_eq!(
        (content["machine_id"].as_str(), content["session_id"].as_str()),
        (Some("vm-1"), Some("sess-1"))
    );
    assert_eq!(content["follow_up"]["send"], "cmux chat send sess-1 'PROMPT' --wait");
    assert_eq!(
        content["follow_up"]["status"],
        "cmux cloud chat status --target machine:vm-1 --session sess-1 --wait 20"
    );
    let runs = app_runs(&server);
    assert_eq!(
        runs.iter().map(|run| run["action"].as_str().unwrap()).collect::<Vec<_>>(),
        ["cloud list-machines", "cloud start-session", "cloud exec"]
    );
    assert_eq!(runs[1]["target"], "machine:vm-1");
    assert_eq!(runs[1]["args"], json!({"agent": "codex"}));
    assert!(runs[2]["args"]["command"].as_str().unwrap().contains("'Run the tests'"));

    let refused = call(&mut server, "cloud_chat_start", json!({"prompt": "x", "cwd": "relative"}));
    assert_eq!(refused["structuredContent"]["error"]["code"], "validation.invalid");
}
