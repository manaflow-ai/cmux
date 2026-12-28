use cmux_embed::{PackedStr, minified_json_str, packed_str, packed_struct};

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

#[derive(Debug, PartialEq, Eq)]
struct NestedPacked {
    flag: bool,
    raw: &'static str,
    cjk: &'static str,
}

#[derive(Debug, PartialEq, Eq)]
struct SamplePacked {
    plain: &'static str,
    escaped: &'static str,
    continued: &'static str,
    joined: &'static str,
    embedded: &'static str,
    nested: NestedPacked,
}

#[test]
fn packed_struct_round_trips_literals_escapes_raw_concat_and_include() {
    let built: SamplePacked = packed_struct!(SamplePacked {
        plain: "hello world",
        escaped: "line1\n\t\"quoted\"\\path\0\x41\u{1F600}",
        continued: "first \
                    second",
        joined: concat!("part-", "one-", "two"),
        embedded: include_str!("fixtures/catalog.json"),
        nested: NestedPacked {
            flag: true,
            raw: r#"raw "quotes" \n untouched"#,
            cjk: "日本語メッセージ {value}",
        },
    });
    assert_eq!(built.plain, "hello world");
    assert_eq!(built.escaped, "line1\n\t\"quoted\"\\path\0A\u{1F600}");
    assert_eq!(built.continued, "first second");
    assert_eq!(built.joined, "part-one-two");
    assert_eq!(built.embedded, PLAIN);
    assert!(built.nested.flag);
    assert_eq!(built.nested.raw, r#"raw "quotes" \n untouched"#);
    assert_eq!(built.nested.cjk, "日本語メッセージ {value}");
}

static PACKED_FILES_SAMPLE: cmux_embed::PackedFiles = cmux_embed::packed_files!([
    ("cargo", include_str!("../Cargo.toml")),
    ("lib", include_str!("../src/lib.rs")),
    ("cargo-dup", include_str!("../Cargo.toml")),
]);

#[test]
fn packed_files_round_trip_order_dedup_and_compression() {
    let cargo = include_str!("../Cargo.toml");
    let lib = include_str!("../src/lib.rs");
    assert_eq!(PACKED_FILES_SAMPLE.len(), 3);
    assert!(!PACKED_FILES_SAMPLE.is_empty());
    assert_eq!(PACKED_FILES_SAMPLE.keys().collect::<Vec<_>>(), vec!["cargo", "lib", "cargo-dup"]);
    // Duplicate path must be deduplicated in the solid stream.
    assert_eq!(PACKED_FILES_SAMPLE.raw_len(), cargo.len() + lib.len());
    assert!(PACKED_FILES_SAMPLE.packed_len() < PACKED_FILES_SAMPLE.raw_len());
    assert_eq!(PACKED_FILES_SAMPLE.get("cargo"), Some(cargo));
    assert_eq!(PACKED_FILES_SAMPLE.get("lib"), Some(lib));
    assert_eq!(PACKED_FILES_SAMPLE.get("cargo-dup"), Some(cargo));
    assert_eq!(PACKED_FILES_SAMPLE.get("missing"), None);
    let blob = PACKED_FILES_SAMPLE.inflate_blob();
    assert_eq!(PACKED_FILES_SAMPLE.slice(&blob, "lib"), Some(lib));
    let all = PACKED_FILES_SAMPLE.inflate_all();
    assert_eq!(all.len(), 3);
    assert_eq!(all[0], ("cargo", cargo.to_owned()));
    assert_eq!(all[1], ("lib", lib.to_owned()));
    assert_eq!(all[2], ("cargo-dup", cargo.to_owned()));
    let iter_items: Vec<_> = PACKED_FILES_SAMPLE.iter().collect();
    assert_eq!(iter_items, vec![("cargo", cargo), ("lib", lib), ("cargo-dup", cargo)]);
}
