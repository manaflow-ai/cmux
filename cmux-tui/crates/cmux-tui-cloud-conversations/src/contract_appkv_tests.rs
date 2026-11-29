use super::*;

#[test]
fn appkv_frames_and_op_bodies() {
    let snapshot = json!({"t":"snapshot","stream":"appkv:u","seq":3,"rows":{"table":"kv","rows":[
        {"key":"r1","n":null,"row":{"app":"cmux/todo","key":"item:1","value":{"t":"a"},"revision":7,"updated_ms":5}},
        {"key":"r2","n":null,"row":{"app":"","key":"x"}}]}});
    let rows = appkv_snapshot_rows(&snapshot).expect("rows");
    assert_eq!(rows.len(), 1, "a malformed row is skipped");
    assert_eq!((rows[0].row_key.as_str(), rows[0].revision), ("r1", 7));
    assert_eq!(appkv_snapshot_rows(&json!({"t":"snapshot","seq":1})), None);
    let event = json!({"t":"event","effects":{"state":{"revision":4},"writes":[
        {"op":"upsert","table":"kv","key":"r1","row":{"app":"a","key":"k","value":1,"revision":2}},
        {"op":"delete","table":"kv","key":"r9"}]}});
    let writes = appkv_writes(&event).expect("writes");
    assert!(matches!(&writes[0], AppKvWrite::Upsert(row) if row.value == json!(1)));
    assert_eq!(writes[1], AppKvWrite::Delete { row_key: "r9".into(), revision: Some(4) });
    assert_eq!(appkv_writes(&json!({"t":"event"})), None);
    let set = appkv_op_body("a", "k", Some(&json!([1])), "key1").unwrap();
    assert_eq!(
        set,
        json!({"op":"appkv.set","params":{"app":"a","key":"k","value":[1]},"idempotency_key":"key1"})
    );
    let delete = appkv_op_body("a", "k", None, "key2").unwrap();
    assert_eq!(delete["op"], "appkv.delete");
    assert!(appkv_op_body("a", "k", None, "").is_err());
    // The head counts every row: a snapshot with fewer is a part.
    let head = json!({"state":{"revision":12,"apps":{"cmux/todo":{"bytes":9,"keys":2}}}});
    assert_eq!(appkv_snapshot_head(&head, 1), (12, false));
    assert_eq!(appkv_snapshot_head(&head, 2), (12, true));
    // Counts it cannot read never make a part look whole.
    let listed = json!({"state":{"revision":12,"apps":[{"app":"cmux/todo","keys":2}]}});
    assert_eq!(appkv_snapshot_head(&listed, 1), (12, false));
    assert_eq!(appkv_snapshot_head(&listed, 2), (12, true));
    for state in [json!({"revision":12}), json!({"revision":12,"apps":{"a":{"bytes":1}}})] {
        assert_eq!(appkv_snapshot_head(&json!({ "state": state }), 1), (12, false));
    }
    let empty = json!({"state":{"revision":0,"apps":{}}});
    assert_eq!(appkv_snapshot_head(&empty, 0), (0, true));
    let page = json!({"rows":[{"app":"a","key":"k","value":1,"revision":3}],
                      "next_after_revision":3,"revision":12});
    let (rows, next, revision) = appkv_list_page(&page).unwrap();
    assert_eq!((rows[0].row_key.as_str(), next, revision), ("", Some(3), 12));
    assert!(appkv_list_page(&json!({})).is_err());
    let last = json!({"rows":[],"next_after_revision":null,"revision":12});
    assert_eq!(appkv_list_page(&last).unwrap().1, None);
    // A page that does not name its next cursor is not the last one.
    assert!(appkv_list_page(&json!({"rows":[],"revision":12})).is_err());
    assert!(appkv_list_page(&json!({"rows":[],"next_after_revision":"3"})).is_err());
}
