//! The JSON catalogs the daemon and the CLI both read, compiled in once for both. As plain
//! `include_str!` text in each reader they were 7.6 MB of the binary, the resource and action
//! catalogs twice. The action and Cloud catalogs are compressed (cmux-embed): each reader parses
//! its catalog once and keeps the parse, so it inflates with `inflate()` and drops the text.

use cmux_embed::{PackedStr, minified_json_str, packed_str};

/// The v2 resource operation catalog (cmux-tui/spec/resource-operations-v2.json), kept as plain
/// UTF-8 JSON (not zstd-compressed) so every `cmux mcp serve` process borrows raw slices directly
/// from the binary's shared clean pages without per-process heap inflation (cli/mcp/v2_tools.rs).
/// Compile-time RFC 8259 whitespace minification strips ~551 KiB of indentation/newlines while
/// preserving every JSON value and key order verbatim.
pub static RESOURCE_OPERATIONS_V2: &str =
    minified_json_str!(include_str!("../../../spec/resource-operations-v2.json"));

/// The raw mux protocol schema (cmux-tui/spec/sdk-schema.json), 0.8 MB of text: only
/// `api-list` and `api-llms` read it, once per process (server/api_list.rs).
pub static SDK_SCHEMA: PackedStr = packed_str!(include_str!("../../../spec/sdk-schema.json"));

/// The action catalog (plans/cmux-next/action-surfaces.json).
pub static ACTION_SURFACES: PackedStr =
    packed_str!(include_str!("../../../../plans/cmux-next/action-surfaces.json"));

/// The generated Cloud operation catalog (backend/catalog/cloud-operations.json).
pub static CLOUD_OPERATIONS: PackedStr =
    packed_str!(include_str!("../../../../backend/catalog/cloud-operations.json"));

#[cfg(test)]
mod tests {
    use super::RESOURCE_OPERATIONS_V2;
    use serde_json::Value;

    #[test]
    fn resource_operations_v2_minified_matches_raw_json() {
        let raw = include_str!("../../../spec/resource-operations-v2.json");
        assert!(RESOURCE_OPERATIONS_V2.len() < raw.len());
        let expected: Value = serde_json::from_str(raw).expect("raw catalog");
        let actual: Value = serde_json::from_str(RESOURCE_OPERATIONS_V2).expect("minified catalog");
        assert_eq!(actual, expected);
    }
}
