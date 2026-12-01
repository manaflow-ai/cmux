//! `_acpmux/status`'s `update_pending`: a deb/rpm upgrade installed new binaries this daemon waits
//! to restart onto, busy sessions holding it (`cmux host package-upgraded`, cmux-host
//! `package_upgrade.rs`). `{version, since}`, null when nothing waits; the client shows "update
//! available" and an older one ignores it. Added where the request is answered
//! (`server/requests.rs`), so `Hub::status` (a god file at its ceiling) is unchanged.

use serde_json::{Value, json};

/// `status` with its `update_pending` field.
pub async fn with(mut status: Value) -> Value {
    let pending = status_field().await;
    if let Some(map) = status.as_object_mut() {
        map.insert("update_pending".to_owned(), pending);
    }
    status
}

/// The field, read off the async workers (two small file reads) within the status budget.
pub async fn status_field() -> Value {
    // Reused for a second (`qos::Recent`): a status asked many times a second reads it once.
    static PENDING: crate::qos::Recent<(), Value> =
        crate::qos::Recent::new(crate::qos::STATUS_READ_KEEP);
    match tokio::time::timeout(crate::hub::views::STATUS_READING_BUDGET, PENDING.get((), read))
        .await
    {
        Ok(Some(v)) => v,
        _ => Value::Null,
    }
}

/// The package drain's marker on this boot (`cmux_server_core::update_pending`), else null.
pub fn read() -> Value {
    use cmux_server_core::update_pending::{PATH, current};
    let Ok(text) = std::fs::read_to_string(PATH) else { return Value::Null };
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok();
    current(&text, boot.as_deref()).map_or(Value::Null, |p| json!(p))
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn the_status_reply_always_names_update_pending() {
        let v = with(json!({"build": "x"})).await;
        assert_eq!(v["build"], "x");
        let p = v.get("update_pending").expect("the key is always there");
        assert!(p.is_null() || (p["version"].is_string() && p["since"].is_u64()), "{v}");
    }
}
