//! App ids (`tabs.newTabApp`, validation `domain:app_id`): exactly the ids an
//! app manifest may have. The rule is the manifest schema's own
//! `properties.id.pattern`, read from the schema the manifest validator
//! (cmux-app-manifest) embeds, never restated. Swift
//! (`SettingsSchema.appIDPattern`, generated) and the web page read the same
//! pattern.

#[cfg(feature = "schema")]
use std::sync::OnceLock;

#[cfg(feature = "schema")]
use serde_json::Value;

/// The cmux-app manifest JSON Schema; `cmux_app_manifest::SCHEMA` is this same static, so the
/// binary carries one copy. Minified at compile time when `schema` (which already depends on
/// `cmux-embed`) is enabled, keeping `app-manifest-schema` standalone zero-extra-dep.
#[cfg(feature = "schema")]
static MANIFEST_SCHEMA_PACKED: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../cmux-app-host/schema/v2/cmux-app.schema.json"));

/// Returns the cmux-app v2 manifest JSON Schema text (zstd-inflated on demand when
/// `feature = "schema"` is enabled; borrowed directly in standalone `app-manifest-schema` builds).
pub fn manifest_schema() -> std::borrow::Cow<'static, str> {
    #[cfg(feature = "schema")]
    {
        std::borrow::Cow::Owned(MANIFEST_SCHEMA_PACKED.inflate())
    }
    #[cfg(not(feature = "schema"))]
    {
        std::borrow::Cow::Borrowed(include_str!(
            "../../../cmux-app-host/schema/v2/cmux-app.schema.json"
        ))
    }
}

#[cfg(feature = "schema")]
fn app_id_regex() -> Option<&'static regex::Regex> {
    static REGEX: OnceLock<Option<regex::Regex>> = OnceLock::new();
    REGEX
        .get_or_init(|| {
            let schema: Value = serde_json::from_str(&manifest_schema()).ok()?;
            regex::Regex::new(schema.pointer("/properties/id/pattern")?.as_str()?).ok()
        })
        .as_ref()
}

/// The manifest's app id pattern; `None` only in a broken build.
#[cfg(feature = "schema")]
pub fn app_id_pattern() -> Option<&'static str> {
    app_id_regex().map(regex::Regex::as_str)
}

/// Whether `id` is an id an app manifest may have. False when the pattern
/// could not be read (fail closed).
#[cfg(feature = "schema")]
pub fn is_valid_app_id(id: &str) -> bool {
    app_id_regex().is_some_and(|regex| regex.is_match(id))
}

#[cfg(all(test, feature = "schema"))]
#[path = "app_id_tests.rs"]
mod tests;
