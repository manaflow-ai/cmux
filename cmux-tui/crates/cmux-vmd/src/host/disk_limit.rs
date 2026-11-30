//! Per-machine disk IO limit (security review S8): one guest must not saturate the host's disk
//! and stall every neighbour. Firecracker's own `rate_limiter` on the root drive caps bandwidth
//! and operations per second; both default to 0, which sends the drive body unchanged.

use serde_json::{Value, json};

/// The `PUT /drives/rootfs` body, with a `rate_limiter` only when a limit is set.
pub(super) fn rootfs_drive(disk_mbps: u32, disk_iops: u32) -> Value {
    let mut body = json!({
        "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false,
    });
    let mut limiter = serde_json::Map::new();
    if disk_mbps > 0 {
        // A token bucket refilled each second: MB/s in bytes.
        limiter.insert(
            "bandwidth".into(),
            json!({"size": u64::from(disk_mbps).saturating_mul(1_000_000), "refill_time": 1000}),
        );
    }
    if disk_iops > 0 {
        limiter.insert("ops".into(), json!({"size": u64::from(disk_iops), "refill_time": 1000}));
    }
    if let (false, Some(obj)) = (limiter.is_empty(), body.as_object_mut()) {
        obj.insert("rate_limiter".into(), Value::Object(limiter));
    }
    body
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_limit_keeps_the_drive_body_unchanged() {
        assert_eq!(
            rootfs_drive(0, 0).to_string(),
            json!({
                "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false,
            })
            .to_string()
        );
    }

    #[test]
    fn limits_become_token_buckets() {
        let b = rootfs_drive(200, 5000);
        assert_eq!(
            b["rate_limiter"]["bandwidth"],
            json!({"size": 200_000_000u64, "refill_time": 1000})
        );
        assert_eq!(b["rate_limiter"]["ops"], json!({"size": 5000, "refill_time": 1000}));
        let only_ops = rootfs_drive(0, 100);
        assert!(only_ops["rate_limiter"].get("bandwidth").is_none());
        assert_eq!(only_ops["rate_limiter"]["ops"]["size"], 100);
    }
}
