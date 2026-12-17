use super::*;
use crate::wire::TargetScope;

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
