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

#[test]
fn direct_xz_requests_are_refused() -> Result<(), Box<dyn std::error::Error>> {
    let root = packed_tree("xz-refuse");
    std::fs::write(root.join("__shared/chunk-xz.js.xz"), b"not-served-directly")?;
    assert!(page_file(&root, "/pages/__shared/chunk-xz.js.xz").is_none());
    if let Some(parent) = root.parent() {
        let _ = std::fs::remove_dir_all(parent);
    }
    Ok(())
}

#[cfg(target_os = "macos")]
#[test]
fn xz_siblings_and_archived_shared_chunks_are_served_decompressed()
-> Result<(), Box<dyn std::error::Error>> {
    let root = packed_tree("xz-archive");
    let css_xz: &[u8] = &[
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x37, 0x27, 0x97, 0xd6, 0x01, 0x00, 0x11, 0x2e, 0x70, 0x61,
        0x6e, 0x65, 0x7b, 0x63, 0x6f, 0x6c, 0x6f, 0x72, 0x3a, 0x67, 0x72, 0x65, 0x65, 0x6e, 0x7d,
        0x00, 0x00, 0x00, 0xaf, 0xef, 0x16, 0x89, 0x52, 0x0a, 0xd0, 0x0c, 0x00, 0x01, 0x2a, 0x12,
        0x4b, 0x08, 0x54, 0xbc, 0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59,
        0x5a,
    ];
    let js_xz: &[u8] = &[
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x37, 0x27, 0x97, 0xd6, 0x01, 0x00, 0x21, 0x65, 0x78, 0x70,
        0x6f, 0x72, 0x74, 0x20, 0x63, 0x6f, 0x6e, 0x73, 0x74, 0x20, 0x66, 0x72, 0x6f, 0x6d, 0x41,
        0x72, 0x63, 0x68, 0x69, 0x76, 0x65, 0x58, 0x7a, 0x20, 0x3d, 0x20, 0x74, 0x72, 0x75, 0x65,
        0x3b, 0x00, 0x00, 0x00, 0x99, 0x65, 0xe2, 0x57, 0x46, 0x36, 0x58, 0x36, 0x00, 0x01, 0x3a,
        0x22, 0xb6, 0x2a, 0x4f, 0xd0, 0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04,
        0x59, 0x5a,
    ];
    std::fs::write(root.join("__shared/sibling.css.xz"), css_xz)?;
    let archive = make_archive(&[
        ("chunk-xz.js.xz", js_xz),
        ("corrupt-xz.js.xz", &[0xfd, 0x37, 0x7a, 0x58, 0xff]),
    ]);
    std::fs::write(root.join("__shared/chunks.pack"), archive)?;

    let (css_file, css_body) =
        page_file(&root, "/pages/__shared/sibling.css").ok_or("missing sibling.css")?;
    assert_eq!(css_body, b".pane{color:green}");
    assert_eq!(content_type(&css_file), "text/css; charset=utf-8");

    let (js_file, js_body) =
        page_file(&root, "/pages/__shared/chunk-xz.js?v=1").ok_or("missing chunk-xz.js")?;
    assert_eq!(js_body, b"export const fromArchiveXz = true;");
    assert_eq!(content_type(&js_file), "text/javascript; charset=utf-8");

    assert!(page_file(&root, "/pages/__shared/corrupt-xz.js").is_none());
    assert!(page_file(&root, "/pages/__shared/sibling.css.xz").is_none());
    if let Some(parent) = root.parent() {
        let _ = std::fs::remove_dir_all(parent);
    }
    Ok(())
}

#[test]
fn trailing_slash_serves_deflated_index_html() -> Result<(), Box<dyn std::error::Error>> {
    let root = packed_tree("deflated-index");
    let page_dir = root.join("changelog");
    std::fs::create_dir_all(&page_dir)?;
    let html = b"<!doctype html><html><body>changelog</body></html>";
    std::fs::write(page_dir.join("index.html.deflate"), deflate_raw(html)?)?;

    let (slash_file, slash_body) =
        page_file(&root, "/pages/changelog/").ok_or("missing /pages/changelog/")?;
    assert_eq!(slash_body, html);
    assert_eq!(content_type(&slash_file), "text/html; charset=utf-8");

    let (explicit_file, explicit_body) = page_file(&root, "/pages/changelog/index.html")
        .ok_or("missing /pages/changelog/index.html")?;
    assert_eq!(explicit_body, html);
    assert_eq!(content_type(&explicit_file), "text/html; charset=utf-8");

    assert!(page_file(&root, "/pages/changelog/index.html.deflate").is_none());
    if let Some(parent) = root.parent() {
        let _ = std::fs::remove_dir_all(parent);
    }
    Ok(())
}

#[test]
fn solid_v2_archive_serves_standalone_and_solid_entries() -> Result<(), Box<dyn std::error::Error>>
{
    let root = packed_tree("v2-archive");
    let hot = deflate_raw(b"export const hot = 1;\n")?;
    let solid_xz: &[u8] = &[
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21,
        0x01, 0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x2b, 0x65, 0x78, 0x70,
        0x6f, 0x72, 0x74, 0x20, 0x63, 0x6f, 0x6e, 0x73, 0x74, 0x20, 0x73, 0x6f, 0x6c, 0x69, 0x64,
        0x41, 0x20, 0x3d, 0x20, 0x31, 0x3b, 0x0a, 0x2e, 0x73, 0x6f, 0x6c, 0x69, 0x64, 0x7b, 0x63,
        0x6f, 0x6c, 0x6f, 0x72, 0x3a, 0x62, 0x6c, 0x75, 0x65, 0x7d, 0x0a, 0x00, 0xdb, 0x62, 0x34,
        0x48, 0xfc, 0xc4, 0x64, 0xc6, 0x00, 0x01, 0x44, 0x2c, 0xc9, 0x53, 0x4b, 0x86, 0x1f, 0xb6,
        0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
    ];
    let names = [
        ("bad-range.js", false, 0u32, 10u32, 999u32, &[][..]),
        ("corrupt-blk.js", false, 1u32, 0u32, 4u32, &[][..]),
        ("hot.js", true, u32::MAX, 0u32, hot.len() as u32, &hot[..]),
        ("solid-a.js", false, 0u32, 0u32, 25u32, &[][..]),
        ("solid-b.css", false, 0u32, 25u32, 19u32, &[][..]),
        ("solo-xz.js", true, u32::MAX - 1, 0u32, solid_xz.len() as u32, solid_xz),
    ];
    let blocks: [&[u8]; 2] = [solid_xz, &[0xfd, 0x37, 0x7a, 0x58, 0xff]];
    let mut archive = Vec::from(*b"CMUXPK02");
    archive.extend_from_slice(&(names.len() as u32).to_le_bytes());
    archive.extend_from_slice(&(blocks.len() as u32).to_le_bytes());
    let mut cursor = 16usize + names.len() * 20 + blocks.len() * 8;
    let mut name_offs = Vec::new();
    for &(name, ..) in &names {
        name_offs.push(cursor as u32);
        cursor += name.len();
    }
    let mut block_offs = Vec::new();
    for &comp in &blocks {
        block_offs.push(cursor as u32);
        cursor += comp.len();
    }
    let mut standalone_offs = Vec::new();
    for &(_, is_standalone, _, _, _, payload) in &names {
        if is_standalone {
            standalone_offs.push(cursor as u32);
            cursor += payload.len();
        } else {
            standalone_offs.push(0);
        }
    }
    for (idx, &(name, is_standalone, bidx, off, len, _)) in names.iter().enumerate() {
        archive.extend_from_slice(&name_offs[idx].to_le_bytes());
        archive.extend_from_slice(&(name.len() as u32).to_le_bytes());
        archive.extend_from_slice(&bidx.to_le_bytes());
        archive.extend_from_slice(
            &(if is_standalone { standalone_offs[idx] } else { off }).to_le_bytes(),
        );
        archive.extend_from_slice(&len.to_le_bytes());
    }
    for (idx, &comp) in blocks.iter().enumerate() {
        archive.extend_from_slice(&block_offs[idx].to_le_bytes());
        archive.extend_from_slice(&(comp.len() as u32).to_le_bytes());
    }
    for &(name, ..) in &names {
        archive.extend_from_slice(name.as_bytes());
    }
    for &comp in &blocks {
        archive.extend_from_slice(comp);
    }
    for &(_, is_standalone, _, _, _, payload) in &names {
        if is_standalone {
            archive.extend_from_slice(payload);
        }
    }
    std::fs::write(root.join("__shared/chunks.pack"), archive)?;

    let (hot_file, hot_body) =
        page_file(&root, "/pages/__shared/hot.js").ok_or("missing hot.js")?;
    assert_eq!(hot_body, b"export const hot = 1;\n");
    assert_eq!(content_type(&hot_file), "text/javascript; charset=utf-8");

    #[cfg(target_os = "macos")]
    {
        let (a_file, a_body) =
            page_file(&root, "/pages/__shared/solid-a.js").ok_or("missing solid-a.js")?;
        assert_eq!(a_body, b"export const solidA = 1;\n");
        assert_eq!(content_type(&a_file), "text/javascript; charset=utf-8");

        let (b_file, b_body) =
            page_file(&root, "/pages/__shared/solid-b.css").ok_or("missing solid-b.css")?;
        assert_eq!(b_body, b".solid{color:blue}\n");
        assert_eq!(content_type(&b_file), "text/css; charset=utf-8");

        let (xz_file, xz_body) =
            page_file(&root, "/pages/__shared/solo-xz.js").ok_or("missing solo-xz.js")?;
        assert_eq!(xz_body, b"export const solidA = 1;\n.solid{color:blue}\n");
        assert_eq!(content_type(&xz_file), "text/javascript; charset=utf-8");
    }

    assert!(page_file(&root, "/pages/__shared/bad-range.js").is_none());
    assert!(page_file(&root, "/pages/__shared/corrupt-blk.js").is_none());
    assert!(page_file(&root, "/pages/__shared/missing.js").is_none());
    if let Some(parent) = root.parent() {
        let _ = std::fs::remove_dir_all(parent);
    }
    Ok(())
}

#[test]
fn large_archive_spanning_past_64k_prefix_serves_first_middle_and_last_entries()
-> Result<(), Box<dyn std::error::Error>> {
    let root = packed_tree("large-archive");
    let mut payloads: Vec<(String, Vec<u8>, Vec<u8>)> = Vec::new();
    for i in 0..320usize {
        let name = format!("chunk-{i:04}-asset-bundle.js");
        let mut raw = Vec::with_capacity(320);
        let mut s = (i as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15).wrapping_add(1);
        for _ in 0..320 {
            s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            raw.push(b'a' + ((s >> 59) as u8 % 26));
        }
        let comp = deflate_raw(&raw)?;
        payloads.push((name, raw, comp));
    }
    let refs: Vec<(&str, &[u8])> =
        payloads.iter().map(|(n, _, c)| (n.as_str(), c.as_slice())).collect();
    let archive = make_archive(&refs);
    assert!(archive.len() > ARCHIVE_PREFIX_BYTES, "archive must exceed 64 KiB prefix");
    std::fs::write(root.join("__shared/chunks.pack"), &archive)?;

    for idx in [0usize, 1, 159, 160, 318, 319] {
        let (name, expected, _) = &payloads[idx];
        let target = format!("/pages/__shared/{name}");
        let (file, body) = page_file(&root, &target).ok_or("missing archived entry")?;
        assert_eq!(body, *expected, "mismatch for {name}");
        assert_eq!(file.file_name().and_then(|s| s.to_str()), Some(name.as_str()));
    }
    assert!(page_file(&root, "/pages/__shared/chunk-9999-missing.js").is_none());
    let _ = std::fs::remove_dir_all(root.parent().unwrap());
    Ok(())
}

#[test]
fn inflate_enforces_exact_limit_and_rejects_oversized_payloads()
-> Result<(), Box<dyn std::error::Error>> {
    // Small multi-chunk boundary around INFLATE_SCRATCH_BYTES (64 KiB).
    for limit in [0usize, 1, 64 * 1024, 100_000] {
        let exact_raw = vec![b'x'; limit];
        let exact_comp = deflate_raw(&exact_raw)?;
        assert_eq!(inflate_bounded(&exact_comp, limit), Some(exact_raw), "exact limit={limit}");

        let over_raw = vec![b'x'; limit + 1];
        let over_comp = deflate_raw(&over_raw)?;
        assert!(inflate_bounded(&over_comp, limit).is_none(), "over limit={limit}");
    }

    // Real PAGE_FILE_MAX_BYTES (32 MiB) exact boundary and 32 MiB + 1 deflate bomb.
    let max_bytes = usize::try_from(PAGE_FILE_MAX_BYTES)?;
    let exact_max = deflate_raw(&vec![0u8; max_bytes])?;
    let inflated = inflate(&exact_max).ok_or("exact PAGE_FILE_MAX_BYTES must succeed")?;
    assert_eq!(inflated.len(), max_bytes);

    let bomb = deflate_raw(&vec![0u8; max_bytes + 1])?;
    assert!(inflate(&bomb).is_none(), "inflate must reject payloads above PAGE_FILE_MAX_BYTES");
    Ok(())
}
