//! Fork probe: the composer's session/prompt through check_frame, as Swift sends it.
use serde_json::{Value, json};

fn call(req: Value) -> Value {
    cmux_agent_pane_policy::ffi::check_frame_op(&req).expect("shape")
}

#[test]
fn composer_prompt_passes_with_old_swift_facts() {
    for remote in [false, true] {
        for ticket in [None, Some("t1")] {
            let mut meta = json!({"acpmux": {"promptId": "p1"}});
            if let Some(t) = ticket { meta["cmuxGesture"] = json!(t); }
            let frame = json!({"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{
                "sessionId":"S","prompt":[{"type":"text","text":"Reply with exactly: relaunched-ok"}],"_meta": meta}});
            let r = call(json!({"text": frame.to_string(), "is_first": false, "remote_wire": remote,
                "scope": {"sessions": ["S"], "handoff_sources": {}, "owned_handoffs": []},
                "denies": {}, "questions": {}}));
            eprintln!("remote={remote} ticket={ticket:?} -> {r}");
            assert!(r.get("refuse").is_none(), "{r}");
            let f = &r["facts"];
            assert_eq!(f["needs_gesture"], json!(false));
            assert_eq!(f["method"], json!("session/prompt"));
            assert_eq!(f["ticket"], ticket.map_or(Value::Null, |t| json!(t)));
            assert_eq!(f["session_id"], if ticket.is_some() { json!("S") } else { Value::Null });
            assert_eq!(f["pick"].is_null(), ticket.is_none());
            assert_eq!(f["starts_local_session"], json!(false));
            assert_eq!(r["frame"]["params"]["prompt"][0]["text"], json!("Reply with exactly: relaunched-ok"));
            assert_eq!(r["frame"]["params"]["sessionId"], json!("S"));
            assert!(r["frame"]["params"]["_meta"].get("cmuxGesture").is_none());
        }
    }
}
