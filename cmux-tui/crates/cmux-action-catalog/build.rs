//! Turns `strings.json` (table, then key, then language) into a sorted static table, so a
//! lookup at launch parses nothing: one text blob and an offsets table, with no pointers to
//! relocate at load.

use std::fmt::Write as _;

const LOCALES: &[&str] = &[
    "en", "ja", "ar", "bs", "da", "de", "es", "fr", "it", "km", "ko", "nb", "pl", "pt-BR", "ru",
    "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant",
];

fn main() {
    println!("cargo:rerun-if-changed=strings.json");
    let source = std::fs::read_to_string("strings.json").expect("strings.json");
    let root: serde_json::Value = serde_json::from_str(&source).expect("strings.json is JSON");
    let declared: Vec<&str> =
        root["locales"].as_array().expect("locales").iter().filter_map(|v| v.as_str()).collect();
    assert_eq!(declared, LOCALES, "strings.json's locales must be build.rs's LOCALES, in order");
    let mut rows = Vec::new();
    for (table, keys) in root["strings"].as_object().expect("strings") {
        for (key, values) in keys.as_object().expect("a table") {
            let row: Vec<String> =
                LOCALES.iter().map(|l| values[*l].as_str().unwrap_or("").to_owned()).collect();
            rows.push((table.clone(), key.clone(), row));
        }
    }
    rows.sort_by(|a, b| (&a.0, &a.1).cmp(&(&b.0, &b.1)));
    // No pointers: a `&[(&str, &str, [&str; 21])]` is 23 pointer+length pairs per row, and every
    // pointer is a rebase dyld applies at load (about 52,000 of the app FFI's 150,000 before this).
    // The text is one blob; OFFSETS holds, per row, the start of the table name, the key and
    // each language's value, then the next string's start closes the last (so a row is
    // `LOCALES.len() + 2` offsets and each string ends where the next begins).
    let mut blob = String::new();
    let mut offsets: Vec<u32> = Vec::new();
    for (table, key, row) in &rows {
        for text in [table, key].into_iter().chain(row.iter()) {
            offsets.push(u32::try_from(blob.len()).expect("blob under 4 GiB"));
            blob.push_str(text);
        }
    }
    offsets.push(u32::try_from(blob.len()).expect("blob under 4 GiB"));
    let dir = std::path::PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    std::fs::write(dir.join("strings_blob.txt"), blob).expect("write strings_blob.txt");
    let mut out = String::new();
    let _ = writeln!(out, "pub const STRING_ROWS: usize = {};", rows.len());
    let _ = writeln!(out, "pub static OFFSETS: [u32; {}] = [", offsets.len());
    for chunk in offsets.chunks(16) {
        let line: Vec<String> = chunk.iter().map(u32::to_string).collect();
        let _ = writeln!(out, "    {},", line.join(", "));
    }
    out.push_str("];\n");
    std::fs::write(dir.join("strings.rs"), out).expect("write strings.rs");
}
