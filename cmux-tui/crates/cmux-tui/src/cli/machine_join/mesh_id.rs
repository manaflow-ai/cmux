//! The id a joined machine's daemon has on the mesh hub.

use serde_json::Value;

use super::{CallError, Platform, clean};

/// The mesh daemon id of the credentials row `entry`: a mesh field when it has one, else its node
/// key (`wgPublicKey`), which is the id the hub lists its daemon by. A browser (`web`) carries
/// nothing and a revoked machine has left, so the key names no daemon of theirs.
pub(super) fn of(entry: &Value, platform: Option<&str>, revoked: bool) -> Option<String> {
    let text = |key: &str| {
        entry.get(key).and_then(Value::as_str).map(clean).filter(|text| !text.is_empty())
    };
    text("meshIdentity")
        .or_else(|| text("meshPeerId"))
        .or_else(|| if revoked || platform == Some("web") { None } else { text("wgPublicKey") })
}

impl Platform {
    /// The mesh's daemon ids for `daemon_id` (`GET /v1/mesh/sessions?daemonId=`): the
    /// address book's `daemons[].daemonId`.
    pub(in crate::cli) fn mesh_daemons(&self, daemon_id: &str) -> Result<Vec<String>, CallError> {
        // A node key has `+`, `/` and `=`.
        let query = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("daemonId", daemon_id)
            .finish();
        let path = format!("/v1/mesh/sessions?{query}");
        let body = self.runtime.block_on(self.call(reqwest::Method::GET, &path, None))?;
        let daemons =
            body.get("daemons").and_then(Value::as_array).ok_or(CallError::Unreadable(200))?;
        Ok(daemons
            .iter()
            .filter_map(|d| d.get("daemonId").and_then(Value::as_str))
            .map(str::to_owned)
            .collect())
    }
}

#[cfg(test)]
mod tests;
