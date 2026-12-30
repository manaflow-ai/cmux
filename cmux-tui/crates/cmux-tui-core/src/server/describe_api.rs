//! `describe-api`: what this daemon serves on its socket, one section per
//! surface of `cmux-tui/spec/api-registry.json` it answers (the mux protocol
//! and the `cmux.protocol/2` resource API share this socket and process, so
//! one answer carries both; hq RFD versioned-method-registry). Each section
//! names its version range, its capabilities and the registry's digest and
//! counts for its spec, so a peer of another build can tell before calling
//! whether its method lists match and what it may use. Built once per process
//! (the registry is compiled in and CI keeps it equal to the specs).

use std::sync::OnceLock;

use serde_json::{Value, json};

/// Advertised in `identify` when the daemon answers `describe-api`.
pub const API_DESCRIBE_CAPABILITY: &str = "api-describe-v1";

/// The committed registry (cmux-tui/spec/api-registry.json), compressed and inflated once on build.
static API_REGISTRY: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../../spec/api-registry.json"));

/// The registry surfaces this daemon serves.
pub(crate) const SURFACES: [&str; 2] = ["mux", "resource-api-v2"];

/// The registry row `id`'s `{digest, counts}`, or nulls when it has none.
pub(crate) fn registry_row(registry: &Value, id: &str) -> (Value, Value) {
    registry
        .get("surfaces")
        .and_then(Value::as_array)
        .and_then(|rows| rows.iter().find(|row| row.get("id").and_then(Value::as_str) == Some(id)))
        .map_or((Value::Null, Value::Null), |row| (field(row, "digest"), field(row, "counts")))
}

/// `value[key]` without the panicking index: null when absent.
fn field(value: &Value, key: &str) -> Value {
    value.get(key).cloned().unwrap_or(Value::Null)
}

fn build() -> Value {
    let registry: Value = serde_json::from_str(&API_REGISTRY.inflate()).unwrap_or(Value::Null);
    let (revision, min_revision) = crate::server::api_revision_wire::identify_fields();
    let (api_version, min_api_version) = crate::server::api_revision_wire::identify_versions();
    let (mux_digest, mux_counts) = registry_row(&registry, SURFACES[0]);
    let catalog: Value =
        serde_json::from_str(crate::packed_catalogs::RESOURCE_OPERATIONS_V2).unwrap_or(Value::Null);
    let schema_version = field(&catalog, "schema_version");
    let mut operations: Vec<&str> = catalog
        .get("operations")
        .and_then(Value::as_object)
        .into_iter()
        .flat_map(|ops| ops.keys().map(String::as_str))
        .collect();
    operations.sort_unstable();
    let (v2_digest, v2_counts) = registry_row(&registry, SURFACES[1]);
    json!({
        "registry": field(&registry, "registry"),
        "surfaces": [
            {
                "id": SURFACES[0],
                "protocol": crate::server::PROTOCOL_VERSION,
                "version": revision,
                "min_version": min_revision,
                "api_version": api_version,
                "min_api_version": min_api_version,
                "capabilities": crate::server::capabilities::always_identified(),
                "digest": mux_digest,
                "counts": mux_counts,
            },
            {
                "id": SURFACES[1],
                "protocol": field(&catalog, "protocol"),
                "version": schema_version,
                "min_version": schema_version,
                "capabilities": operations,
                "digest": v2_digest,
                "counts": v2_counts,
            },
        ],
    })
}

/// The `describe-api` reply.
pub(in crate::server) fn describe_api() -> anyhow::Result<Value> {
    static REPLY: OnceLock<Value> = OnceLock::new();
    Ok(REPLY.get_or_init(build).clone())
}

#[cfg(test)]
#[path = "describe_api_tests.rs"]
mod tests;
