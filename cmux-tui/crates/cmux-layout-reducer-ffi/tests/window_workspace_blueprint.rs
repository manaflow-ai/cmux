//! The workspace blueprint's rules must reach the app through the shipped JSON ABI, not only Rust
//! unit tests. The blueprint is `LayoutTemplateTests.blueprint`, in the JSON Swift's `Codable` writes.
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

fn terminal(cwd: &str) -> Value {
    json!({"terminal": {"cwd": cwd}})
}

fn pane(tabs: Value) -> Value {
    json!({"pane": {"_0": tabs}})
}

/// `LayoutTemplateTests.blueprint`: two terminals side by side.
fn two_up() -> Value {
    json!({"name": "api", "screens": [{"columns": [{"root": {"split": {
        "direction": "right", "ratio": 0.5,
        "a": pane(json!([terminal("/tmp")])), "b": pane(json!([terminal("/var")]))}}}]}]})
}

#[test]
fn first_directory_and_without_browser_tabs_answer_through_the_json_abi() {
    let first = ask(c"window_workspace_blueprint_first_directory", json!({"blueprint": two_up()}));
    assert_eq!(first, json!({"directory": "/tmp"}));

    let kept = ask(
        c"window_workspace_blueprint_without_browser_tabs",
        json!({"blueprint": two_up(), "fallbackDirectory": "/f"}),
    );
    assert_eq!(kept, two_up(), "a terminal-only blueprint keeps its shape");

    let pages = json!({"name": "web", "screens": [{"columns": [{"root":
        pane(json!([{"browser": {"url": "https://a", "engine": "cef"}}]))}]}]});
    let kept = ask(
        c"window_workspace_blueprint_without_browser_tabs",
        json!({"blueprint": pages, "fallbackDirectory": "/f"}),
    );
    assert_eq!(
        kept,
        json!({"name": "web", "screens": [{"columns": [{"root": pane(json!([terminal("/f")]))}]}]})
    );
}

#[test]
fn capture_screen_folds_a_stack_and_drops_a_chat_tab() {
    let screen = json!({
        "layout": {"type": "stack", "panes": ["p1", "p2"]},
        "panes": {
            "p1": [{"kind": "pty", "cwd": "/1"}, {"kind": "conversation"}],
            "p2": [{"kind": "browser", "url": "https://b", "browserProfileId": "work"}],
        },
    });
    let got = ask(c"window_workspace_blueprint_capture_screen", json!({"screen": screen}));
    assert_eq!(
        got,
        json!({"screen": {"columns": [{"root": {"split": {"direction": "down", "ratio": 0.5,
            "a": pane(json!([terminal("/1")])),
            "b": pane(json!([{"browser": {"url": "https://b", "profile": "work"}}]))}}}]}})
    );
    let empty = ask(
        c"window_workspace_blueprint_capture_screen",
        json!({"screen": {"layout": {"type": "unknown"}}}),
    );
    assert_eq!(empty, json!({"screen": null}));
}

#[test]
fn plan_and_ratio_updates_answer_through_the_json_abi() {
    let plan = ask(
        c"window_workspace_blueprint_plan",
        json!({"blueprint": two_up(), "browsers": true, "defaultEngine": "webkit"}),
    );
    assert_eq!(
        plan,
        json!({"steps": [{"op": "split", "pane": 0, "direction": "right",
            "options": {"cwd": "/var"}, "newPane": 1}]})
    );

    let built = json!([[{"type": "split", "id": "s1", "direction": "right", "ratio": 0.4,
        "a": {"type": "leaf", "pane": "a"}, "b": {"type": "leaf", "pane": "b"}}]]);
    let updates = ask(
        c"window_workspace_blueprint_ratio_updates",
        json!({"blueprint": two_up(), "built": built}),
    );
    assert_eq!(updates, json!({"updates": [{"split": "s1", "ratio": 0.5}]}));
}

#[test]
fn a_malformed_blueprint_is_refused() {
    let (code, _) = call(br#"{"blueprint": {"screens": 3}}"#, c"window_workspace_blueprint_plan");
    assert_eq!(code, ERR_INVALID);
}
