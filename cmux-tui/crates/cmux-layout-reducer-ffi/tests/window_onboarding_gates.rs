//! The onboarding gates' rules must reach the app through the shipped JSON ABI, with the Swift
//! tests' vectors (SessionLinkGateTests, ExternalLinkGateTests, PasswordImportConflictTests).
use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(request: &[u8], operation: &CStr) -> (i32, Vec<u8>) {
    let mut output = [0_u8; 16384];
    let mut written = 0_usize;
    // SAFETY: request and output remain live for the call; each pointer has its stated length,
    // the operation is NUL-terminated, and written is a valid exclusive output pointer.
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut written,
        )
    };
    (code, output[..written].to_vec())
}

fn ask(operation: &CStr, facts: Value) -> Value {
    let request = serde_json::to_vec(&facts).unwrap();
    let (code, output) = call(&request, operation);
    assert_eq!(code, OK);
    serde_json::from_slice(&output).unwrap()
}

#[test]
fn session_text_is_cleaned_and_named() {
    let clean = |text: &str, limit: usize| {
        ask(c"window_onboarding_gates_clean", json!({"text": text, "limit": limit}))["text"].clone()
    };
    assert_eq!(
        clean("Fix\nMachine: This Mac\u{202E}gnp.exe", 80),
        json!("Fix Machine: This Macgnp.exe")
    );
    assert_eq!(clean("claude\u{200B}", 32), json!("claude"));
    assert_eq!(clean("peer\t\tbox", 64), json!("peer box"));

    let subject = ask(
        c"window_onboarding_gates_session_subject",
        json!({"id": "ses-9", "title": "", "harness": "claude", "host": "huge-blue"}),
    );
    assert_eq!(subject["name"], json!("claude"));
    assert_eq!(
        subject["details"],
        json!([
            {"kind": "agent", "harness": "claude"},
            {"kind": "machine", "host": "huge-blue"},
            {"kind": "session", "id": "ses-9"},
        ])
    );
    let untitled = ask(
        c"window_onboarding_gates_session_subject",
        json!({"id": "a", "title": " \n ", "host": "h"}),
    );
    assert_eq!(untitled["name"], json!("a"));
}

#[test]
fn a_session_link_steps_through_reveal_ask_and_open() {
    let step = |facts: Value| ask(c"window_onboarding_gates_session_step", facts);
    assert_eq!(step(json!({})), json!({"step": "reveal"}));
    assert_eq!(step(json!({"revealed": true})), json!({"step": "done", "outcome": "revealed"}));
    assert_eq!(
        step(json!({"revealed": false, "found": false})),
        json!({"step": "done", "outcome": "refused"})
    );
    assert_eq!(
        step(json!({"revealed": false, "found": true, "open": false})),
        json!({"step": "done", "outcome": "cancelled"})
    );
    assert_eq!(
        step(
            json!({"revealed": false, "found": true, "open": true, "revealedAfter": false, "openedNew": true})
        ),
        json!({"step": "done", "outcome": "opened"})
    );
    let open = ask(
        c"window_onboarding_gates_session_answer",
        json!({"windowVisible": true, "dismissed": false, "button": "open"}),
    );
    assert_eq!(open, json!({"open": true}));
    let hidden = ask(
        c"window_onboarding_gates_session_answer",
        json!({"windowVisible": false, "button": "open"}),
    );
    assert_eq!(hidden, json!({"open": false}));
}

#[test]
fn ssh_links_ask_unknown_hosts_and_remember_on_always() {
    let step = |facts: Value| ask(c"window_onboarding_gates_ssh_step", facts);
    assert_eq!(step(json!({"host": "new.example.com"})), json!({"step": "readKnown"}));
    assert_eq!(step(json!({"host": "new.example.com", "known": []})), json!({"step": "ask"}));
    assert_eq!(
        step(json!({"host": "BUILD.example.COM", "known": ["cosmic-gray", "Build.Example.com"]})),
        json!({"step": "run"})
    );
    assert_eq!(
        step(json!({"host": "FE80::1", "allowed": ["Lab.Example.com", "[fe80::1]"]})),
        json!({"step": "run"})
    );
    assert_eq!(
        step(
            json!({"host": "new.example.com", "known": [], "answer": {"kind": "connect", "always": true}, "ran": true})
        ),
        json!({"step": "remember", "key": "new.example.com"})
    );
    assert_eq!(
        step(
            json!({"host": "new.example.com", "known": [], "answer": {"kind": "connect", "always": true}, "ran": false})
        ),
        json!({"step": "done"})
    );
    for host in
        ["example.com.", "example.com.evil.test", "evil-example.com", "example%2Ecom.evil.test"]
    {
        assert_eq!(
            step(json!({"host": host, "allowed": ["example.com"], "known": []})),
            json!({"step": "ask"})
        );
    }
    let answer = ask(
        c"window_onboarding_gates_ssh_answer",
        json!({"windowVisible": true, "button": "connect", "always": true}),
    );
    assert_eq!(answer, json!({"kind": "connect", "always": true}));

    let peers = ask(
        c"window_onboarding_gates_peer_hosts",
        json!({"urls": ["ssh://cosmic-gray", "ssh://leo@build.example.com:2222", "ssh://[fe80::2]:22", "not a url"]}),
    );
    assert_eq!(peers["hosts"], json!(["cosmic-gray", "build.example.com", "fe80::2"]));
}

#[test]
fn claims_and_opened_urls() {
    let table = ask(c"window_onboarding_gates_claims_table", json!({}));
    assert_eq!(table["terminal"], json!(["ssh", "manPage", "shellScripts"]));
    assert_eq!(
        table["claims"][0],
        json!({"claim": "webBrowser", "schemes": ["http", "https"], "contentTypes": []})
    );
    assert_eq!(
        ask(c"window_onboarding_gates_is_claimed", json!({"handlers": []})),
        json!({"claimed": false})
    );
    assert_eq!(
        ask(c"window_onboarding_gates_is_claimed", json!({"handlers": [true, true]})),
        json!({"claimed": true})
    );
    assert_eq!(
        ask(c"window_onboarding_gates_terminal_claims", json!({"claimed": ["manPage"]})),
        json!({"claims": ["ssh", "shellScripts"]})
    );
    let this = json!({"path": "/Applications/cmux.app", "bundleId": "com.cmux"});
    assert_eq!(
        ask(
            c"window_onboarding_gates_is_this_app",
            json!({"handler": {"path": "/x.app", "bundleId": "com.cmux"}, "this": this})
        ),
        json!({"thisApp": true})
    );
    assert_eq!(
        ask(c"window_onboarding_gates_opened_url", json!({"authCallback": true})),
        json!({"step": "auth"})
    );
    assert_eq!(
        ask(c"window_onboarding_gates_opened_url", json!({"authCallback": false, "opened": false})),
        json!({"step": "ignored"})
    );
}

#[test]
fn first_run_choices_map_to_settings() {
    let recommended = ask(c"window_onboarding_gates_current_choices", json!({}));
    assert_eq!(
        recommended,
        json!({"workStyle": "gui", "density": "cozy", "background": null, "opacity": null, "material": null, "chatsRunIn": "local"})
    );
    let read = ask(
        c"window_onboarding_gates_current_choices",
        json!({"settings": {"newTabTemplate": "terminal", "background": "none", "material": "glass-clear", "newChatsIn": "cloud"}}),
    );
    assert_eq!(read["workStyle"], json!("terminal"));
    assert_eq!(read["background"], Value::Null);
    assert_eq!(read["material"], json!("glass-clear"));
    assert_eq!(read["chatsRunIn"], json!("cloud"));

    let writes = ask(
        c"window_onboarding_gates_choice_writes",
        json!({"new": {"workStyle": "terminal"}, "old": {"chatsRunIn": "cloud"}}),
    );
    assert_eq!(
        writes["writes"],
        json!([
            {"path": ["tabs", "newTabTemplate"], "value": "terminal"},
            {"path": ["agentPane", "newChatsIn"], "value": null},
        ])
    );

    let refused = ask(
        c"window_onboarding_gates_walk_check",
        json!({"writes": [{"path": ["layout", "splitSizing"], "value": "even"}], "shelf": false}),
    );
    assert_eq!(refused, json!({"allowed": false, "pickedWorkStyle": null}));
    let picked = ask(
        c"window_onboarding_gates_walk_check",
        json!({"writes": [{"path": ["tabs", "newTabTemplate"], "value": "terminal"}], "shelf": false}),
    );
    assert_eq!(picked, json!({"allowed": true, "pickedWorkStyle": "terminal"}));
    let paths =
        ask(c"window_onboarding_gates_walk_paths", json!({"shelf": false, "withPicks": false}));
    assert_eq!(paths["paths"][0], json!(["agents", "defaultPermissionMode"]));
}

#[test]
fn the_settings_queue_captures_merges_and_restores() {
    let opened = ask(
        c"window_onboarding_gates_queue",
        json!({"queue": [{"kind": "capture"}, {"kind": "restore"}], "event": "opened"}),
    );
    assert_eq!(opened["queue"], json!([{"kind": "restore"}, {"kind": "capture"}]));
    let merged = ask(
        c"window_onboarding_gates_queue",
        json!({
            "queue": [{"kind": "write", "writes": [{"path": ["a"], "value": 1}, {"path": ["b"], "value": 2}]}],
            "event": "writes",
            "writes": [{"path": ["a"], "value": 3}],
        }),
    );
    assert_eq!(
        merged["queue"],
        json!([{"kind": "write", "writes": [{"path": ["b"], "value": 2}, {"path": ["a"], "value": 3}]}])
    );
    let restored = ask(
        c"window_onboarding_gates_queue",
        json!({
            "queue": [{"kind": "capture"}, {"kind": "write", "writes": []}],
            "event": "restore", "captureAsked": true, "captureFailed": false,
        }),
    );
    assert_eq!(
        restored,
        json!({"queue": [{"kind": "capture"}, {"kind": "restore"}], "restored": true})
    );
    let unread = ask(
        c"window_onboarding_gates_queue",
        json!({"queue": [], "event": "restore", "captureAsked": true, "captureFailed": true}),
    );
    assert_eq!(unread["restored"], json!(false));
}

#[test]
fn the_import_banner_offers_once_and_waits_after_not_now() {
    let page =
        json!({"isPersonal": true, "showsOtherNotice": false, "asksSignIn": true, "profile": "p"});
    let offers = |state: Value, import_enabled: Value| {
        ask(
            c"window_onboarding_gates_offer",
            json!({"state": state, "page": page, "now": 100.0, "importEnabled": import_enabled, "bannerOn": true}),
        )["offers"]
            .clone()
    };
    assert_eq!(offers(json!({"imported": false}), json!(true)), json!(true));
    assert_eq!(offers(json!({"imported": false}), json!(false)), json!(false));
    assert_eq!(offers(json!({"imported": false, "shownOn": ["p"]}), json!(true)), json!(false));
    assert_eq!(offers(json!({"imported": false, "notNowUntil": 200.0}), json!(true)), json!(false));

    let not_now = ask(
        c"window_onboarding_gates_offer_record",
        json!({"state": {}, "event": "notNow", "now": 0.0}),
    );
    assert_eq!(not_now, json!({"imported": false, "notNowUntil": 2_592_000.0}));
    let shown = ask(
        c"window_onboarding_gates_offer_record",
        json!({"state": {}, "event": "shown", "profile": "p"}),
    );
    assert_eq!(shown, json!({"imported": false, "shownOn": ["p"]}));
    let again =
        ask(c"window_onboarding_gates_offer_record", json!({"state": shown, "event": "askAgain"}));
    assert_eq!(again, json!({"imported": false}));
    let none = ask(
        c"window_onboarding_gates_offer_record",
        json!({"state": {}, "event": "imported", "cookies": 0}),
    );
    assert_eq!(none["imported"], json!(false));

    let launch = ask(
        c"window_onboarding_gates_offer_launch",
        json!({"noActivate": false, "bundleId": "com.cmuxterm.side-fix-1a2b3c", "forced": false}),
    );
    assert_eq!(launch, json!({"offers": false, "sideInstance": true}));
    let agent = ask(
        c"window_onboarding_gates_offer_personal",
        json!({"offTheRecord": false, "agentDriven": false, "profile": "a9e70000-0000-4000-8000-00000000c0de"}),
    );
    assert_eq!(agent, json!({"personal": false}));
    assert_eq!(
        ask(
            c"window_onboarding_gates_offer_answer",
            json!({"choice": "importCookies", "importEnabled": false})
        ),
        json!({"action": "nothing"})
    );
}

#[test]
fn a_failed_store_reply_fails_the_replace() {
    let total = ask(
        c"window_onboarding_gates_password_replace",
        json!({"batches": [{"logins": 1, "reply": {"updated": -1, "missing": -1, "rejected": -1}}]}),
    );
    assert_eq!(
        total,
        json!({"total": {"updated": 0, "missing": 0, "rejected": 1}, "failed": true})
    );
}

#[test]
fn unknown_ops_and_bad_facts_are_refused() {
    assert_eq!(call(b"{}", c"window_onboarding_gates_nope").0, ERR_INVALID);
    assert_eq!(call(b"{}", c"window_onboarding_gates_clean").0, ERR_INVALID);
}
