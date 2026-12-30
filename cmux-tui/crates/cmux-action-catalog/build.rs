//! Packs `strings.json` (table, then key, then language) into zstd-19 compressed
//! binary tables in `OUT_DIR`: one sorted `(table, key)` index blob and one
//! NUL-delimited value blob per locale. At launch English (`index == 0`) uses
//! `Text::en` directly without inflating anything, and non-English locales
//! inflate only their single requested language once (~15 KiB -> ~65 KiB) with
//! zero JSON parsing and zero static `&str` relocation entries.

use std::error::Error;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

const LOCALES: &[&str] = &[
    "en", "ja", "ar", "bs", "da", "de", "es", "fr", "it", "km", "ko", "nb", "pl", "pt-BR", "ru",
    "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant",
];

const ZSTD_LEVEL: i32 = 19;

fn write_if_changed(path: &Path, content: &[u8]) -> Result<(), Box<dyn Error>> {
    if std::fs::read(path).ok().as_deref() == Some(content) {
        return Ok(());
    }
    std::fs::write(path, content)?;
    Ok(())
}

fn pack_zstd(raw: &[u8], label: &str) -> Result<Vec<u8>, Box<dyn Error>> {
    let packed = zstd::bulk::compress(raw, ZSTD_LEVEL)?;
    let roundtrip = zstd::bulk::decompress(&packed, raw.len())?;
    if roundtrip != raw {
        return Err(format!("zstd round-trip mismatch for {label}").into());
    }
    Ok(packed)
}

fn main() -> Result<(), Box<dyn Error>> {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=strings.json");
    let source = std::fs::read_to_string("strings.json")?;
    let root: serde_json::Value = serde_json::from_str(&source)?;
    let declared: Vec<&str> = root["locales"]
        .as_array()
        .ok_or("strings.json missing locales array")?
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    if declared != LOCALES {
        return Err("strings.json's locales must match build.rs's LOCALES in order".into());
    }

    let strings_obj = root["strings"].as_object().ok_or("strings.json missing strings object")?;
    let mut rows: Vec<(String, String, Vec<String>)> = Vec::new();
    for (table, keys) in strings_obj {
        if table.contains('\0') {
            return Err(format!("table name contains NUL: {table:?}").into());
        }
        let keys_obj = keys.as_object().ok_or("strings.json table is not an object")?;
        for (key, values) in keys_obj {
            if key.contains('\0') {
                return Err(format!("string key contains NUL: {table}/{key:?}").into());
            }
            let mut row = Vec::with_capacity(LOCALES.len());
            for locale in LOCALES {
                let text = values[*locale].as_str().unwrap_or("");
                if text.contains('\0') {
                    return Err(format!("translation contains NUL: {table}/{key}/{locale}").into());
                }
                row.push(text.to_owned());
            }
            rows.push((table.clone(), key.clone(), row));
        }
    }
    rows.sort_by(|a, b| (&a.0, &a.1).cmp(&(&b.0, &b.1)));

    let out_dir = PathBuf::from(std::env::var("OUT_DIR")?);

    // Pack sorted (table, key) pairs as NUL-delimited UTF-8: table_0\0key_0\0table_1\0key_1...
    let mut keys_raw = String::new();
    for (idx, (table, key, _)) in rows.iter().enumerate() {
        if idx > 0 {
            keys_raw.push('\0');
        }
        keys_raw.push_str(table);
        keys_raw.push('\0');
        keys_raw.push_str(key);
    }
    let keys_packed = pack_zstd(keys_raw.as_bytes(), "keys")?;
    write_if_changed(&out_dir.join("keys.zst"), &keys_packed)?;

    let mut generated = String::new();
    let _ = writeln!(generated, "const ROW_COUNT: usize = {};", rows.len());
    let _ = writeln!(
        generated,
        "const KEYS_ZST: (&[u8], usize) = (include_bytes!(concat!(env!(\"OUT_DIR\"), \"/keys.zst\")), {});",
        keys_raw.len()
    );
    let _ = writeln!(generated, "const LOCALE_ZST: [(&[u8], usize); {}] = [", LOCALES.len());

    for (loc_idx, locale) in LOCALES.iter().enumerate() {
        let mut loc_raw = String::new();
        for (row_idx, (_, _, vals)) in rows.iter().enumerate() {
            if row_idx > 0 {
                loc_raw.push('\0');
            }
            loc_raw.push_str(&vals[loc_idx]);
        }
        let loc_packed = pack_zstd(loc_raw.as_bytes(), locale)?;
        let filename = format!("locale_{loc_idx}.zst");
        write_if_changed(&out_dir.join(&filename), &loc_packed)?;
        let _ = writeln!(
            generated,
            "    (include_bytes!(concat!(env!(\"OUT_DIR\"), \"/{filename}\")), {}),",
            loc_raw.len()
        );
    }
    generated.push_str("];\n");

    write_if_changed(&out_dir.join("strings.rs"), generated.as_bytes())?;
    Ok(())
}
