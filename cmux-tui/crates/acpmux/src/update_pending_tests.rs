use super::*;

#[tokio::test]
async fn the_status_reply_always_names_update_pending() {
    let v = with(json!({"build": "x"})).await;
    assert_eq!(v["build"], "x");
    let p = v.get("update_pending").expect("the key is always there");
    assert!(p.is_null() || (p["version"].is_string() && p["since"].is_u64()), "{v}");
}
