//! `_acpmux/status`'s `update_pending`: a deb/rpm upgrade installed new binaries this daemon waits
//! to restart onto, busy sessions holding it (`cmux host package-upgraded`, cmux-host
//! `package_upgrade.rs`). `{version, since}`, null when nothing waits; the client shows "update
//! available" and an older one ignores it.

use serde_json::{Value, json};

/// The status field, read off the async workers (two small file reads).
pub async fn status() -> Value {
    tokio::task::spawn_blocking(read).await.unwrap_or(Value::Null)
}

/// The package drain's marker on this boot (`cmux_server_core::update_pending`), else null.
pub fn read() -> Value {
    use cmux_server_core::update_pending::{PATH, current};
    let Ok(text) = std::fs::read_to_string(PATH) else { return Value::Null };
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok();
    current(&text, boot.as_deref()).map_or(Value::Null, |p| json!(p))
}
