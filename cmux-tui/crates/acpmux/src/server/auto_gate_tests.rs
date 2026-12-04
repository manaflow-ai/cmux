use serde_json::json;

use super::no_machine;
use crate::rpc::RpcError;

#[test]
fn a_move_with_no_cloud_machine_is_told_by_the_stores_reason() {
    let refused = |reason: &str| {
        RpcError::new(-32000, "This chat was not moved to the Cloud")
            .with_data(json!({"reason": reason, "retryable": false}))
    };
    assert!(no_machine(&refused("auto.no_machine")));
    for other in ["auto.off", "auto.unreachable", "auto.signed_out", "auto.not_copied"] {
        assert!(!no_machine(&refused(other)), "{other}");
    }
    assert!(!no_machine(&RpcError::new(-32000, "auto.no_machine in the text only")));
}
