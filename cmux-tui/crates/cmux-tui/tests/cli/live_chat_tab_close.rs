//! Live chat tabs never vanish unless closed from the person's UI:
//! - bare `cmux tab close` / `rm` (e.g. `cmux tab $T close` with empty `$T`)
//!   fails CLI usage even on an ordinary terminal tab,
//! - CLI / unverified / narrowed callers are refused with `origin.forbidden`
//!   across tab, pane, screen, workspace, and batch close paths,
//! - unbound composer tabs remain closable, and the verified app can close
//!   the live chat tab.

use super::*;

#[test]
fn live_chat_tab_cannot_be_closed_by_cli_or_unverified_caller() {
    let daemon = Daemon::start("live-chat-close", None);
    let mut app = daemon.verified_app();
    assert_eq!(app.rpc(json!({"cmd": "new-workspace", "name": "live-chat"}))["ok"], true);
    let tree = app.rpc(json!({"cmd": "list-workspaces"}));
    let ws = tree["data"]["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|w| w["name"] == "live-chat")
        .unwrap();
    let ws_num = ws["id"].as_u64().unwrap();
    let ws_id = ws["resource_id"].as_str().unwrap().to_owned();
    let screen_num = ws["screens"][0]["id"].as_u64().unwrap();
    let screen_id = ws["screens"][0]["resource_id"].as_str().unwrap().to_owned();
    let pane_num = ws["screens"][0]["panes"][0]["id"].as_u64().unwrap();
    let pane_id = ws["screens"][0]["panes"][0]["resource_id"].as_str().unwrap().to_owned();

    let run_cli = |args: &[&str]| {
        Command::new(bin())
            .args(args)
            .args(["--json", "--session", &daemon.session, "--socket"])
            .arg(&daemon.socket)
            .env("HOME", daemon.dir.join("home"))
            .env("CMUX_TUI_STATE_DIR", daemon.dir.join("state"))
            .env("CMUX_TUI_CONFIG", daemon.dir.join("config.json"))
            .output()
            .unwrap()
    };

    // 1. Bare `close` / `rm` shorthands fail CLI usage even when a plain terminal tab is active.
    for args in [["tab", "close"], ["tab", "rm"], ["pane", "close"], ["workspace", "close"]] {
        let out = run_cli(&args);
        assert!(!out.status.success(), "{args:?} must fail usage");
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(!text.contains("origin.forbidden"), "{args:?} should fail usage: {text}");
    }

    // 2. Unbound composer tabs remain closable by an unverified caller.
    let unbound = app.rpc(json!({
        "cmd": "new-conversation-tab",
        "pane": pane_num,
        "agent_session": {"host": "install:live-chat", "session": null, "harness": "claude"},
    }));
    assert_eq!(unbound["ok"], true, "{unbound}");
    let mut other = daemon.client();
    assert_eq!(
        other.rpc(json!({"cmd": "close-surface", "surface": unbound["data"]["surface"]}))["ok"],
        true
    );

    // 3. Create a live bound agent chat tab and verify CLI + raw socket closes are refused.
    let created = app.rpc(json!({
        "cmd": "new-conversation-tab",
        "pane": pane_num,
        "agent_session": {"host": "install:live-chat", "session": "ses-live-1", "harness": "claude"},
    }));
    assert_eq!(created["ok"], true, "{created}");
    let surface = created["data"]["surface"].as_u64().unwrap();
    let tab_id = created["data"]["tab_resource_id"].as_str().unwrap().to_owned();

    for args in [
        ["tab", tab_id.as_str(), "close"],
        ["tab", "current", "close"],
        ["pane", pane_id.as_str(), "close"],
        ["screen", screen_id.as_str(), "close"],
        ["workspace", ws_id.as_str(), "close"],
    ] {
        let out = run_cli(&args);
        assert!(!out.status.success(), "{args:?} must be refused");
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(text.contains("origin.forbidden"), "{args:?}: {text}");
    }

    for cmd in [
        json!({"cmd": "close-surface", "surface": surface}),
        json!({"cmd": "close-tabs", "surfaces": [surface]}),
        json!({"cmd": "close-pane", "pane": pane_num}),
        json!({"cmd": "close-screen", "screen": screen_num}),
        json!({"cmd": "close-workspace", "workspace": ws_num}),
    ] {
        let reply = other.rpc(cmd);
        assert_eq!(reply["ok"], false, "{reply}");
        assert_eq!(reply["error_code"], "origin.forbidden", "{reply}");
    }

    // 4. Even on the verified app connection, a narrowed `agent` claim is refused.
    let v2 = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": "narrowed-tab-close",
        "operation": "tab.close",
        "idempotency_key": "narrowed-tab-close-1",
        "origin": {"claim": "agent"},
        "params": {"machine": "current", "session": "current", "tab": tab_id},
    });
    writeln!(app.reader.get_mut(), "{v2}").unwrap();
    let narrowed = loop {
        let mut line = String::new();
        assert_ne!(app.reader.read_line(&mut line).unwrap(), 0);
        let msg: Value = serde_json::from_str(&line).unwrap();
        if msg["id"] == "narrowed-tab-close" {
            break msg;
        }
    };
    assert_eq!(narrowed["ok"], false, "{narrowed}");
    assert_eq!(narrowed["error"]["code"], "origin.forbidden", "{narrowed}");

    assert!(app.rpc(json!({"cmd": "list-workspaces"})).to_string().contains(&tab_id));

    // 5. The person in the verified cmux app can close the live chat tab.
    assert_eq!(app.rpc(json!({"cmd": "close-surface", "surface": surface}))["ok"], true);
}
