use super::*;

fn packed_tree(name: &str) -> PathBuf {
    let stamp =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
    let root = std::env::temp_dir()
        .join(format!("cmux-page-files-{name}-{}-{stamp}", std::process::id()))
        .join("pages");
    std::fs::create_dir_all(root.join("__shared")).unwrap();
    std::fs::write(root.join("__shared/kept.js"), "export const kept = 1;").unwrap();
    let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::best());
    encoder.write_all(b"export const settings = 'packed';").unwrap();
    std::fs::write(root.join("__shared/page-settings.js.deflate"), encoder.finish().unwrap())
        .unwrap();
    root
}

#[test]
fn a_packed_page_script_is_served_inflated_as_javascript() {
    let root = packed_tree("served");
    let (file, body) = page_file(&root, "/pages/__shared/page-settings.js?v=1").unwrap();
    assert_eq!(body, b"export const settings = 'packed';");
    assert_eq!(file.file_name().unwrap(), "page-settings.js");
    assert_eq!(content_type(&file), "text/javascript; charset=utf-8");
    // An unpacked file is read as it is.
    let (_, kept) = page_file(&root, "/pages/__shared/kept.js").unwrap();
    assert_eq!(kept, b"export const kept = 1;");
    // The packed copy itself and missing files are not served.
    assert!(page_file(&root, "/pages/__shared/page-settings.js.deflate").is_none());
    assert!(page_file(&root, "/pages/__shared/missing.js").is_none());
    let _ = std::fs::remove_dir_all(root.parent().unwrap());
}

#[test]
fn a_packed_file_that_does_not_inflate_is_not_served() {
    let root = packed_tree("corrupt");
    std::fs::write(root.join("__shared/broken.js.deflate"), [0xff, 0xff, 0xff, 0xff]).unwrap();
    assert!(page_file(&root, "/pages/__shared/broken.js").is_none());
    let _ = std::fs::remove_dir_all(root.parent().unwrap());
}

fn make_archive(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut sorted: Vec<(&[u8], &[u8])> = entries.iter().map(|(k, v)| (k.as_bytes(), *v)).collect();
    sorted.sort_by_key(|(k, _)| *k);
    let table_end = 12 + sorted.len() * 16;
    let names_total: usize = sorted.iter().map(|(k, _)| k.len()).sum();
    let mut out = Vec::new();
    out.extend_from_slice(b"CMUXPK01");
    out.extend_from_slice(&(sorted.len() as u32).to_le_bytes());
    let mut name_cursor = table_end;
    let mut data_cursor = table_end + names_total;
    for (name, payload) in &sorted {
        out.extend_from_slice(&(name_cursor as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data_cursor as u32).to_le_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        name_cursor += name.len();
        data_cursor += payload.len();
    }
    for (name, _) in &sorted {
        out.extend_from_slice(name);
    }
    for (_, payload) in &sorted {
        out.extend_from_slice(payload);
    }
    out
}

fn deflate_raw(bytes: &[u8]) -> std::io::Result<Vec<u8>> {
    let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::best());
    encoder.write_all(bytes)?;
    encoder.finish()
}

#[test]
fn archived_shared_chunks_are_served_inflated_and_archive_itself_is_refused()
-> Result<(), Box<dyn std::error::Error>> {
    let root = packed_tree("archive");
    let js = deflate_raw(b"export const chunk = 'from-archive';")?;
    let css = deflate_raw(b".card{color:red}")?;
    let stale = deflate_raw(b"stale")?;
    let archive = make_archive(&[
        ("chunk-aaa.js", &js),
        ("page-settings.css", &css),
        ("page-settings.js", &stale),
        ("kept.js", &stale),
        ("corrupt.js", &[0xff, 0xff, 0xff, 0xff]),
    ]);
    std::fs::write(root.join("__shared/chunks.pack"), archive)?;

    let (js_file, js_body) =
        page_file(&root, "/pages/__shared/chunk-aaa.js?v=2").ok_or("missing chunk-aaa.js")?;
    assert_eq!(js_body, b"export const chunk = 'from-archive';");
    assert_eq!(content_type(&js_file), "text/javascript; charset=utf-8");

    let (css_file, css_body) =
        page_file(&root, "/pages/__shared/page-settings.css").ok_or("missing page-settings.css")?;
    assert_eq!(css_body, b".card{color:red}");
    assert_eq!(content_type(&css_file), "text/css; charset=utf-8");

    // Precedence: raw file and sibling .deflate win over chunks.pack.
    let (_, kept) = page_file(&root, "/pages/__shared/kept.js").ok_or("missing kept.js")?;
    assert_eq!(kept, b"export const kept = 1;");
    let (_, from_deflate) =
        page_file(&root, "/pages/__shared/page-settings.js").ok_or("missing page-settings.js")?;
    assert_eq!(from_deflate, b"export const settings = 'packed';");

    // Direct requests for chunks.pack, missing entries, and corrupt payloads are refused.
    assert!(page_file(&root, "/pages/__shared/chunks.pack").is_none());
    assert!(page_file(&root, "/pages/__shared/missing.js").is_none());
    assert!(page_file(&root, "/pages/__shared/corrupt.js").is_none());
    if let Some(parent) = root.parent() {
        let _ = std::fs::remove_dir_all(parent);
    }
    Ok(())
}

#[test]
fn corrupt_chunks_pack_header_is_rejected_cleanly() -> Result<(), Box<dyn std::error::Error>> {
    let root = packed_tree("bad-archive");
    std::fs::write(root.join("__shared/chunks.pack"), b"BADMAGIC1234")?;
    assert!(page_file(&root, "/pages/__shared/chunk-aaa.js").is_none());
    if let Some(parent) = root.parent() {
        let _ = std::fs::remove_dir_all(parent);
    }
    Ok(())
}
