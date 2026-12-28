use cmux_embed::{PackedStr, minified_json_str, packed_str};

static RELATIVE: PackedStr = packed_str!(include_str!("fixtures/catalog.json"));
static MANIFEST: PackedStr =
    packed_str!(include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/catalog.json")));
static CONCAT_PACKED: PackedStr = packed_str!(include_str!(concat!("fixtures/", "catalog.json")));
static EMPTY: PackedStr = packed_str!(include_str!("fixtures/empty.txt"));

const MINIFIED_RELATIVE: &str = minified_json_str!(include_str!("fixtures/catalog.json"));
const MINIFIED_MANIFEST: &str = minified_json_str!(include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/tests/fixtures/catalog.json"
)));

macro_rules! embed_via_macro_rules {
    ($name:literal) => {
        packed_str!(include_str!(concat!("fixtures/", $name, ".json")))
    };
}
static MACRO_RULES_PACKED: PackedStr = embed_via_macro_rules!("catalog");

const PLAIN: &str = include_str!("fixtures/catalog.json");

#[test]
fn inflates_to_the_file() {
    assert_eq!(RELATIVE.inflate(), PLAIN);
    assert_eq!(RELATIVE.len(), PLAIN.len());
    assert_eq!(CONCAT_PACKED.inflate(), PLAIN);
    assert_eq!(MACRO_RULES_PACKED.inflate(), PLAIN);
}

#[test]
fn get_is_the_file_and_inflates_once() {
    let first = MANIFEST.get();
    assert_eq!(first, PLAIN);
    assert!(std::ptr::eq(first, MANIFEST.get()));
    assert_eq!(MANIFEST.inflate(), PLAIN);
}

#[test]
fn compiled_in_smaller_than_the_text() {
    assert!(
        RELATIVE.packed_len() * 4 < RELATIVE.len(),
        "{} of {}",
        RELATIVE.packed_len(),
        RELATIVE.len()
    );
}

#[test]
fn minified_json_strips_indentation_and_preserves_content() {
    assert_eq!(MINIFIED_RELATIVE, MINIFIED_MANIFEST);
    assert!(MINIFIED_RELATIVE.len() < PLAIN.len());
    assert!(!MINIFIED_RELATIVE.contains('\n'));
    assert!(MINIFIED_RELATIVE.contains("Operation number 0 reads a thing — ünïcode"));
    assert!(MINIFIED_RELATIVE.starts_with("{\"version\":2,\"operations\":{"));
}

#[test]
fn empty_file() {
    assert!(EMPTY.is_empty());
    assert_eq!(EMPTY.get(), "");
    assert_eq!(EMPTY.inflate(), "");
}
