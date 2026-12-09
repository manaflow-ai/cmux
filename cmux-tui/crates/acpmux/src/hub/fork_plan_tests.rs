use super::*;

fn meta(mut v: Value) -> crate::store::SessionMeta {
    let base = json!({"schema": crate::store::META_SCHEMA, "id": "c", "name": "c",
        "harness": "h", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2});
    for (k, val) in base.as_object().unwrap() {
        v[k] = val.clone();
    }
    serde_json::from_value(v).unwrap()
}

#[test]
fn plan_is_read_from_the_mode_or_codexs_collaboration_mode() {
    let claude = meta(json!({"modes": {"currentModeId": "plan",
        "availableModes": [{"id": "default"}, {"id": "plan"}]}}));
    assert!(in_plan(&claude) && offers_plan_mode(&claude));
    let codex =
        meta(json!({"modes": {"currentModeId": "auto", "availableModes": [{"id": "auto"}]},
        "configOptions": [{"id": "collaboration_mode", "currentValue": "plan",
                            "options": [{"value": "default"}, {"value": "plan"}]}]}));
    assert!(in_plan(&codex) && !offers_plan_mode(&codex));
    assert!(option_lists(&codex, COLLABORATION, PLAN));
    let neither =
        meta(json!({"modes": {"currentModeId": "normal", "availableModes": [{"id": "normal"}]}}));
    assert!(!in_plan(&neither) && !offers_plan_mode(&neither));
    assert!(!option_lists(&neither, COLLABORATION, PLAN));
}
