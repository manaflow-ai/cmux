use super::*;

#[test]
fn an_agent_is_its_names_and_its_menu() {
    let answer = plain(&json!({
        "catalog": {"generatedAt": "x"},
        "harnesses": [
            {"harness": "claude", "kind": "acp", "isDefault": true,
             "topModels": ["opus", "gone"],
             "models": [
                {"id": "opus", "name": "Opus", "curated": true, "efforts": ["high"]},
                {"id": "old", "name": "Old"},
                {"id": "gone", "name": "Gone", "unavailable": "not on this account"}],
             "catalog": {"id": "claude", "name": "Claude Code", "defaultModel": "opus"}},
            {"harness": "mine", "isDefault": false, "probeSignIn": true,
             "probeError": "/Users/me/bin/mine: 401",
             "models": [{"id": "default", "name": ""}, {"name": "no id"}]},
            {"kind": "acp"},
        ],
    }));
    assert_eq!(
        answer,
        json!({"harnesses": [
            {"id": "claude", "name": "Claude Code", "default": true, "model": "opus",
             "models": [{"id": "opus", "name": "Opus"}], "sign_in": false},
            {"id": "mine", "name": "mine", "default": false, "model": null,
             "models": [{"id": "default", "name": "default"}], "sign_in": true},
        ]})
    );
    assert_eq!(plain(&json!({})), json!({"harnesses": []}));
}
