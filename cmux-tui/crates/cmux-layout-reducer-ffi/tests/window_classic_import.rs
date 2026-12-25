//! The classic import rules must reach the app through the shipped JSON ABI, not only Rust unit tests.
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
fn classic_import_ops_answer_through_the_abi() {
    let layout = json!({"split": {"orientation": "horizontal", "ratio": 0.5,
        "first": {"pane": {"tabs": [{"working_directory": "/p/api", "title": "api",
            "scrollback": "log\n"}], "selected_tab": 0}},
        "second": {"pane": {"tabs": [{"url": "https://x/", "title": "Docs"},
            {"working_directory": "/p/c", "agent": {"harness": "claude", "session_id": "s1"}}],
            "selected_tab": 0}}}});
    let plan = ask(
        c"window_classic_import_open_plan",
        json!({"layout": layout, "remote": false, "leftOutPanels": true, "browsers": true}),
    );
    assert_eq!(plan["leftTabs"], true);
    assert_eq!(plan["leftSshScrollback"], false);
    assert_eq!(plan["node"]["split"]["direction"], "right");
    assert_eq!(plan["node"]["split"]["a"]["pane"]["tabs"][0]["terminal"]["replay"], true);
    assert_eq!(plan["node"]["split"]["b"]["pane"]["tabs"][0]["browser"]["url"], "https://x/");
    let renames = ask(c"window_classic_import_renames", json!({"layout": layout, "placed": 3}));
    assert_eq!(
        renames["renames"],
        json!([{"index": 0, "title": "api", "page": false},
        {"index": 1, "title": "Docs", "page": true}])
    );
    let chats =
        ask(c"window_classic_import_chats", json!({"layout": layout, "placed": 3, "local": true}));
    assert_eq!(
        chats["chats"],
        json!([{"index": 2, "harness": "claude", "sessionId": "s1", "cwd": "/p/c"}])
    );
    let merged = ask(
        c"window_classic_import_merge",
        json!({"run": {"opened": 1, "settingsOnly": true}, "workspace": {"opened": 1, "leftSsh": true}}),
    );
    assert_eq!(merged["opened"], 2);
    assert_eq!(merged["leftSsh"], true);
    assert_eq!(merged["settingsOnly"], true);
    let ssh = ask(
        c"window_classic_import_ssh_destination",
        json!({"destination": "me@::1", "port": 2200}),
    );
    assert_eq!(ssh["destination"], "me@[::1]:2200");
    let progress = ask(c"window_classic_import_progress", json!({"handled": 1, "total": 4}));
    assert_eq!(progress["progress"], 0.25);
    assert_eq!(call(b"{\"layout\": 3}", c"window_classic_import_open_plan").0, ERR_INVALID);
}
