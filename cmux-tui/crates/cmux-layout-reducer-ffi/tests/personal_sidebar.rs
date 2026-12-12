//! `personal_mixed_order` and `personal_group_lifecycle` through the C ABI, as the
//! Mac app's `PersonalSidebar` and `PersonalGroupLife` send them.

use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};

fn call(operation: &std::ffi::CStr, request: &Value) -> (i32, Option<Value>) {
    let request = serde_json::to_vec(request).unwrap();
    let mut output = vec![0u8; 4096];
    let mut len = 0usize;
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut len,
        )
    };
    let body = (code == OK).then(|| serde_json::from_slice(&output[..len]).expect("JSON"));
    (code, body)
}

#[test]
fn a_group_before_another_group_takes_its_place() {
    let (code, body) = call(
        c"personal_mixed_order",
        &json!({"rule": "groupPlacement", "group": "c", "follower": {"group": {"id": "a"}},
                "groups": [{"id": "a", "topIndex": 1}, {"id": "c"}], "rows": 5, "mixed": true}),
    );
    assert_eq!(code, OK);
    assert_eq!(body, Some(json!({"top": "set", "topIndex": 1, "move": 0})));
}

#[test]
fn a_drop_after_a_run_of_groups_regroups_them() {
    let (code, body) = call(
        c"personal_mixed_order",
        &json!({"rule": "mixedDrop", "nodes": [{"workspace": {"row": 0}}, {"group": {"id": "x"}}],
                "slot": 2, "groups": [{"id": "x", "topIndex": 1}], "rows": ["s/a", "s/b"], "moving": []}),
    );
    assert_eq!(code, OK);
    assert_eq!(body, Some(json!({"regroup": ["x"]})));
}

#[test]
fn the_lifecycle_answers_each_rule() {
    let rows = json!([{"member": "s/a", "group": "g", "live": true}, {"member": "s/b", "group": "g", "live": false}]);
    let groups = json!([{"id": "g"}, {"id": "p", "pinned": true}]);
    let emptied = call(
        c"personal_group_lifecycle",
        &json!({"rule": "emptied", "groups": groups, "rows": rows, "leaving": ["s/a"]}),
    );
    assert_eq!(emptied.1, Some(json!({"groups": ["g"]})));
    let whole = call(
        c"personal_group_lifecycle",
        &json!({"rule": "whole", "groups": groups, "rows": rows, "members": ["s/a"]}),
    );
    assert_eq!(whole.1, Some(json!({"group": "g"})));
    let empty =
        call(c"personal_group_lifecycle", &json!({"rule": "isEmpty", "rows": rows, "group": "g"}));
    assert_eq!(empty.1, Some(json!({"empty": false})));
    let prunable = call(
        c"personal_group_lifecycle",
        &json!({"rule": "prunable", "groups": groups, "closing": ["g", "p"]}),
    );
    assert_eq!(prunable.1, Some(json!({"groups": ["g"]})));
}

#[test]
fn an_unknown_rule_is_refused() {
    let (code, _) = call(c"personal_group_lifecycle", &json!({"rule": "nope"}));
    assert_eq!(code, ERR_INVALID);
}
