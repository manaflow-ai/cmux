use super::*;

#[test]
fn app_assets_paths_are_only_production_outputs() {
    for path in [
        "/app/",
        "/app/index.html",
        "/app/pane.js",
        "/app/pane.css",
        "/app/pane-copy.css",
        "/app/chunks/chunk-AB12.js",
        "/app/chunks/c/chunk-AB12.js",
        "/app/locales/zh-Hant.js",
        "/app/highlight-worker.js",
        "/app/image-worker.js",
        "/app/chat-snapshot.js",
        "/app/nt-boot.js",
        "/app/__snapshot/chat.js",
    ] {
        assert!(asset(path).is_some(), "{path}");
    }
    for path in [
        "/app",
        "/app/../config.json",
        "/app/%2e%2e/config.json",
        "/app/chunks/../../secret.js",
        "/app/chunks/%2e%2e.js",
        "/app/chunks/..\\secret.js",
        "/app/chunks/.hidden.js",
        "/app/pane.js.map",
        "/app/config.json",
        "/app/locales/",
        "/app//pane.js",
        "/app/chunks/a/b.js",
        "/app/chunks/c/a/b.js",
        "/app/chunks/c/chunk-AB12.css",
        "/app/chunks/c/.hidden.js",
        "/app/chunks/c/",
        "/app/locales/c/zh.js",
    ] {
        assert!(asset(path).is_none(), "{path}");
    }
}

#[tokio::test]
async fn app_assets_preserve_bytes_and_only_change_browser_csp() {
    let dir = tempfile::tempdir().unwrap();
    let original = b"<meta content=\"script-src 'self'; connect-src 'none'\">";
    tokio::fs::write(dir.path().join("index.html"), original).await.unwrap();
    let (status, body, kind) = read(dir.path(), "index.html", "text/html").await;
    assert_eq!(status, "200 OK");
    assert_eq!(kind, "text/html");
    assert_eq!(body, b"<meta content=\"script-src 'self'; connect-src 'self'\">");
    assert_eq!(tokio::fs::read(dir.path().join("index.html")).await.unwrap(), original);
    let bytes = [0, 255, 128, 42];
    tokio::fs::write(dir.path().join("pane.js"), bytes).await.unwrap();
    assert_eq!(read(dir.path(), "pane.js", "text/javascript").await.1, bytes);
    assert_eq!(read(dir.path(), "missing.js", "text/javascript").await.0, "404 Not Found");
}

#[cfg(unix)]
#[tokio::test]
async fn app_assets_symlinks_cannot_escape_the_resource_root() {
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let secret = outside.path().join("secret.js");
    tokio::fs::write(&secret, "private").await.unwrap();
    std::os::unix::fs::symlink(secret, dir.path().join("pane.js")).unwrap();
    assert_eq!(read(dir.path(), "pane.js", "text/javascript").await.0, "404 Not Found");
}

#[test]
fn app_assets_use_only_explicit_or_adjacent_resources() {
    let exe = Path::new("/Applications/cmux.app/Contents/Resources/bin/acpmux");
    let candidates = roots(exe, None);
    assert!(candidates.contains(&PathBuf::from(
        "/Applications/cmux.app/Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane"
    )));
    assert_eq!(roots(exe, Some("/packaged/pane".into())), vec![PathBuf::from("/packaged/pane")]);
}

#[tokio::test]
async fn a_patched_file_wins_and_anything_else_falls_back() {
    let home = tempfile::tempdir().unwrap();
    // No patch root at all: nothing patched, the caller serves the shipped copy.
    if let Some(root) = patch_web_root(home.path()) {
        assert!(patched_file(&root, "pane.js", "text/javascript").await.is_none());
        // A partial root: only the files a bundle wrote are served from it.
        tokio::fs::create_dir_all(root.join("chunks")).await.unwrap();
        tokio::fs::write(root.join("pane.js"), b"patched").await.unwrap();
        let (status, body, kind) = patched_file(&root, "pane.js", "text/javascript").await.unwrap();
        assert_eq!((status, body.as_slice(), kind), ("200 OK", &b"patched"[..], "text/javascript"));
        assert!(patched_file(&root, "index.html", "text/html").await.is_none());
        assert!(patched_file(&root, "chunks/chunk-AB12.js", "text/javascript").await.is_none());
        // A directory where a file should be is no file: fall back.
        tokio::fs::create_dir_all(root.join("pane.css")).await.unwrap();
        assert!(patched_file(&root, "pane.css", "text/css").await.is_none());
        // The browser's index still gets its own connect-src from a patched copy.
        tokio::fs::write(root.join("index.html"), b"connect-src 'none'").await.unwrap();
        assert_eq!(
            patched_file(&root, "index.html", "text/html").await.unwrap().1,
            b"connect-src 'self'"
        );
    } else {
        assert_eq!(patch_web_root(home.path()), None);
    }
}

#[cfg(unix)]
#[tokio::test]
async fn a_patched_symlink_out_of_the_root_falls_back() {
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let secret = outside.path().join("secret.js");
    tokio::fs::write(&secret, "private").await.unwrap();
    std::os::unix::fs::symlink(secret, root.path().join("pane.js")).unwrap();
    assert!(patched_file(root.path(), "pane.js", "text/javascript").await.is_none());
}

#[test]
fn the_patch_root_is_self_updates_bundle_root() {
    let home = Path::new("/home/u/.acpmux");
    if let Some(root) = patch_web_root(home) {
        assert!(root.starts_with("/home/u/.acpmux/patches/"));
        assert!(root.ends_with("files/web"));
    }
}

/// The app build stores lazy chunks packed (pack-webviews-chunks.py): a chunk
/// missing from the folder is served from its `.deflate` copy, inflated.
#[tokio::test]
async fn app_assets_serve_a_packed_chunk_inflated() {
    use std::io::Write;
    let dir = tempfile::tempdir().unwrap();
    tokio::fs::create_dir(dir.path().join("chunks")).await.unwrap();
    let chunk = "export const katex = 1;\n".repeat(200);
    let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::best());
    encoder.write_all(chunk.as_bytes()).unwrap();
    let packed = encoder.finish().unwrap();
    tokio::fs::write(dir.path().join("chunks/katex-AB12.js.deflate"), &packed).await.unwrap();
    let (status, body, kind) = read(dir.path(), "chunks/katex-AB12.js", "text/javascript").await;
    assert_eq!((status, kind), ("200 OK", "text/javascript"));
    assert_eq!(body, chunk.as_bytes());
    // The plain file, when there, wins.
    tokio::fs::write(dir.path().join("chunks/katex-AB12.js"), "plain").await.unwrap();
    assert_eq!(read(dir.path(), "chunks/katex-AB12.js", "text/javascript").await.1, b"plain");
    // A copy that does not inflate is a 404, as a missing file is.
    tokio::fs::write(dir.path().join("chunks/broken.js.deflate"), [0xff, 0xff, 0xff, 0xff])
        .await
        .unwrap();
    assert_eq!(read(dir.path(), "chunks/broken.js", "text/javascript").await.0, "404 Not Found");
}

#[cfg(unix)]
#[tokio::test]
async fn app_assets_packed_links_cannot_escape_or_stand_for_another_file() {
    use std::io::Write;
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    tokio::fs::create_dir(dir.path().join("chunks")).await.unwrap();
    let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::best());
    encoder.write_all(b"private").unwrap();
    let packed = encoder.finish().unwrap();
    let secret = outside.path().join("secret.js.deflate");
    tokio::fs::write(&secret, &packed).await.unwrap();
    std::os::unix::fs::symlink(&secret, dir.path().join("chunks/escape.js.deflate")).unwrap();
    assert_eq!(read(dir.path(), "chunks/escape.js", "text/javascript").await.0, "404 Not Found");
    tokio::fs::write(dir.path().join("chunks/view.js.deflate"), &packed).await.unwrap();
    std::os::unix::fs::symlink("view.js.deflate", dir.path().join("chunks/other.js.deflate"))
        .unwrap();
    assert_eq!(read(dir.path(), "chunks/other.js", "text/javascript").await.0, "404 Not Found");
}

fn make_chunks_pack(entries: &[(&str, &[u8])]) -> Vec<u8> {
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

fn deflate_bytes(bytes: &[u8]) -> std::io::Result<Vec<u8>> {
    use std::io::Write;
    let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::best());
    encoder.write_all(bytes)?;
    encoder.finish()
}

#[tokio::test]
async fn app_assets_serve_chunks_from_indexed_archive_and_respect_precedence()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    tokio::fs::create_dir(dir.path().join("chunks")).await?;
    let js = deflate_bytes(b"export const fromArchive = true;")?;
    let css = deflate_bytes(b".pane{display:block}")?;
    let stale = deflate_bytes(b"stale")?;
    let fresh_deflate = deflate_bytes(b"export const fromDeflate = true;")?;

    let archive = make_chunks_pack(&[
        ("chunk-aaa.js", &js),
        ("chunk-aaa.css", &css),
        ("override.js", &stale),
        ("raw.js", &stale),
        ("corrupt.js", &[0xff, 0xff, 0xff, 0xff]),
    ]);
    tokio::fs::write(dir.path().join("chunks/chunks.pack"), archive).await?;
    tokio::fs::write(dir.path().join("chunks/override.js.deflate"), fresh_deflate).await?;
    tokio::fs::write(dir.path().join("chunks/raw.js"), b"export const fromRaw = true;").await?;

    let (status, body, kind) = read(dir.path(), "chunks/chunk-aaa.js", "text/javascript").await;
    assert_eq!((status, kind), ("200 OK", "text/javascript"));
    assert_eq!(body, b"export const fromArchive = true;");

    let (status, body, kind) = read(dir.path(), "chunks/chunk-aaa.css", "text/css").await;
    assert_eq!((status, kind), ("200 OK", "text/css"));
    assert_eq!(body, b".pane{display:block}");

    // Precedence: raw > sibling .deflate > chunks.pack.
    assert_eq!(
        read(dir.path(), "chunks/raw.js", "text/javascript").await.1,
        b"export const fromRaw = true;"
    );
    assert_eq!(
        read(dir.path(), "chunks/override.js", "text/javascript").await.1,
        b"export const fromDeflate = true;"
    );

    // Direct requests for chunks.pack, missing entries, and corrupt payloads fail.
    assert_eq!(read(dir.path(), "chunks/missing.js", "text/javascript").await.0, "404 Not Found");
    assert_eq!(read(dir.path(), "chunks/corrupt.js", "text/javascript").await.0, "404 Not Found");
    assert!(asset("/chunks/chunks.pack").is_none());
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn app_assets_rejects_symlinked_chunks_pack_escape() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let outside = tempfile::tempdir()?;
    tokio::fs::create_dir(dir.path().join("chunks")).await?;
    let secret = deflate_bytes(b"secret")?;
    let outside_pack = outside.path().join("chunks.pack");
    tokio::fs::write(&outside_pack, make_chunks_pack(&[("secret.js", &secret)])).await?;
    std::os::unix::fs::symlink(&outside_pack, dir.path().join("chunks/chunks.pack"))?;
    assert_eq!(read(dir.path(), "chunks/secret.js", "text/javascript").await.0, "404 Not Found");
    Ok(())
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn app_assets_serve_xz_siblings_and_archive_entries() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    tokio::fs::create_dir(dir.path().join("chunks")).await?;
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

    tokio::fs::write(dir.path().join("pane.css.xz"), css_xz).await?;
    let archive = make_chunks_pack(&[
        ("chunk-xz.js.xz", js_xz),
        ("corrupt-xz.js.xz", &[0xfd, 0x37, 0x7a, 0x58, 0xff]),
    ]);
    tokio::fs::write(dir.path().join("chunks/chunks.pack"), archive).await?;

    let (status, body, kind) = read(dir.path(), "pane.css", "text/css; charset=utf-8").await;
    assert_eq!((status, kind), ("200 OK", "text/css; charset=utf-8"));
    assert_eq!(body, b".pane{color:green}");

    let (status, body, kind) =
        read(dir.path(), "chunks/chunk-xz.js", "text/javascript; charset=utf-8").await;
    assert_eq!((status, kind), ("200 OK", "text/javascript; charset=utf-8"));
    assert_eq!(body, b"export const fromArchiveXz = true;");

    assert_eq!(
        read(dir.path(), "chunks/corrupt-xz.js", "text/javascript; charset=utf-8").await.0,
        "404 Not Found"
    );
    assert!(asset("/app/pane.css.xz").is_none());
    Ok(())
}

#[test]
fn app_assets_serve_from_solid_shipped_bundle_index() {
    let html = "<meta http-equiv=\"Content-Security-Policy\" content=\"connect-src 'none'\">";
    let js = "export const solidBundle = true;";
    let bundle = format!("{js}{html}");
    let index = [
        ("chunks/a.js", 0, js.len()),
        ("index.html", js.len(), html.len()),
        ("locales/bad.js", bundle.len(), 10),
    ];

    let (status, body, kind) = shipped_from(&index, &bundle, "chunks/a.js", "text/javascript");
    assert_eq!((status, kind), ("200 OK", "text/javascript"));
    assert_eq!(body, js.as_bytes());

    let (status, body, kind) = shipped_from(&index, &bundle, "index.html", "text/html");
    assert_eq!((status, kind), ("200 OK", "text/html"));
    assert_eq!(
        String::from_utf8_lossy(&body),
        "<meta http-equiv=\"Content-Security-Policy\" content=\"connect-src 'self'\">"
    );

    assert_eq!(shipped_from(&index, &bundle, "missing.js", "text/javascript").0, "404 Not Found");
    assert_eq!(
        shipped_from(&index, &bundle, "locales/bad.js", "text/javascript").0,
        "404 Not Found"
    );
}

fn make_chunks_pack_v2(
    entries: &[(&str, u32, u32, u32)],
    blocks: &[&[u8]],
    standalone: &[(&str, u32, &[u8])],
) -> Vec<u8> {
    let mut all_names: Vec<(&str, bool, u32, u32, u32, &[u8])> = Vec::new();
    for &(name, bidx, off, len) in entries {
        all_names.push((name, false, bidx, off, len, &[]));
    }
    for &(name, marker, payload) in standalone {
        all_names.push((name, true, marker, 0, payload.len() as u32, payload));
    }
    all_names.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));

    let mut out = Vec::from(*b"CMUXPK02");
    out.extend_from_slice(&(all_names.len() as u32).to_le_bytes());
    out.extend_from_slice(&(blocks.len() as u32).to_le_bytes());
    let mut cursor = 16usize + all_names.len() * 20 + blocks.len() * 8;
    let mut name_offs = Vec::with_capacity(all_names.len());
    for &(name, ..) in &all_names {
        name_offs.push(cursor as u32);
        cursor += name.len();
    }
    let mut block_offs = Vec::with_capacity(blocks.len());
    for &comp in blocks {
        block_offs.push(cursor as u32);
        cursor += comp.len();
    }
    let mut standalone_offs = Vec::with_capacity(all_names.len());
    for &(_, is_standalone, _, _, _, payload) in &all_names {
        if is_standalone {
            standalone_offs.push(cursor as u32);
            cursor += payload.len();
        } else {
            standalone_offs.push(0);
        }
    }
    for (idx, &(name, is_standalone, bidx, off, len, _)) in all_names.iter().enumerate() {
        out.extend_from_slice(&name_offs[idx].to_le_bytes());
        out.extend_from_slice(&(name.len() as u32).to_le_bytes());
        out.extend_from_slice(&bidx.to_le_bytes());
        let val_off = if is_standalone { standalone_offs[idx] } else { off };
        out.extend_from_slice(&val_off.to_le_bytes());
        out.extend_from_slice(&len.to_le_bytes());
    }
    for (idx, &comp) in blocks.iter().enumerate() {
        out.extend_from_slice(&block_offs[idx].to_le_bytes());
        out.extend_from_slice(&(comp.len() as u32).to_le_bytes());
    }
    for &(name, ..) in &all_names {
        out.extend_from_slice(name.as_bytes());
    }
    for &comp in blocks {
        out.extend_from_slice(comp);
    }
    for &(_, is_standalone, _, _, _, payload) in &all_names {
        if is_standalone {
            out.extend_from_slice(payload);
        }
    }
    out
}

#[tokio::test]
async fn app_assets_serve_solid_v2_archive_entries() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    tokio::fs::create_dir(dir.path().join("chunks")).await?;
    let standalone_deflate = deflate_bytes(b"export const hot = true;\n")?;
    let solid_xz: &[u8] = &[
        0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21,
        0x01, 0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x2b, 0x65, 0x78, 0x70,
        0x6f, 0x72, 0x74, 0x20, 0x63, 0x6f, 0x6e, 0x73, 0x74, 0x20, 0x73, 0x6f, 0x6c, 0x69, 0x64,
        0x41, 0x20, 0x3d, 0x20, 0x31, 0x3b, 0x0a, 0x2e, 0x73, 0x6f, 0x6c, 0x69, 0x64, 0x7b, 0x63,
        0x6f, 0x6c, 0x6f, 0x72, 0x3a, 0x62, 0x6c, 0x75, 0x65, 0x7d, 0x0a, 0x00, 0xdb, 0x62, 0x34,
        0x48, 0xfc, 0xc4, 0x64, 0xc6, 0x00, 0x01, 0x44, 0x2c, 0xc9, 0x53, 0x4b, 0x86, 0x1f, 0xb6,
        0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
    ];
    let archive = make_chunks_pack_v2(
        &[
            ("solid-a.js", 0, 0, 25),
            ("solid-b.css", 0, 25, 19),
            ("bad-range.js", 0, 10, 999),
            ("corrupt-blk.js", 1, 0, 4),
        ],
        &[solid_xz, &[0xfd, 0x37, 0x7a, 0x58, 0xff]],
        &[("hot.js", u32::MAX, &standalone_deflate), ("solo-xz.js", u32::MAX - 1, solid_xz)],
    );
    tokio::fs::write(dir.path().join("chunks/chunks.pack"), archive).await?;

    let (status, body, kind) =
        read(dir.path(), "chunks/hot.js", "text/javascript; charset=utf-8").await;
    assert_eq!((status, kind), ("200 OK", "text/javascript; charset=utf-8"));
    assert_eq!(body, b"export const hot = true;\n");

    #[cfg(target_os = "macos")]
    {
        let (status, body, kind) =
            read(dir.path(), "chunks/solid-a.js", "text/javascript; charset=utf-8").await;
        assert_eq!((status, kind), ("200 OK", "text/javascript; charset=utf-8"));
        assert_eq!(body, b"export const solidA = 1;\n");

        let (status, body, kind) =
            read(dir.path(), "chunks/solid-b.css", "text/css; charset=utf-8").await;
        assert_eq!((status, kind), ("200 OK", "text/css; charset=utf-8"));
        assert_eq!(body, b".solid{color:blue}\n");

        let (status, body, kind) =
            read(dir.path(), "chunks/solo-xz.js", "text/javascript; charset=utf-8").await;
        assert_eq!((status, kind), ("200 OK", "text/javascript; charset=utf-8"));
        assert_eq!(body, b"export const solidA = 1;\n.solid{color:blue}\n");
    }

    assert_eq!(
        read(dir.path(), "chunks/bad-range.js", "text/javascript; charset=utf-8").await.0,
        "404 Not Found"
    );
    assert_eq!(
        read(dir.path(), "chunks/corrupt-blk.js", "text/javascript; charset=utf-8").await.0,
        "404 Not Found"
    );
    assert_eq!(
        read(dir.path(), "chunks/missing.js", "text/javascript; charset=utf-8").await.0,
        "404 Not Found"
    );
    Ok(())
}
