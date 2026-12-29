//! Minified v2 resource operation catalog for `resource::error`.

use cmux_embed::minified_json_str;

pub static RESOURCE_OPERATIONS_V2: &str =
    minified_json_str!(include_str!("../../../spec/resource-operations-v2.json"));
