//! The shared case files (`tests/cases/*.json`) against this crate, which
//! mirrors AcpmuxPaneMethods.swift. The Swift test that ran the same files was
//! deleted with the CmuxNext unit suites (36f2381bf1a6).

use cmux_agent_pane_policy::check::{
    Checked, FrameState, PaneScope, check_frame as full_check, closes_connection,
};
use cmux_agent_pane_policy::environment::{default_socket_path, resolve, socket_path, tag_slug};
use cmux_agent_pane_policy::gesture::{Gesture, PermissionOptions, needs_gesture};
use cmux_agent_pane_policy::params::{
    breaks_params_rule, requested_setting, session_refusal, stripping_prompt_meta,
    take_gesture_ticket,
};
use cmux_agent_pane_policy::reply::filtered_reply;
use cmux_agent_pane_policy::{
    Decision, PaneSessions, Refusal, allowlist_decision, connection, policy,
};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

fn cases(name: &str) -> Value {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/cases").join(name);
    let v: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    // An empty case file would pass every runner: it fails here.
    let count = v.as_array().map(Vec::len).or_else(|| v.as_object().map(Map::len)).unwrap_or(0);
    assert!(count > 0, "{name} holds no cases");
    v
}

/// The cases of one group, at least one.
fn group<'a>(v: &'a Value, key: &str) -> &'a Vec<Value> {
    let a = v[key].as_array().unwrap_or_else(|| panic!("no group {key}"));
    assert!(!a.is_empty(), "group {key} holds no cases");
    a
}

fn object(v: &Value) -> Map<String, Value> {
    v.as_object().cloned().unwrap()
}

fn name(c: &Value) -> &str {
    c["name"].as_str().unwrap()
}

fn check_frame(c: &Value) {
    let text = c["text"].as_str().unwrap();
    let got = allowlist_decision(text, c["first"].as_bool().unwrap(), c["token"].as_str());
    let expect = &c["expect"];
    match (&got, expect.get("send"), expect.get("refuse")) {
        (Decision::Send(sent), Some(Value::String(s)), _) if s == "unchanged" => {
            assert_eq!(sent, text, "{}", name(c));
        }
        (Decision::Send(sent), Some(want), _) => {
            assert_eq!(&serde_json::from_str::<Value>(sent).unwrap(), want, "{}", name(c));
        }
        (Decision::Refuse { refusal, method, request_id }, None, Some(code)) => {
            assert_eq!(refusal.code(), code.as_str().unwrap(), "{}", name(c));
            assert_eq!(method.as_deref(), expect["method"].as_str(), "{} method", name(c));
            assert_eq!(request_id.as_deref(), expect["id"].as_str(), "{} id", name(c));
        }
        _ => panic!("{}: got {got:?}, expected {expect}", name(c)),
    }
}

fn check_params(c: &Value) {
    let modes: Option<BTreeSet<String>> = c["mode_fields"]
        .as_array()
        .map(|a| a.iter().map(|v| v.as_str().unwrap().to_owned()).collect());
    let got = breaks_params_rule(&object(&c["frame"]), modes.as_ref());
    assert_eq!(got, c["breaks"].as_bool().unwrap(), "{}", name(c));
}

fn check_gesture(c: &Value) {
    let denies: BTreeSet<(String, String)> = c["denies"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| (d[0].as_str().unwrap().to_owned(), d[1].as_str().unwrap().to_owned()))
        .collect();
    let got =
        needs_gesture(&object(&c["frame"]), |p, o| denies.contains(&(p.to_owned(), o.to_owned())));
    assert_eq!(got, c["needs"].as_bool().unwrap(), "{}", name(c));
}

#[test]
fn frames() {
    cases("frames.json").as_array().unwrap().iter().for_each(check_frame);
}

/// The full check in Swift's order (tests/cases/check.json). Only this crate
/// runs the file: no Swift test reads it, so `AgentPaneTransport.checkOne` has
/// its own Swift tests (for example `AgentPaneForkRelayTests`).
#[test]
fn full_check_order() {
    let all = cases("check.json");
    assert_eq!(all.as_array().unwrap().len(), 84, "check.json: the full order's 84 cases");
    for c in all.as_array().unwrap() {
        let s = &c["state"];
        let modes: Option<BTreeSet<String>> = s["mode_fields"]
            .as_array()
            .map(|a| a.iter().map(|v| v.as_str().unwrap().to_owned()).collect());
        let scope = PaneSessions::new();
        for session in s["sessions"].as_array().unwrap() {
            scope.add(session.as_str().unwrap());
        }
        let options = PermissionOptions::new();
        // A question (state `questions`) is one pending request with its
        // denies and the question mark.
        let questions: BTreeSet<&str> = s["questions"]
            .as_array()
            .map(|a| a.iter().map(|q| q.as_str().unwrap()).collect())
            .unwrap_or_default();
        for d in s["denies"].as_array().unwrap() {
            if questions.contains(d[0].as_str().unwrap()) {
                continue;
            }
            let pending = serde_json::json!({"method": "_acpmux/permission_pending", "params": {
                "permissionId": d[0], "request": {"options": [{"optionId": d[1], "kind": "reject_once"}]}}});
            options.observe(pending.as_object().unwrap(), None);
        }
        for q in &questions {
            let mut listed =
                vec![serde_json::json!({"optionId": "allow_once", "kind": "allow_once"})];
            for d in s["denies"].as_array().unwrap().iter().filter(|d| d[0] == *q) {
                listed.push(serde_json::json!({"optionId": d[1], "kind": "reject_once"}));
            }
            // The shared cases keep the question body out of `state`: the pending
            // question's item ids come from this frame's `answers` object, so the
            // answer cases exercise the key allowlist.
            let keys: Vec<String> = c["text"]
                .as_str()
                .and_then(|text| serde_json::from_str::<Value>(text).ok())
                .and_then(|frame| frame.get("params").cloned())
                .and_then(|params| params.get("answers").cloned())
                .and_then(|answers| {
                    answers.as_object().map(|answers| answers.keys().cloned().collect())
                })
                .unwrap_or_default();
            let items: Vec<Value> = keys.iter().map(|key| serde_json::json!({"id": key})).collect();
            let pending = serde_json::json!({"method": "_acpmux/permission_pending", "params": {
                "permissionId": q, "request": {"options": listed,
                    "toolCall": {"_meta": {"acpmux": {"question": {"items": items}}}}}}});
            options.observe(pending.as_object().unwrap(), None);
        }
        // The person's gesture the host holds (state `gesture`: `key` or
        // `click`); a case without it holds none.
        let gesture = match s.get("gesture").map(|g| g.as_str().unwrap()) {
            None => Gesture::None,
            Some("key") => Gesture::Key,
            Some("click") => Gesture::Click,
            Some(other) => panic!("{}: no gesture {other}", name(c)),
        };
        let state = FrameState {
            is_first: s["first"].as_bool().unwrap(),
            remote_wire: s.get("remote_wire").and_then(Value::as_bool).unwrap_or(false),
            gesture,
            local_app_token: s["token"].as_str(),
            mode_fields: modes.as_ref(),
            scope: &scope,
            options: &options,
        };
        let got = full_check(c["text"].as_str().unwrap(), &state);
        let expect = &c["expect"];
        match (&got, expect.get("refuse")) {
            (Checked::Refuse { refused, spend }, Some(code)) => {
                assert_eq!(refused.refusal.code(), code.as_str().unwrap(), "{}", name(c));
                assert_eq!(
                    refused.method.as_deref(),
                    expect["method"].as_str(),
                    "{} method",
                    name(c)
                );
                assert_eq!(refused.request_id.as_deref(), expect["id"].as_str(), "{} id", name(c));
                assert_eq!(spend.as_deref(), expect["spend"].as_str(), "{} spend", name(c));
            }
            (Checked::Frame { frame, facts }, None) => {
                assert_eq!(&Value::Object(frame.clone()), &expect["frame"], "{} frame", name(c));
                assert_eq!(facts.to_json(), expect["facts"], "{} facts", name(c));
            }
            _ => panic!("{}: got {got:?}, expected {expect}", name(c)),
        }
    }
    assert_eq!(closes_connection(Refusal::FirstFrameNotInitialize), Some((1008, "first frame")));
    assert_eq!(closes_connection(Refusal::MethodRefused), None);
}

/// Debug output never holds the LocalApp token or a ticket.
#[test]
fn debug_output_is_redacted() {
    let token = "c".repeat(64);
    let first = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#;
    let shown = format!("{:?}", allowlist_decision(first, true, Some(&token)));
    assert!(!shown.contains(&token), "{shown}");
    let scope = PaneSessions::new();
    let options = PermissionOptions::new();
    let state = FrameState {
        is_first: true,
        local_app_token: Some(&token),
        mode_fields: None,
        remote_wire: false,
        gesture: Gesture::None,
        scope: &scope,
        options: &options,
    };
    let shown = format!("{:?}", full_check(first, &state));
    assert!(!shown.contains(&token), "{shown}");
}

/// The pane's scope and the source rule (tests/cases/sources.json). Only this
/// crate runs the file; no Swift test reads it.
#[test]
fn scope_and_sources() {
    for c in cases("sources.json").as_array().unwrap() {
        let s = PaneSessions::new();
        for step in c["steps"].as_array().unwrap() {
            if let Some(session) = step["add"].as_str() {
                s.add(session);
            } else if let Some(sent) = step.get("sent") {
                s.sent(
                    sent["method"].as_str().unwrap(),
                    sent["id"].as_str(),
                    sent["handoff"].as_str(),
                    sent["owned"].as_bool().unwrap(),
                );
            } else {
                s.observe(step["observe"].as_object().unwrap());
            }
        }
        let checks = c["holds"].as_array().unwrap().len() + c["contains"].as_array().unwrap().len();
        assert!(checks > 0, "{} checks nothing", name(c));
        for h in c["holds"].as_array().unwrap() {
            assert_eq!(
                s.holds_source(h[0].as_object().unwrap()),
                h[1].as_bool().unwrap(),
                "{} holds {}",
                name(c),
                h[0]
            );
        }
        for k in c["contains"].as_array().unwrap() {
            assert_eq!(
                s.contains(k[0].as_str().unwrap()),
                k[1].as_bool().unwrap(),
                "{} contains {}",
                name(c),
                k[0]
            );
        }
    }
}

#[test]
fn params_rule() {
    cases("params.json").as_array().unwrap().iter().for_each(check_params);
}

#[test]
fn gestures() {
    cases("gestures.json").as_array().unwrap().iter().for_each(check_gesture);
}

/// AGENT-TRUST-GATE (tests/cases/trust_gate.json, its description cites the
/// sources): the pane is LocalApp-origin through the host's token only, the
/// page writes neither the token nor a forward mark, Trust needs a gesture
/// and local Don't trust does not; every peer write needs a gesture, and
/// the gate's refusals pass unfiltered.
#[test]
fn trust_gate() {
    let all = cases("trust_gate.json");
    group(&all, "frames").iter().for_each(check_frame);
    group(&all, "params").iter().for_each(check_params);
    group(&all, "gestures").iter().for_each(check_gesture);
    for m in group(&all, "unfiltered") {
        let m = m.as_str().unwrap();
        assert!(!policy().reply_shapes.contains_key(m), "{m}: its reply would lose data.reason");
    }
}

#[test]
fn trust_peer_selector_requires_a_nonempty_string() {
    for method in ["acp.trust.get", "acp.trust.set"] {
        for peer in [
            Value::Null,
            serde_json::json!(""),
            serde_json::json!(42),
            serde_json::json!(true),
            serde_json::json!({"name": "dev-box"}),
            serde_json::json!(["dev-box"]),
        ] {
            let frame = serde_json::json!({
                "jsonrpc": "2.0", "id": 1, "method": method,
                "params": {"cwd": "/x", "peer": peer}
            });
            assert!(breaks_params_rule(&object(&frame), None), "{method} must refuse peer {peer}");
        }
    }
}

#[test]
fn harnesses_peer_selector_requires_a_nonempty_string() {
    let frame = |peer: Value| {
        serde_json::json!({
            "jsonrpc": "2.0", "id": 1, "method": "_acpmux/harnesses",
            "params": {"cwd": "/x", "_meta": {"acpmux": {"peer": peer}}}
        })
    };
    assert!(!breaks_params_rule(&object(&frame(serde_json::json!("dev-box"))), None));
    for peer in [
        Value::Null,
        serde_json::json!(""),
        serde_json::json!(42),
        serde_json::json!({"name": "dev-box"}),
    ] {
        assert!(breaks_params_rule(&object(&frame(peer.clone())), None), "must refuse peer {peer}");
    }
}

#[test]
fn permission_options() {
    for c in cases("options.json").as_array().unwrap() {
        let options = PermissionOptions::new();
        for f in c["frames"].as_array().unwrap() {
            options.observe(&object(&f["frame"]), f["reply_to"].as_str());
        }
        for check in c["checks"].as_array().unwrap() {
            let (p, o, deny) = (
                check[0].as_str().unwrap(),
                check[1].as_str().unwrap(),
                check[2].as_bool().unwrap(),
            );
            assert_eq!(options.is_deny(p, o), deny, "{} {p}/{o}", name(c));
        }
    }
}

#[test]
fn replies() {
    for c in cases("replies.json").as_array().unwrap() {
        let shape = &policy().reply_shapes[c["method"].as_str().unwrap()];
        let got = filtered_reply(&object(&c["reply"]), shape, c["page_id"].as_str().unwrap());
        assert_eq!(serde_json::from_str::<Value>(&got).unwrap(), c["expected"], "{}", name(c));
    }
}

#[test]
fn tickets_prompt_meta_and_settings() {
    for c in cases("tickets.json").as_array().unwrap() {
        let frame = object(&c["frame"]);
        let taken = take_gesture_ticket(&frame);
        assert_eq!(taken.ticket.as_deref(), c["ticket"].as_str(), "{} ticket", name(c));
        assert_eq!(taken.other_meta, c["other_meta"].as_bool().unwrap(), "{} other meta", name(c));
        assert_eq!(Value::Object(taken.object), c["without_ticket"], "{} without ticket", name(c));
        assert_eq!(
            stripping_prompt_meta(&frame).map(Value::Object),
            c["prompt_stripped"].as_object().cloned().map(Value::Object),
            "{} prompt",
            name(c)
        );
        let setting = requested_setting(&frame);
        match c["setting"].as_object() {
            None => assert!(setting.is_none(), "{} setting", name(c)),
            Some(want) => {
                let s = setting.unwrap();
                assert_eq!(
                    s.session_id.as_deref(),
                    want["session_id"].as_str(),
                    "{} session",
                    name(c)
                );
                assert_eq!(s.config_id, want["config_id"].as_str().unwrap(), "{} config", name(c));
                assert_eq!(s.value.as_deref(), want["value"].as_str(), "{} value", name(c));
            }
        }
    }
}

#[test]
fn session_scope() {
    for c in cases("sessions.json").as_array().unwrap() {
        let sessions: BTreeSet<&str> =
            c["sessions"].as_array().unwrap().iter().map(|s| s.as_str().unwrap()).collect();
        let refused = session_refusal(&object(&c["frame"]), |s| sessions.contains(s));
        assert_eq!(refused.is_some(), c["refused"].as_bool().unwrap(), "{}", name(c));
        if let Some(r) = refused {
            assert_eq!(
                (r.refusal.code(), r.request_id.as_deref()),
                ("transport.session_not_in_pane", Some("4")),
                "{}",
                name(c)
            );
        }
    }
}

#[test]
fn environment_tokens_and_sockets() {
    let e = cases("environment.json");
    for t in group(&e, "tag_slugs") {
        assert_eq!(tag_slug(t[0].as_str().unwrap()).as_deref(), t[1].as_str(), "tag {}", t[0]);
    }
    for t in group(&e, "tokens") {
        assert_eq!(
            connection::parse_local_app_token(t[0].as_str().unwrap().as_bytes()).as_deref(),
            t[1].as_str(),
            "token {}",
            t[0]
        );
    }
    for s in group(&e, "sockets") {
        let got =
            default_socket_path(Path::new(s[0].as_str().unwrap()), s[1].as_u64().unwrap() as u32);
        assert_eq!(got, s[2].as_str().unwrap(), "socket {}", s[0]);
    }
    for s in group(&e, "configured_sockets") {
        let configured = s[0].as_str().unwrap();
        let got = socket_path(
            Some(configured).filter(|c| !c.is_empty()),
            Path::new(s[1].as_str().unwrap()),
            s[2].as_u64().unwrap() as u32,
        );
        assert_eq!(got, s[3].as_str().unwrap(), "configured socket {configured}");
    }
    for r in group(&e, "resolve") {
        let env: BTreeMap<String, String> = r["env"]
            .as_object()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_owned()))
            .collect();
        let exes: BTreeSet<PathBuf> = r["executables"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| PathBuf::from(p.as_str().unwrap()))
            .collect();
        let build = r["bundle_id"].as_str().map(|bundle_id| {
            cmux_agent_pane_policy::build_identity::BuildIdentity::new(
                Some(bundle_id),
                r["bundled_tag"].as_str(),
            )
        });
        let got = resolve(
            build.as_ref(),
            r["bundled"].as_str().map(Path::new),
            &env,
            Path::new(r["user_home"].as_str().unwrap()),
            r["uid"].as_u64().unwrap() as u32,
            |p| exes.contains(p),
        );
        match r["expect"].as_object() {
            None => assert!(got.is_none(), "{}", name(r)),
            Some(want) => {
                let got = got.unwrap();
                assert_eq!(
                    got.executable,
                    PathBuf::from(want["executable"].as_str().unwrap()),
                    "{}",
                    name(r)
                );
                assert_eq!(got.home, PathBuf::from(want["home"].as_str().unwrap()), "{}", name(r));
                assert_eq!(got.socket_path, want["socket"].as_str().unwrap(), "{}", name(r));
                let args: Vec<&str> =
                    want["args"].as_array().unwrap().iter().map(|a| a.as_str().unwrap()).collect();
                assert_eq!(got.daemon_arguments, args, "{}", name(r));
                assert_eq!(got.child_environment["ACPMUX_SOCKET"], got.socket_path, "{}", name(r));
            }
        }
    }
}

#[test]
fn origin_bearer_and_refusal_frame() {
    assert_eq!(connection::pane_origin(), "cmux-agent://pane");
    assert_eq!(connection::authorization("t"), "Bearer t");
    assert_eq!(
        connection::local_app_token_path(Path::new("/h")),
        PathBuf::from("/h/run/localapp.token")
    );
    let frame = cmux_agent_pane_policy::refusal_frame(
        r#""r-1""#,
        Refusal::MethodRefused,
        Some("_acpmux/peer_add"),
        true,
    );
    let v: Value = serde_json::from_str(&frame).unwrap();
    assert_eq!(v["id"], "r-1");
    assert_eq!(v["error"]["code"], -32601);
    assert_eq!(v["error"]["message"], "Refused by the cmux host");
    assert_eq!(
        v["error"]["data"],
        serde_json::json!({"code": "transport.method_refused", "origin": "native", "method": "_acpmux/peer_add", "rootRequested": true})
    );
}

#[test]
fn reading_the_token_file() {
    let dir = std::env::temp_dir().join(format!("cmux-agent-pane-policy-{}", std::process::id()));
    let run = dir.join("run");
    std::fs::create_dir_all(&run).unwrap();
    assert_eq!(connection::read_local_app_token(&dir), None, "missing file");
    std::fs::write(run.join("localapp.token"), format!("{}\n", "b".repeat(64))).unwrap();
    assert_eq!(connection::read_local_app_token(&dir), Some("b".repeat(64)));
    std::fs::write(run.join("localapp.token"), "b".repeat(300)).unwrap();
    assert_eq!(connection::read_local_app_token(&dir), None, "over 256 bytes");
    std::fs::remove_dir_all(&dir).unwrap();
}

/// The built-in policy.json parses completely: `policy()` falls back to
/// deny-all on a file that does not, which must never ship.
#[test]
fn the_built_in_policy_parses() {
    let text =
        std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("policy.json")).unwrap();
    let v: Value = serde_json::from_str(&text).unwrap();
    let p = policy();
    assert!(!p.requests.is_empty() && p.maximum_frame_bytes > 0, "policy() fell back to deny-all");
    // Whether each shape parsed is every_reply_shape_parses's question (a
    // shape that does not parse is kept as an empty filter).
    assert_eq!(p.reply_shapes.len(), v["reply_shapes"].as_object().unwrap().len());
    assert_eq!(p.requests.len(), v["requests"].as_array().unwrap().len());
}

/// Which pending permissions are questions: `toolCall._meta.acpmux.question`
/// an object, read from `_acpmux/permission_pending`, a recorded
/// `permission_request` event and a history reply; a permission ever seen
/// without it is not a question, so it has no question keys
/// ([`PermissionOptions::question_keys`] is None).
#[test]
fn question_permissions() {
    let pending = |id: &str, question: Value| {
        serde_json::json!({"method": "_acpmux/permission_pending", "params": {"permissionId": id,
            "request": {"options": [], "toolCall": {"_meta": {"acpmux": {"question": question}}}}}})
    };
    let options = PermissionOptions::new();
    options.observe(pending("q", serde_json::json!({"items": []})).as_object().unwrap(), None);
    options.observe(pending("tool", Value::Null).as_object().unwrap(), None);
    options.observe(pending("text", serde_json::json!("yes")).as_object().unwrap(), None);
    options.observe(pending("both", serde_json::json!({})).as_object().unwrap(), None);
    options.observe(pending("both", Value::Null).as_object().unwrap(), None);
    let event = serde_json::json!({"method": "_acpmux/event", "params": {"kind": "permission_request",
        "dir": "mux", "msg": {"permissionId": "ev", "request": {"options": [],
            "toolCall": {"_meta": {"acpmux": {"question": {}}}}}}}});
    options.observe(event.as_object().unwrap(), None);
    let history = serde_json::json!({"result": {"events": [{"kind": "permission_request",
        "dir": "mux", "msg": {"permissionId": "hist", "request": {
            "toolCall": {"_meta": {"acpmux": {"question": {}}}}}}}]}});
    options.observe(history.as_object().unwrap(), Some("_acpmux/events"));
    let page = serde_json::json!({"result": {"events": [{"kind": "permission_request",
        "dir": "page", "msg": {"permissionId": "forged", "request": {
            "toolCall": {"_meta": {"acpmux": {"question": {}}}}}}}]}});
    options.observe(page.as_object().unwrap(), Some("_acpmux/events"));
    for (id, question) in [
        ("q", true),
        ("ev", true),
        ("hist", true),
        ("tool", false),
        ("text", false),
        ("both", false),
        ("forged", false),
        ("never", false),
    ] {
        assert_eq!(options.question_keys(id).is_some(), question, "{id}");
    }
}

/// The keys a question's `answers` may use (tests/cases/question_keys.json):
/// the normalized question's item ids and prompts, else Claude Code's own
/// AskUserQuestion's `toolCall.rawInput.questions[].question`
/// (AgentPaneUserGestures.swift `questionKeys`, #28129); None for a request
/// that is no question.
#[test]
fn question_answer_keys() {
    for c in cases("question_keys.json").as_array().unwrap() {
        let options = PermissionOptions::new();
        let pending = serde_json::json!({"method": "_acpmux/permission_pending",
            "params": {"permissionId": "p", "request": c["request"]}});
        options.observe(pending.as_object().unwrap(), None);
        let want: Option<BTreeSet<String>> = c["keys"]
            .as_array()
            .map(|a| a.iter().map(|k| k.as_str().unwrap().to_owned()).collect());
        assert_eq!(options.question_keys("p"), want, "{}", name(c));
    }
}

/// A prompt block's upload reference (tests/cases/prompt_uploads.json, the
/// Swift `AgentPanePromptUploadMetaTests` cases): a top-level `image` or
/// `resource_link` block keeps exactly `_meta.acpmux.upload {uploadId,
/// fileName}` when it is a valid reference with no bytes; every other block
/// `_meta`, at every depth, goes (AcpmuxPaneMethods+Uploads.swift
/// `promptUploadMeta`, #25979).
#[test]
fn prompt_upload_references() {
    let all = cases("prompt_uploads.json");
    for c in all.as_array().unwrap() {
        assert_eq!(
            stripping_prompt_meta(&object(&c["frame"])).map(Value::Object),
            c["prompt_stripped"].as_object().cloned().map(Value::Object),
            "{}",
            name(c)
        );
    }
}

/// `_acpmux/route/default.set` is allowlisted with `scope` and `routeId` (string or null) so the
/// model picker can switch or clear a family default route without needing session scope.
#[test]
fn route_default_set_is_allowlisted() {
    let scope = PaneSessions::new();
    let options = PermissionOptions::new();
    let state = FrameState {
        is_first: false,
        remote_wire: false,
        gesture: Gesture::None,
        local_app_token: None,
        mode_fields: None,
        scope: &scope,
        options: &options,
    };
    for text in [
        r#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/route/default.set","params":{"scope":"family:claude","routeId":"claude-work"}}"#,
        r#"{"jsonrpc":"2.0","id":2,"method":"_acpmux/route/default.set","params":{"scope":"family:codex","routeId":null}}"#,
    ] {
        assert!(matches!(full_check(text, &state), Checked::Frame { .. }), "{text}");
    }
    // P0 strips unknown fields before checking the intent. An inference choice belongs to a
    // particular chat, never the family default, even when the page sends valid mode metadata.
    let extra = r#"{"jsonrpc":"2.0","id":3,"method":"_acpmux/route/default.set","params":{"scope":"family:claude","routeId":"claude-work","extra":true,"_meta":{"acpmux":{"inferenceMode":"zdr"}}}}"#;
    let Checked::Frame { frame, facts } = full_check(extra, &state) else {
        panic!("a newer page must still be able to set its family default");
    };
    assert_eq!(
        frame["params"],
        serde_json::json!({"scope": "family:claude", "routeId": "claude-work"})
    );
    assert_eq!(facts.dropped, ["_meta", "extra"]);
    let bad = r#"{"jsonrpc":"2.0","id":3,"method":"_acpmux/route/default.set","params":{"scope":"family:claude","routeId":"claude-work","extra":true}}"#;
    match full_check(bad, &state) {
        Checked::Frame { frame, facts } => {
            assert_eq!(facts.dropped, vec!["extra"]);
            let params = frame.get("params").and_then(Value::as_object).expect("params object");
            assert!(!params.contains_key("extra"), "unknown param must be stripped: {frame:?}");
            assert_eq!(params.get("scope").and_then(Value::as_str), Some("family:claude"));
            assert_eq!(params.get("routeId").and_then(Value::as_str), Some("claude-work"));
        }
        other => panic!("expected full_check to strip unknown param `extra`, got {other:?}"),
    }
}

/// `_acpmux/pick/next` is allowlisted with `current`, `change`, and `offers` so the model picker
/// can ask acpmux for the next pick without session scope, and unknown keys are stripped.
#[test]
fn pick_next_is_allowlisted() {
    let scope = PaneSessions::new();
    let options = PermissionOptions::new();
    let state = FrameState {
        is_first: false,
        remote_wire: false,
        gesture: Gesture::None,
        local_app_token: None,
        mode_fields: None,
        scope: &scope,
        options: &options,
    };
    let ok = r#"{"jsonrpc":"2.0","id":1,"method":"_acpmux/pick/next","params":{"current":{},"change":{"kind":"account"},"offers":[]}}"#;
    assert!(matches!(full_check(ok, &state), Checked::Frame { .. }), "{ok}");
    let extra = r#"{"jsonrpc":"2.0","id":2,"method":"_acpmux/pick/next","params":{"current":{},"change":{"kind":"account"},"offers":[],"extra":true}}"#;
    match full_check(extra, &state) {
        Checked::Frame { frame, facts } => {
            assert_eq!(facts.dropped, vec!["extra"]);
            let params = frame.get("params").and_then(Value::as_object).expect("params object");
            assert!(!params.contains_key("extra"));
        }
        other => panic!("expected full_check to strip unknown param `extra`, got {other:?}"),
    }
}
