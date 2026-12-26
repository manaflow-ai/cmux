//! A signed-in browser's channel (`web-browser-lane-v1` on a unix carrier stream) reaches only the
//! hosted page's commands and params; everything else is refused.

use super::super::agent_session_attach_tests::{
    Client, FakeAcpmux, SESSION, WAIT, agent_tab, mux_with, terminal_pane,
};
use super::super::*;
use super::{COMMANDS, FIELDS, OPERATIONS};

const APP: &str = "install:mac";

/// As the machine's carrier marks a browser's connection, then as the page declares itself.
fn browser(label: &str) -> (FakeAcpmux, Arc<Mux>, Client) {
    let fake = FakeAcpmux::start(label);
    let mux = mux_with(&fake, label);
    let mut client = Client::connect(&mux, label);
    let marked = client.request(json!({"cmd":"set-client-info","name":"Browser","remote":true,
        "capabilities":["web-browser-lane-v1"]}));
    assert_eq!((&marked["ok"], &marked["data"]["web_lane"]), (&json!(true), &json!(true)));
    assert!(marked["data"].get("acpmux_socket").is_none(), "{marked}");
    let declared =
        client.request(json!({"cmd":"set-client-info","name":"Browser","kind":"browser",
        "device_kind":"browser","device_name":"Browser",
        "capabilities":["conversation-tabs-v1","agent-session-tabs-v1"]}));
    assert_eq!(declared["ok"], json!(true), "{declared}");
    (fake, mux, client)
}

fn denied(client: &mut Client, frame: Value) {
    let reply = client.request(frame.clone());
    assert_eq!(reply["error_code"], json!("remote_denied"), "{frame} -> {reply}");
}

fn passes(client: &mut Client, frame: Value) -> Value {
    let reply = client.request(frame.clone());
    assert_ne!(reply["error_code"], json!("remote_denied"), "{frame} -> {reply}");
    reply
}

#[test]
fn the_pages_commands_pass() {
    let (_fake, mux, mut client) = browser("web-allowed");
    let (terminal, _) = terminal_pane(&mux);
    for frame in [
        json!({"cmd":"identify"}),
        json!({"cmd":"ping"}),
        json!({"cmd":"subscribe"}),
        json!({"cmd":"list-workspaces"}),
        json!({"cmd":"send","surface":terminal,"bytes":"bHMK"}),
    ] {
        let reply = passes(&mut client, frame);
        assert_eq!(reply["ok"], json!(true), "{reply}");
    }
}

#[test]
fn a_chat_is_read_prompted_and_answered_through_its_tab() {
    let (_fake, mux, mut client) = browser("web-chat");
    let tab = agent_tab(&mux, Some(SESSION));
    let attached =
        passes(&mut client, json!({"cmd":"agent-session-attach","surface":tab,"limit":50}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    let prompted = passes(
        &mut client,
        json!({"cmd":"agent-session-prompt","surface":tab,"prompt_id":"p1","content":[
            {"type":"text","text":"look"},
            {"type":"image","mimeType":"image/png","data":"iVBORw0KGgo="}]}),
    );
    assert_eq!(prompted["ok"], json!(true), "{prompted}");
    // An id that acpmux did not announce here is nobody's answer.
    let answered = passes(
        &mut client,
        json!({"cmd":"agent-session-permission","surface":tab,"permission_id":"old","option_id":"yes"}),
    );
    assert_eq!(answered["error_code"], json!("agent_session.unknown_permission"), "{answered}");
}

/// Each kind of thing a browser never does, whatever the page asks.
#[test]
fn what_a_browser_never_does_is_refused() {
    let (_fake, mux, mut client) = browser("web-refused");
    let (terminal, pane) = terminal_pane(&mux);
    for frame in [
        // Its own consent, another browser's, or a folder's trust.
        json!({"cmd":"machine-consent","op":"set","signed_in_browsers":true}),
        json!({"cmd":"agent-session-trust","surface":terminal,"cwd":"/tmp"}),
        json!({"cmd":"agent-session-queue-approve","surface":terminal,"prompt_id":"p"}),
        // Pairing and enrolment, and who a connection is.
        json!({"cmd":"pairing-response","request":1,"approve":true}),
        json!({"cmd":"device-setup"}),
        json!({"cmd":"carrier-role","vmk":"owner"}),
        json!({"cmd":"list-clients"}),
        json!({"cmd":"detach-client","client":1}),
        // Credentials, tokens and keys.
        json!({"cmd":"agent-session-credentials","surface":terminal,"env":{}}),
        json!({"cmd":"vault-env","surface":terminal}),
        json!({"cmd":"page-credential"}),
        json!({"cmd":"conversation-agent-token"}),
        json!({"cmd":"cloud-session-set","token":"x"}),
        // Sign-in and account.
        json!({"cmd":"agent-session-login","surface":terminal,"op":"start","agent":"claude"}),
        json!({"cmd":"agent-session-login-settings","op":"status","agent":"claude"}),
        // Settings, and the daemon itself.
        json!({"cmd":"reload-config"}),
        json!({"cmd":"shutdown-daemon"}),
        json!({"cmd":"set-default-colors","fg":"#000000"}),
        // A socket, a port or another machine.
        json!({"cmd":"ws-listen","port":1}),
        json!({"cmd":"machine-listening-tcp"}),
        json!({"cmd":"browser-host-provider"}),
        json!({"cmd":"remote-host-call"}),
        json!({"cmd":"agent-session-proxy-bind"}),
        json!({"cmd":"agent-session-share-invite","surface":terminal}),
        // A program of the page's choice, beside the person's own shell.
        json!({"cmd":"run","argv":["sh"]}),
        json!({"cmd":"shell-run","command":"ls"}),
        json!({"cmd":"apply-layout","pane":pane}),
        json!({"cmd":"new-tab","pane":pane,"shell_args":["-c","id"]}),
        json!({"cmd":"new-tab","pane":pane,"env":{"PATH":"/tmp"}}),
        json!({"cmd":"split","pane":pane,"dir":"right","kind":"browser","url":"file:///etc"}),
        json!({"cmd":"move-tab-to-split","surface":terminal,"pane":pane,"edge":"left",
               "respawn":{"kind":"pty","shell_args":["-c","id"]}}),
        json!({"cmd":"set-workspace-metadata","workspace":1,"keep_awake":true}),
        // No command at all.
        json!({"type":"request","op":"workspace.create"}),
        json!({"cmd":7}),
        json!({"cmd":["ping"]}),
        json!(["ping"]),
    ] {
        denied(&mut client, frame);
    }
}

/// A line two readers could take for two commands is nobody's.
#[test]
fn a_member_named_twice_is_refused() {
    let (_fake, _mux, mut client) = browser("web-twice");
    for line in [
        r#"{"id":1,"cmd":"shutdown-daemon","cmd":"ping"}"#,
        r#"{"id":1,"cmd":"ping","cmd":"shutdown-daemon"}"#,
        r#"{"id":1,"cmd":"ping","c\u006dd":"ping"}"#,
        r#"{"id":1,"cmd":"new-tab","place":{"after":1,"after":2}}"#,
        r#"{"id":"r","protocol":"cmux.protocol/2","protocol":"cmux.protocol/2","type":"request"}"#,
    ] {
        assert!(!super::admits(line), "{line}");
    }
    assert!(super::admits(r#"{"id":1,"cmd":"ping"}"#));
    assert_eq!(client.request(json!({"cmd":"ping"}))["ok"], json!(true));
}

/// What the daemon's own surface file names, and the agent, consent, pairing and file commands it
/// does not: all but the list's own.
#[test]
fn every_command_of_this_daemon_outside_the_list_is_refused() {
    let (_fake, _mux, mut client) = browser("web-surface");
    let surface: Value =
        serde_json::from_str(include_str!("../../../../spec/api-compat.surface.json")).unwrap();
    let named = surface["surface"].as_object().unwrap().keys();
    let mut commands: Vec<&str> = named.filter_map(|key| key.strip_prefix("request:")).collect();
    assert!(commands.len() > 300, "{}", commands.len());
    commands.extend([
        "agent-session-answer-elicitation",
        "agent-session-btw",
        "agent-session-children",
        "agent-session-context",
        "agent-session-credentials",
        "agent-session-fork",
        "agent-session-host-call",
        "agent-session-login",
        "agent-session-media",
        "agent-session-prewarm",
        "agent-session-proxy-bind",
        "agent-session-queue",
        "agent-session-set-mode",
        "agent-session-share-create",
        "agent-session-share-invite",
        "agent-session-side",
        "agent-session-trust",
        "carrier-role",
        "machine-consent",
        "owner-phone",
        "read-file",
        "write-file",
        "list-directory",
        "no-such-command",
        "",
    ]);
    for command in commands {
        if !COMMANDS.iter().any(|(allowed, _)| *allowed == command) {
            denied(&mut client, json!({"cmd": command}));
        }
    }
    // Nothing of it closed the connection or changed what it is.
    assert_eq!(client.request(json!({"cmd":"ping"}))["ok"], json!(true));
}

#[test]
fn a_param_that_the_list_does_not_name_is_refused_on_every_command() {
    let (_fake, _mux, mut client) = browser("web-unknown-param");
    let never = ["zz_unknown", "Surface", "cwd", "path", "file", "env", "remote", "user_id"];
    let more = ["argv", "shell_args", "respawn", "origin", "owner", "profile", "person_decision"];
    for (command, params) in COMMANDS {
        for param in never.into_iter().chain(more) {
            // The one path: a picture of the chat, which acpmux holds to picture files.
            if (*command, param) == ("agent-session-media", "path") {
                continue;
            }
            assert!(!params.contains(&param), "{command} takes {param}");
            let mut frame = json!({"cmd": command});
            frame[param] = json!(true);
            denied(&mut client, frame);
        }
    }
}

/// A field inside a param is held to a list as the params are.
#[test]
fn a_field_that_the_list_does_not_name_is_refused_inside_a_param() {
    for (command, params) in COMMANDS {
        for param in *params {
            if matches!(*param, "content" | "agent_session") {
                continue;
            }
            let mut frame = json!({"cmd": command});
            for value in [json!({"zz_unknown": 1}), json!([{"zz_unknown": 1}]), json!([[1]])] {
                frame[*param] = value;
                assert!(!super::admits(&frame.to_string()), "{frame}");
            }
        }
    }
    for (param, fields) in FIELDS {
        assert!(COMMANDS.iter().any(|(_, params)| params.contains(param)), "{param}");
        assert!(!fields.contains(&"cwd") && !fields.contains(&"env"), "{param}");
    }
}

/// The list names what the daemon has: each command and param by the daemon's own surface file.
#[test]
fn the_list_names_real_commands_and_params() {
    let surface: Value =
        serde_json::from_str(include_str!("../../../../spec/api-compat.surface.json")).unwrap();
    for (command, params) in COMMANDS {
        let Some(request) = surface["surface"].get(format!("request:{command}")) else {
            // acpmux's verbs and the chat list have no row in that file.
            assert!(
                command.starts_with("agent-session-") || command.starts_with("mobile-chat-"),
                "{command}"
            );
            continue;
        };
        for param in *params {
            assert!(request.get(format!("/{param}")).is_some(), "{command} has no {param}");
        }
    }
    let catalog = crate::apps::envelope::catalog();
    for (operation, fields) in OPERATIONS {
        let known = &catalog["operations"][*operation]["params"]["fields"];
        for field in *fields {
            assert!(known.get(*field).is_some(), "{operation} has no {field}");
        }
    }
}

/// `operation` about this machine's own session.
fn asks(operation: &str, params: Value) -> Value {
    let mut frame = json!({"protocol":"cmux.protocol/2","type":"request","id":"req",
        "operation":operation,"params":{"machine":"current","session":"current"}});
    for (name, value) in params.as_object().unwrap() {
        frame["params"][name] = value.clone();
    }
    frame
}

fn admitted(frame: &Value) -> bool {
    super::admits(&frame.to_string())
}

#[test]
fn a_workspaces_changes_and_files_are_read_and_no_other_folders() {
    let workspace = json!({"workspace":"ws_1"});
    for (operation, _) in OPERATIONS.iter().filter(|(name, _)| name.starts_with("git.")) {
        assert!(admitted(&asks(operation, workspace.clone())), "{operation}");
        // The folder is the workspace's, never the page's word.
        assert!(!admitted(&asks(operation, json!({}))), "{operation}");
        assert!(!admitted(&asks(operation, json!({"path":"/Users"}))), "{operation}");
        assert!(!admitted(&asks(operation, json!({"workspace":"ws_1","path":"/"}))), "{operation}");
        assert!(!admitted(&asks(operation, json!({"workspace":{"path":"/"}}))), "{operation}");
        assert!(!admitted(&asks(operation, json!({"workspace":"ws_1","zz":1}))), "{operation}");
        // Another machine or session.
        for other in ["machine", "session"] {
            let mut frame = asks(operation, workspace.clone());
            frame["params"][other] = json!("mac_other");
            assert!(!admitted(&frame), "{frame}");
        }
        // Who asks, and with whose grant.
        for claim in ["origin", "credential", "zz_unknown"] {
            let mut frame = asks(operation, workspace.clone());
            frame[claim] = json!({"kind":"person"});
            assert!(!admitted(&frame), "{frame}");
        }
    }
}

#[test]
fn a_web_tab_opens_a_web_page_and_nothing_else() {
    for operation in ["tab.create_browser", "browser.navigate"] {
        assert!(admitted(&asks(operation, json!({"url":"https://example.com/a?b=c"}))));
        for url in [
            json!("file:///etc/passwd"),
            json!("javascript:alert(1)"),
            json!("cmux://settings"),
            json!("https://me:word@example.com/"),
            json!(null),
            json!(["https://example.com/"]),
        ] {
            assert!(!admitted(&asks(operation, json!({"url":url}))), "{operation} {url}");
        }
        assert!(!admitted(&asks(operation, json!({}))), "{operation}");
    }
}

#[test]
fn every_operation_outside_the_list_is_refused() {
    let (_fake, _mux, mut client) = browser("web-operations");
    let catalog = crate::apps::envelope::catalog();
    let operations = catalog["operations"].as_object().unwrap();
    assert!(operations.len() > 350, "{}", operations.len());
    for operation in operations.keys().map(String::as_str).chain(["no.such", ""]) {
        let frame = asks(operation, json!({"workspace":"current","url":"https://example.com/"}));
        if !OPERATIONS.iter().any(|(allowed, _)| *allowed == operation) {
            denied(&mut client, frame);
        }
    }
    let listed = client.request(asks("notification.list", json!({})));
    assert_eq!(listed["ok"], json!(true), "{listed}");
}

/// A yes to every request at once is a chat's mode that does not ask.
#[test]
fn a_browser_puts_a_chat_only_in_a_mode_that_asks() {
    let mode = |mode: &str| json!({"cmd":"agent-session-set-mode","surface":1,"mode_id":mode});
    let option = |mode: &str| json!({"cmd":"agent-session-set-config","surface":1,"config_id":"mode","value":mode});
    for asking in ["default", "plan", "ask"] {
        assert!(admitted(&mode(asking)) && admitted(&option(asking)), "{asking}");
    }
    for other in ["acceptEdits", "auto", "dontAsk", "bypassPermissions", "agent-full-access", ""] {
        assert!(!admitted(&mode(other)) && !admitted(&option(other)), "{other}");
    }
    for id in ["permission_mode", "sandbox", "approval_policy", "zz_unknown"] {
        let set = json!({"cmd":"agent-session-set-config","surface":1,"config_id":id,"value":"x"});
        assert!(!admitted(&set), "{set}");
    }
}

/// A person's normal use of workspaces, panes and tabs, by the daemon's own answers.
#[test]
fn a_browser_arranges_workspaces_panes_and_tabs() {
    let (_fake, _mux, mut client) = browser("web-arrange");
    let mut done = |frame: Value| {
        let reply = client.request(frame.clone());
        assert_eq!(reply["ok"], json!(true), "{frame} -> {reply}");
        reply["data"].clone()
    };
    done(json!({"cmd":"new-workspace","name":"one","cols":80,"rows":24}));
    let tree = done(json!({"cmd":"list-workspaces"}));
    let workspace = tree["workspaces"][0]["id"].clone();
    let pane = tree["workspaces"][0]["screens"][0]["panes"][0]["id"].clone();
    done(json!({"cmd":"rename-workspace","workspace":workspace,"name":"two"}));
    let split = done(json!({"cmd":"split","pane":pane,"dir":"right"}));
    let tab = done(json!({"cmd":"new-tab","pane":pane}));
    done(json!({"cmd":"rename-surface","surface":tab["surface"],"name":"build"}));
    done(json!({"cmd":"move-tab","surface":tab["surface"],"pane":pane,"index":0}));
    done(json!({"cmd":"read-screen","surface":tab["surface"]}));
    done(json!({"cmd":"close-surface","surface":tab["surface"]}));
    done(json!({"cmd":"close-surface","surface":split["surface"]}));
    done(json!({"cmd":"close-workspace","workspace":workspace,"end_terminals":true}));
}

/// A yes to an agent's request takes the person at this machine; a browser's no is taken.
#[test]
fn a_browser_says_no_to_an_agent_and_never_yes() {
    let (mut fake, mux, mut client) = browser("web-no");
    let tab = agent_tab(&mux, Some(SESSION));
    let attached = client.request(json!({"cmd":"agent-session-attach","surface":tab}));
    assert_eq!(attached["ok"], json!(true), "{attached}");
    let _ = fake.frame();
    let _ = client.event(WAIT).expect("the early record");
    fake.notify(
        "_acpmux/permission_pending",
        json!({"sessionId":SESSION,"permissionId":"perm_live","request":{"options":[
            {"optionId":"yes","kind":"allow_once"},{"optionId":"always","kind":"allow_always"},
            {"optionId":"odd","kind":"something_new"},{"optionId":"bare"},
            {"optionId":"no","kind":"reject_once"}]}}),
    );
    let shown = client.event(WAIT).expect("the request is shown");
    assert_eq!(shown["event"], json!("agent-session-permission"), "{shown}");
    let mut answer = |permission: &str, option: &str| {
        client.request(json!({"cmd":"agent-session-permission","surface":tab,
                              "permission_id":permission,"option_id":option}))
    };
    for option in ["yes", "always", "odd", "bare", "made-up"] {
        let refused = answer("perm_live", option);
        assert_eq!(refused["error_code"], json!("agent_session.refused"), "{refused}");
        assert_eq!(refused["data"]["reason"], json!("permission.person_required"), "{refused}");
    }
    fake.no_frame();
    assert_eq!(answer("perm_live", "no")["ok"], json!(true));
    let sent = fake.frame();
    assert_eq!(sent["params"]["optionId"], json!("no"), "{sent}");
    // Spent: a page that still shows it answers nothing.
    let again = answer("perm_live", "no");
    assert_eq!(again["error_code"], json!("agent_session.unknown_permission"), "{again}");
}

#[test]
fn an_allowed_command_takes_the_pages_params_only() {
    let (_fake, mux, mut client) = browser("web-params");
    let (terminal, pane) = terminal_pane(&mux);
    let workspace = json!(1);
    for frame in [
        // Who it is, and what a phone or the app declares.
        json!({"cmd":"set-client-info","device_id":"inst_phone"}),
        json!({"cmd":"set-client-info","user_id":"user_x"}),
        json!({"cmd":"set-client-info","kind":"native-browser"}),
        json!({"cmd":"set-client-info","remote":false}),
        json!({"cmd":"set-client-info","capabilities":["phone-lane-v1"]}),
        json!({"cmd":"set-client-info","capabilities":["cloud-mobile-chat-v1"]}),
        json!({"cmd":"send","surface":terminal,"bytes":"bHMK","terminal_id":"term_x"}),
        json!({"cmd":"list-workspaces","type":"request"}),
        // The person's proof, which only the Mac app and an approver make.
        json!({"cmd":"agent-session-permission","surface":terminal,"permission_id":"p",
               "option_id":"yes","person_decision":"00"}),
        json!({"cmd":"agent-session-permission","surface":terminal,"permission_id":"p",
               "option_id":"yes","answered_by":{"device":"mac","feed_item":"f"}}),
        // The permission mode, by its option's name.
        json!({"cmd":"agent-session-set-config","surface":terminal,"config_id":"mode",
               "value":"bypassPermissions"}),
        // A block that names a file or an address.
        json!({"cmd":"agent-session-prompt","surface":terminal,"prompt_id":"p",
               "content":[{"type":"resource_link","uri":"file:///etc/passwd","name":"x"}]}),
        json!({"cmd":"agent-session-prompt","surface":terminal,"prompt_id":"p",
               "content":[{"type":"text","text":"x","_meta":{}}]}),
        json!({"cmd":"agent-session-prompt","surface":terminal,"prompt_id":"p","content":"x"}),
        // A new chat elsewhere, for somebody else, or with more than the Mac's own first send.
        json!({"cmd":"new-conversation-tab","workspace":workspace}),
        json!({"cmd":"new-conversation-tab","workspace":workspace,"page":"settings"}),
        json!({"cmd":"new-conversation-tab","pane":pane,"agent_session":{"host":APP},"owner":"x"}),
        json!({"cmd":"new-conversation-tab","workspace":workspace,
               "agent_session":{"host":"registry:x","harness":"claude"}}),
        json!({"cmd":"new-conversation-tab","workspace":workspace,
               "agent_session":{"host":APP,"harness":"claude","cwd":"/"}}),
        json!({"cmd":"agent-session-start","surface":terminal,"harness":"claude"}),
        json!({"cmd":"agent-session-start","surface":terminal,"app_host":APP,"cwd":"/tmp"}),
        json!({"cmd":"agent-session-start","surface":terminal,"app_host":APP,"home_confirmed":true}),
        json!({"cmd":"agent-session-start","surface":terminal,"app_host":APP,
               "permission_mode":"fullAccess"}),
    ] {
        denied(&mut client, frame);
    }
    for param in remote_relay::gate::COMMAND_PARAMS {
        for (command, _) in COMMANDS {
            let mut frame = json!({"cmd": command});
            frame[*param] = json!("touch /tmp/owned");
            denied(&mut client, frame);
        }
    }
}

#[test]
fn a_new_chat_opens_in_the_apps_own_tab() {
    let (_fake, mux, mut client) = browser("web-new-chat");
    terminal_pane(&mux);
    let tree = client.request(json!({"cmd":"list-workspaces"}));
    let workspace = tree["data"]["workspaces"][0]["id"].clone();
    let tab = client.request(json!({"cmd":"new-conversation-tab","workspace":workspace,
        "agent_session":{"host":APP,"harness":"claude"}}));
    assert_eq!(tab["ok"], json!(true), "{tab}");
    // Its own handler answers: this tab is another app's.
    let started = passes(
        &mut client,
        json!({"cmd":"agent-session-start","surface":tab["data"]["surface"],
               "app_host":"install:other","harness":"claude","model":"m"}),
    );
    assert_eq!(started["ok"], json!(false), "{started}");
}

/// `client-hello` picks a connection's role at its first line, before this list: the carrier's mark
/// was that line, so the browser's comes too late.
#[test]
fn a_browser_picks_no_role() {
    let (_fake, _mux, mut client) = browser("web-hello");
    let hello = client.request(json!({"cmd":"client-hello","role":"main"}));
    assert_eq!(hello["error_code"], json!("client_hello.window_closed"), "{hello}");
}

#[test]
fn the_mark_sticks_for_the_connections_life() {
    let (_fake, mux, mut client) = browser("web-sticky");
    let info = client.request(json!({"cmd":"set-client-info","capabilities":[]}));
    assert_eq!(info["data"]["web_lane"], json!(true), "{info}");
    let (_, pane) = terminal_pane(&mux);
    denied(&mut client, json!({"cmd":"new-tab","pane":pane,"cwd":"/"}));
}

#[test]
fn another_connection_is_not_held_to_the_list() {
    let fake = FakeAcpmux::start("not-web");
    let mux = mux_with(&fake, "not-web");
    let mut client = Client::connect(&mux, "not-web");
    let (_, pane) = terminal_pane(&mux);
    let created = client.request(json!({"cmd":"new-tab","pane":pane,"cwd":"/"}));
    assert_eq!(created["ok"], json!(true), "{created}");
}
