use super::*;

#[test]
fn equal_senders_share_one_value() {
    let mut senders = Vec::new();
    let a = json!({"label": "lane-1", "relay": {"by": "mesh-hub"}});
    let b = json!({"label": "lane-2"});
    let first = intern_sender(&mut senders, &a);
    let other = intern_sender(&mut senders, &b);
    let again = intern_sender(&mut senders, &a.clone());
    assert!(std::sync::Arc::ptr_eq(&first, &again));
    assert!(!std::sync::Arc::ptr_eq(&first, &other));
    assert_eq!(senders.len(), 2);
    for i in 0..SENDERS_SHARED + 4 {
        intern_sender(&mut senders, &json!({ "label": i }));
    }
    assert_eq!(senders.len(), SENDERS_SHARED);
}
