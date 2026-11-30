//! The closed retention plan must reach the app through the shipped JSON ABI, not only Rust unit tests.
use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(request: &[u8], operation: &CStr) -> (i32, Vec<u8>) {
    let mut output = [0_u8; 16384];
    let mut written = 0_usize;
    // SAFETY: request and output remain live for the call; each pointer has its stated length,
    // the operation is NUL-terminated, and written is a valid exclusive output pointer.
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut written,
        )
    };
    (code, output[..written].to_vec())
}

fn plan(facts: Value) -> Value {
    let (code, reply) = call(&serde_json::to_vec(&facts).unwrap(), c"window_closed_retention_plan");
    assert_eq!(code, OK);
    serde_json::from_slice(&reply).unwrap()
}

#[test]
fn closed_retention_plan_answers_over_the_abi() {
    let now = 1_795_990_000_000_u64;
    let day = 86_400_000_u64;
    assert_eq!(
        plan(
            json!({"maxGroups": 3, "maxAgeDays": 7, "count": 4, "full": false, "oldestMs": now - 8 * day, "nowMs": now})
        ),
        json!({"prune": {"beforeMs": now - 7 * day, "keepNewest": 3}, "afterMs": null})
    );
    // Swift's JSONEncoder leaves a nil oldest out.
    assert_eq!(
        plan(json!({"maxGroups": 0, "maxAgeDays": 1, "count": 0, "full": false, "nowMs": now})),
        json!({"prune": null, "afterMs": null})
    );
    assert_eq!(
        plan(
            json!({"maxGroups": 0, "maxAgeDays": 1, "count": 1, "full": false, "oldestMs": now, "nowMs": now})
        ),
        json!({"prune": null, "afterMs": day + 1})
    );
}

#[test]
fn closed_retention_plan_refuses_a_malformed_request() {
    let (code, _) = call(b"{\"maxGroups\": \"x\"}", c"window_closed_retention_plan");
    assert_eq!(code, ERR_INVALID);
}
