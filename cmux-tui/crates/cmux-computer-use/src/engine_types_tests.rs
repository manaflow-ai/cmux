//! Preserve the MCP wire contract while projecting outlines before copying.

use super::*;
use crate::wire::TargetScope;

fn previous_mcp(out: &ToolOutput) -> Value {
    let mut body = out.body.clone();
    let mut texts = Vec::new();
    let mut take = |object: Option<&mut serde_json::Map<String, Value>>, place: &'static str| {
        if let Some(object) = object
            && let Some(Value::String(text)) = object.remove("tree")
        {
            object.remove("root");
            object.remove("frames_in");
            texts.push((place, text));
        }
    };
    take(body.as_object_mut(), "tree");
    take(body.get_mut("state").and_then(Value::as_object_mut), "state.tree");
    let mut content = vec![json!({"type": "text", "text": body.to_string()})];
    for (from, text) in texts {
        content.push(json!({"type": "text", "text": text, "_meta": {OUTLINE_META: from}}));
    }
    if let Some(png) = &out.png_base64 {
        content.push(json!({"type": "image", "data": png, "mimeType": "image/png"}));
    }
    json!({"content": content, "isError": out.is_error})
}

#[test]
fn mcp_projection_preserves_wire_contract() {
    let roots = json!({"children": (0..4096).map(|id| json!({
        "id": id.to_string(), "name": format!("synthetic row {id}")
    })).collect::<Vec<_>>()});
    let bodies = [
        json!({"tree": "outline\nrow", "root": roots, "frames_in": "pixels", "other": 1}),
        json!({"state": {"tree": "", "root": roots, "frames_in": "pixels", "other": 2}}),
        json!({"tree": "top", "root": roots, "frames_in": "pixels",
               "state": {"tree": "nested", "root": roots, "frames_in": "pixels"}}),
        json!({"root": roots, "frames_in": "pixels", "state": {"root": roots}}),
        json!({"tree": {"unexpected": true}, "root": roots, "frames_in": "pixels",
               "state": {"tree": null, "root": roots, "frames_in": "pixels"}}),
        json!({"state": [{"tree": "unrelated", "root": {"kept": true}}]}),
        json!({"state": {"tree": "nested", "state": {"tree": "deeper", "root": "kept"}}}),
        json!(["plain", {"tree": "unrelated", "root": "kept"}]),
        Value::Null,
    ];
    for body in bodies {
        for is_error in [false, true] {
            for image in [false, true] {
                let mut out = ToolOutput::ok(body.clone());
                out.is_error = is_error;
                if image {
                    out.png_base64 = Some("AAAA".into());
                }
                let before = out.clone();
                assert_eq!(out.to_mcp(), previous_mcp(&out));
                assert_eq!(out, before, "direct caller's observation must remain intact");
            }
        }
    }
}

#[test]
fn call_context_debug_keeps_only_operational_flags() {
    let context = CallContext {
        session: "fixture-private-session".into(),
        label: "fixture-private-label".into(),
        call_id: Some("fixture-private-call".into()),
        origin: OriginKind::Remote {
            machine: "fixture-private-machine".into(),
            same_account: true,
        },
        tag: Some("fixture-private-tag".into()),
        scope: Some(TargetScope {
            app_id: "fixture-private-app".into(),
            window_id: "fixture-private-window".into(),
        }),
    };
    assert_eq!(
        format!("{context:?}"),
        "CallContext { origin: \"remote\", has_call_id: true, scoped: true, .. }"
    );
    assert!(!format!("{context:#?}").contains("fixture-private-"));
}

#[test]
fn tool_output_debug_omits_payload_and_preserves_result_encodings() {
    let mut output = ToolOutput::error("fixture-private-code", "fixture-private-error");
    output.body = json!({
        "tree": "fixture-private-tree",
        "data_base64": "fixture-private-recording"
    });
    output.png_base64 = Some("fixture-private-image".into());

    assert_eq!(
        format!("{output:?}"),
        "ToolOutput { is_error: true, has_code: true, has_image: true, .. }"
    );
    assert!(!format!("{output:#?}").contains("fixture-private-"));

    let encoded = output.to_json();
    assert_eq!(encoded["body"]["tree"], "fixture-private-tree");
    assert_eq!(encoded["png"], "fixture-private-image");
    assert_eq!(ToolOutput::from_json(&encoded), Some(output.clone()));
    let mcp = output.to_mcp().to_string();
    assert!(mcp.contains("fixture-private-tree"));
    assert!(mcp.contains("fixture-private-recording"));
    assert!(mcp.contains("fixture-private-image"));
}
