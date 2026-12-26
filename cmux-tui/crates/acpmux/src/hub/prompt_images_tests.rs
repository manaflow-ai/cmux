use super::{
    checked_source, decode, inline_parts, name_image_sources, sniffed_type, validated_display_parts,
};
use serde_json::{Value, json};

#[test]
fn a_kept_files_type_comes_from_its_magic_number() {
    let png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR";
    assert_eq!(sniffed_type(png), Some("image/png"));
    assert_eq!(sniffed_type(b"\xff\xd8\xff\xe0\0\x10JFIF"), Some("image/jpeg"));
    assert_eq!(sniffed_type(b"GIF89a\x01\0\x01\0"), Some("image/gif"));
    assert_eq!(sniffed_type(b"GIF87a\x01\0\x01\0"), Some("image/gif"));
    assert_eq!(sniffed_type(b"RIFF\x24\0\0\0WEBPVP8 "), Some("image/webp"));
    assert_eq!(sniffed_type(b"BM\x36\0\0\0\0\0\0\0\x36\0\0\0"), Some("image/bmp"));
    assert_eq!(sniffed_type(b"II*\0\x08\0\0\0"), Some("image/tiff"));
    assert_eq!(sniffed_type(b"MM\0*\0\0\0\x08"), Some("image/tiff"));
    assert_eq!(sniffed_type(&ftyp(b"heic", &[b"mif1", b"heic"])), Some("image/heic"));
    assert_eq!(sniffed_type(&ftyp(b"mif1", &[b"mif1", b"miaf"])), Some("image/heif"));
    assert_eq!(sniffed_type(&ftyp(b"avif", &[b"avif", b"mif1", b"miaf"])), Some("image/avif"));
    assert_eq!(sniffed_type(b"%PDF-1.7\n"), Some("application/pdf"));
    // Text, a short or truncated header, another ISO brand, or nothing: no type.
    assert_eq!(sniffed_type(b"<svg xmlns='http://www.w3.org/2000/svg'/>"), None);
    assert_eq!(sniffed_type(b"\x89PNG"), None);
    assert_eq!(sniffed_type(b"BM"), None);
    assert_eq!(sniffed_type(&ftyp(b"isom", &[b"isom", b"mp41"])), None);
    assert_eq!(sniffed_type(b"\0\0\0\x18ftyp"), None);
    assert_eq!(sniffed_type(b""), None);
}

/// An ISO-BMFF `ftyp` box with `major` and `compatible` brands, its size its own length,
/// followed by the start of the next box (as a file's `meta` follows its `ftyp`).
fn ftyp(major: &[u8; 4], compatible: &[&[u8; 4]]) -> Vec<u8> {
    let size = 16 + 4 * compatible.len() as u32;
    let mut out = size.to_be_bytes().to_vec();
    out.extend_from_slice(b"ftyp");
    out.extend_from_slice(major);
    out.extend_from_slice(&0u32.to_be_bytes());
    for brand in compatible {
        out.extend_from_slice(*brand);
    }
    out.extend_from_slice(b"\0\0\0\x08meta");
    out
}

/// An HEIF file's type is its whole `ftyp` box (major and compatible brands, as libavif's
/// read.c reads it), never its major brand alone; a box cut short names no type.
#[test]
fn an_iso_media_files_type_comes_from_its_whole_ftyp_box() {
    // AVIF named only among the compatible brands, behind an HEIF major brand.
    assert_eq!(sniffed_type(&ftyp(b"mif1", &[b"mif1", b"avif", b"miaf"])), Some("image/avif"));
    assert_eq!(sniffed_type(&ftyp(b"msf1", &[b"msf1", b"avis"])), Some("image/avif"));
    // HEIC the same way.
    assert_eq!(sniffed_type(&ftyp(b"mif1", &[b"mif1", b"heic"])), Some("image/heic"));
    // A brand past the end of the box is the next box's, not this one's.
    let mut outside = ftyp(b"mif1", &[b"mif1"]);
    outside.truncate(20);
    outside.extend_from_slice(b"avif");
    assert_eq!(sniffed_type(&outside), Some("image/heif"));
    // Cut short: 12 bytes of an AVIF header, a box longer than the file, a box shorter than
    // its header, and compatible brands that are not whole.
    assert_eq!(sniffed_type(b"\0\0\0\x18ftypavif"), None);
    let whole = ftyp(b"avif", &[b"avif", b"mif1"]);
    assert_eq!(sniffed_type(&whole[..20]), None);
    assert_eq!(sniffed_type(b"\0\0\0\x08ftypavif\0\0\0\0"), None);
    assert_eq!(sniffed_type(b"\0\0\0\x12ftypavif\0\0\0\0av"), None);
    // A box that runs to the end of the file (size 0), and one with a 64-bit size.
    assert_eq!(sniffed_type(b"\0\0\0\0ftypmif1\0\0\0\0mif1avif"), Some("image/avif"));
    let mut large = 1u32.to_be_bytes().to_vec();
    large.extend_from_slice(b"ftyp");
    large.extend_from_slice(&28u64.to_be_bytes());
    large.extend_from_slice(b"mif1\0\0\0\0heic");
    assert_eq!(sniffed_type(&large), Some("image/heic"));
    // A 64-bit size cut off, one below its own header and brands, and one past any file.
    assert_eq!(sniffed_type(&large[..12]), None);
    let mut small = large.clone();
    small[8..16].copy_from_slice(&20u64.to_be_bytes());
    assert_eq!(sniffed_type(&small), None);
    let mut huge = large.clone();
    huge[8..16].copy_from_slice(&u64::MAX.to_be_bytes());
    assert_eq!(sniffed_type(&huge), None);
}

#[test]
fn an_attachments_source_is_kept_only_when_it_is_one() {
    let image = json!({"type": "image", "mimeType": "image/png", "data": "AQID"});
    let link = json!({"type": "resource_link", "uri": "file:///tmp/a.png", "name": "a.png"});
    let blocks = [image.clone(), link];
    let chrome =
        json!({"name": "Google Chrome", "bundleId": "com.google.Chrome", "site": "github.com"});
    let finder = json!({"name": "Finder", "bundleId": "com.apple.finder"});
    let display = json!([
        {"kind": "image", "blockIndex": 0, "source": chrome},
        {"kind": "file", "blockIndex": 1, "name": "a.png", "source": finder},
    ]);
    let parts = inline_parts(&blocks, &[], Some(&display));
    assert_eq!(parts[0]["source"], chrome);
    assert_eq!(parts[1]["source"], finder);
    let mut images = vec![(0, decode(&image).unwrap().1)];
    name_image_sources(&mut images, &blocks, Some(&display));
    assert_eq!(images[0].1["source"], chrome);
    // Byte-identical images share an id; each record keeps only its own block's source.
    let twins = [image.clone(), image.clone(), image.clone()];
    let display = json!([
        {"kind": "image", "blockIndex": 1, "source": chrome},
        {"kind": "image", "blockIndex": 2, "source": finder},
    ]);
    let mut images: Vec<_> = (0..3).map(|index| (index, decode(&image).unwrap().1)).collect();
    name_image_sources(&mut images, &twins, Some(&display));
    assert!(images[0].1.get("source").is_none());
    assert_eq!(images[1].1["source"], chrome);
    assert_eq!(images[2].1["source"], finder);
    assert_eq!(checked_source(&json!({"name": " cmux "})), Some(json!({"name": "cmux"})));
    for bad in [
        json!({"name": ""}),
        json!({"name": "x".repeat(65)}),
        json!({"name": "A", "bundleId": "no dots"}),
        json!({"name": "A", "bundleId": ".com.x"}),
        json!({"name": "A", "bundleId": 7}),
        json!({"name": "A", "site": "Example.com"}),
        json!({"name": "A", "site": "a.com/path"}),
        json!("cmux"),
    ] {
        assert_eq!(checked_source(&bad), None, "{bad}");
        let display = json!([{"kind": "image", "blockIndex": 0, "source": bad}]);
        let parts = inline_parts(&blocks[..1], &[], Some(&display));
        assert!(parts[0].get("source").is_none());
    }
    // A block's own `_meta` names no source: it never reaches the record.
    let meta = json!({"type": "image", "mimeType": "image/png", "data": "AQID", "_meta": {"cmux": {"source": chrome}}});
    assert!(decode(&meta).unwrap().1.get("source").is_none());
}

#[test]
fn inline_parts_keep_acp_order_without_attachment_bytes() {
    let image = json!({
        "type": "image",
        "mimeType": "image/png",
        "name": "one.png",
        "data": "AQID"
    });
    let kept = vec![decode(&image).unwrap().1];
    let blocks = vec![
        json!({"type": "text", "text": "before", "_meta": {"cmux": {"pasted": true}}}),
        image,
        json!({"type": "text", "text": "after"}),
        json!({"type": "document", "mimeType": "application/pdf", "name": "brief.pdf", "data": "JVBERi0="}),
        json!({"type": "resource_link", "uri": "attachment://notes.txt", "name": "notes.txt"}),
    ];

    let parts = inline_parts(&blocks, &kept, None);
    assert_eq!(
        parts.iter().map(|part| part["kind"].as_str().unwrap()).collect::<Vec<_>>(),
        ["text", "image", "text", "document", "file"]
    );
    assert_eq!(parts[0]["pasted"], true);
    assert_eq!(parts[1]["id"], kept[0]["id"]);
    assert_eq!(parts[3]["size"], 5);
    assert!(parts.iter().all(|part| part.get("data").is_none()));
}

#[test]
fn inline_parts_preserve_a_failed_middle_image_identity() {
    let image = |data: &str, name: &str| json!({"type": "image", "mimeType": "image/png", "name": name, "data": data});
    let first = image("AQID", "first.png");
    let middle = image("BAUG", "middle.png");
    let last = image("BwgJ", "last.png");
    let blocks =
        vec![first.clone(), json!({"type": "text", "text": "caption"}), middle, last.clone()];
    let kept = vec![decode(&first).unwrap().1, decode(&last).unwrap().1];

    let parts = inline_parts(&blocks, &kept, None);
    let ids: Vec<_> =
        parts.iter().filter_map(|part| part.get("id").and_then(Value::as_str)).collect();
    assert_eq!(ids.len(), 3, "all image slots retain their content ids");
    assert_eq!(parts[1]["kind"], "text");
    assert_eq!(parts[2]["persisted"], false);
    assert_eq!(parts[3]["id"], kept[1]["id"]);
}

#[test]
fn inline_parts_rehydrate_text_file_chip_from_display_metadata() {
    let blocks = vec![json!({"type": "text", "text": "notes.txt\n```\nbody\n```"})];
    let display = json!([{"kind": "file", "blockIndex": 0, "name": "notes.txt", "mimeType": "text/plain", "size": 4}]);
    let parts = inline_parts(&blocks, &[], Some(&display));
    assert_eq!(
        parts,
        vec![
            json!({"kind": "file", "name": "notes.txt", "mimeType": "text/plain", "size": 4, "text": "notes.txt\n```\nbody\n```"})
        ]
    );
}

#[test]
fn nameless_text_file_metadata_falls_back_to_text() {
    let blocks = vec![json!({"type": "text", "text": "body"})];
    let display = json!([{"kind": "file", "blockIndex": 0}]);
    assert_eq!(
        inline_parts(&blocks, &[], Some(&display)),
        vec![json!({"kind": "text", "text": "body"})]
    );
}

#[test]
fn display_metadata_matches_blocks_and_bounds_ranges() {
    let blocks = vec![
        json!({"type": "text", "text": "abcd"}),
        json!({"type": "image", "mimeType": "image/png", "data": "AQID"}),
    ];
    let valid = json!([
        {"kind": "pasted", "blockIndex": 0, "name": "Pasted text", "start": 1, "end": 3},
        {"kind": "image", "blockIndex": 1, "name": "one.png"}
    ]);
    assert_eq!(validated_display_parts(Some(&valid), &blocks).len(), 2);
    let wrong_kind = json!([{"kind": "image", "blockIndex": 0}]);
    assert!(validated_display_parts(Some(&wrong_kind), &blocks).is_empty());
    let out_of_bounds = json!([{"kind": "pasted", "blockIndex": 0, "start": 1, "end": 5}]);
    assert!(validated_display_parts(Some(&out_of_bounds), &blocks).is_empty());
    let empty_resource = json!([{"kind": "file", "blockIndex": 0, "name": "archive.zip"}]);
    let resource_block = vec![json!({"type": "resource_link", "uri": "", "name": "archive.zip"})];
    assert!(validated_display_parts(Some(&empty_resource), &resource_block).is_empty());
}
/// The app marks the attachments its composer placed in the text (`placed`); the web
/// transcript draws only those prompts in their recorded order. The marker survives
/// validation and the copy onto every part kind it can name; a prompt without it (the old
/// unplaced shape, or one recorded before the marker) never gains one, and only `true` counts.
#[test]
fn inline_parts_keep_the_placed_marker_only_when_sent() {
    let image =
        json!({"type": "image", "mimeType": "image/png", "name": "one.png", "data": "AQID"});
    let blocks = vec![
        json!({"type": "text", "text": "look"}),
        image,
        json!({"type": "text", "text": "pasted", "_meta": {"cmux": {"pasted": true}}}),
        json!({"type": "resource_link", "uri": "file:///tmp/key.pem", "name": "key.pem"}),
    ];
    let placed = json!([
        {"kind": "image", "blockIndex": 1, "name": "one.png", "placed": true},
        {"kind": "pasted", "blockIndex": 2, "name": "Pasted text", "placed": true},
        {"kind": "file", "blockIndex": 3, "name": "key.pem", "placed": true}
    ]);
    let validated = validated_display_parts(Some(&placed), &blocks);
    assert!((1..=3).all(|index| validated[&index]["placed"] == true));
    let parts = inline_parts(&blocks, &[], Some(&placed));
    assert_eq!(
        parts.iter().map(|part| part.get("placed").cloned()).collect::<Vec<_>>(),
        [None, Some(json!(true)), Some(json!(true)), Some(json!(true))]
    );

    let unplaced = json!([{"kind": "file", "blockIndex": 3, "name": "key.pem"}]);
    assert!(
        inline_parts(&blocks, &[], Some(&unplaced)).iter().all(|part| part.get("placed").is_none())
    );
    assert!(inline_parts(&blocks, &[], None).iter().all(|part| part.get("placed").is_none()));
    for invalid in [json!(false), json!("yes"), json!(1)] {
        let display = json!([{"kind": "image", "blockIndex": 1, "placed": invalid}]);
        assert!(
            inline_parts(&blocks, &[], Some(&display))
                .iter()
                .all(|part| part.get("placed").is_none())
        );
    }
}

#[test]
fn inline_parts_keep_a_video_links_picture_size() {
    let blocks = vec![
        json!({"type": "text", "text": "look"}),
        json!({"type": "resource_link", "name": "rec.mov", "uri": "file:///tmp/rec.mov"}),
    ];
    let display = json!([{"kind": "file", "blockIndex": 1, "width": 1406, "height": 434}]);
    let parts = inline_parts(&blocks, &[], Some(&display));
    assert_eq!((parts[1]["width"].clone(), parts[1]["height"].clone()), (json!(1406), json!(434)));
    // Both or neither, each a real side.
    for invalid in [
        json!({"width": 1406}),
        json!({"width": 0, "height": 434}),
        json!({"width": 1406, "height": 99_999}),
        json!({"width": "1406", "height": 434}),
    ] {
        let mut part = json!({"kind": "file", "blockIndex": 1});
        part.as_object_mut().unwrap().extend(invalid.as_object().unwrap().clone());
        let parts = inline_parts(&blocks, &[], Some(&json!([part])));
        assert!(parts[1].get("width").is_none() && parts[1].get("height").is_none());
    }
}

#[test]
fn inline_parts_validate_companion_relation() {
    let image = json!({"type": "image", "mimeType": "image/png", "data": "AQID"});
    let file = json!({"type": "resource_link", "name": "one.png", "uri": "file:///tmp/one.png"});
    let blocks =
        vec![image.clone(), file.clone(), json!({"type": "text", "text": "between"}), image, file];
    let display = json!([
        {"kind": "file", "blockIndex": 1, "companionOf": 0},
        {"kind": "file", "blockIndex": 4, "companionOf": 3}
    ]);
    let parts = inline_parts(&blocks, &[], Some(&display));
    assert_eq!(parts[0]["id"], parts[3]["id"], "same bytes, distinct block identities");
    assert_eq!(parts[0]["blockIndex"], 0);
    assert_eq!(parts[1]["companionOf"], 0);
    assert_eq!(parts[3]["blockIndex"], 3);
    assert_eq!(parts[4]["companionOf"], 3);
    assert_eq!(parts[1]["uri"], "file:///tmp/one.png", "the file is still delivered");
    for (block, target) in [(1, 2), (1, 99), (1, -1), (0, 3), (4, 0)] {
        let invalid = json!([{"kind": if block == 0 { "image" } else { "file" }, "blockIndex": block, "companionOf": target}]);
        let parts = inline_parts(&blocks, &[], Some(&invalid));
        assert!(parts.iter().all(|part| part.get("companionOf").is_none()));
    }
}

#[test]
fn prompt_image_lookup_uses_indexed_scan_and_caches_per_session() {
    use crate::hub::{EventFilter, Hub};
    use crate::store::{EventRecord, LocalStore, SessionMeta, Store};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct CountingStore {
        inner: LocalStore,
        raw_scans: Arc<AtomicUsize>,
        indexed_scans: Arc<AtomicUsize>,
        stamp: Arc<AtomicUsize>,
    }

    impl Store for CountingStore {
        fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
            self.inner.list()
        }
        fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
            self.inner.load(id)
        }
        fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
            self.inner.save(meta)
        }
        fn delete(&self, id: &str) -> anyhow::Result<()> {
            self.inner.delete(id)
        }
        fn append(&self, id: &str, rec: &EventRecord) -> anyhow::Result<()> {
            self.inner.append(id, rec)
        }
        fn scan(
            &self,
            id: &str,
            after: u64,
            visit: &mut dyn FnMut(EventRecord) -> bool,
        ) -> anyhow::Result<()> {
            self.inner.scan(id, after, visit)
        }
        fn scan_back(
            &self,
            id: &str,
            after: u64,
            before: u64,
            skip: &dyn Fn(&[u8], &[u8]) -> bool,
            visit: &mut dyn FnMut(EventRecord) -> bool,
        ) -> anyhow::Result<()> {
            self.raw_scans.fetch_add(1, Ordering::Relaxed);
            self.inner.scan_back(id, after, before, skip, visit)
        }
        fn scan_back_indexed(
            &self,
            id: &str,
            after: u64,
            before: u64,
            skip: &dyn Fn(&[u8], &[u8]) -> bool,
            visit: &mut dyn FnMut(EventRecord) -> bool,
        ) -> anyhow::Result<()> {
            self.indexed_scans.fetch_add(1, Ordering::Relaxed);
            self.inner.scan_back_indexed(id, after, before, skip, visit)
        }
        fn log_stamp(&self, _id: &str) -> anyhow::Result<u64> {
            Ok(self.stamp.load(Ordering::Relaxed) as u64)
        }
        fn flush(&self) -> anyhow::Result<()> {
            self.inner.flush()
        }
        fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
            self.inner.events(id, after, limit)
        }
    }

    let tmp = tempfile::tempdir().unwrap();
    let local = LocalStore::new(tmp.path().to_path_buf(), 2 * 1024 * 1024).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "img-chat",
        "name": "img-chat",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "running",
        "createdAt": 1,
        "updatedAt": 2,
    }))
    .unwrap();
    local.save(&meta).unwrap();

    let mut seq = 1u64;
    let img_ids: Vec<String> = (0..20).map(|i| format!("{i:064x}")).collect();
    let filler = "x".repeat(4096);
    for (idx, img_id) in img_ids.iter().enumerate() {
        local
            .append(
                "img-chat",
                &EventRecord {
                    seq,
                    at: seq,
                    dir: "mux".into(),
                    kind: "user_message".into(),
                    msg: json!({
                        "text": format!("prompt {idx}"),
                        "images": [{"id": img_id, "mimeType": "image/svg+xml"}],
                    }),
                    host_seq: None,
                },
            )
            .unwrap();
        seq += 1;
        for step in 0..40 {
            local
                .append(
                    "img-chat",
                    &EventRecord {
                        seq,
                        at: seq,
                        dir: "agent".into(),
                        kind: "tool_call_update".into(),
                        msg: json!({"step": step, "output": filler}),
                        host_seq: None,
                    },
                )
                .unwrap();
            seq += 1;
        }
    }
    local.flush().unwrap();

    let raw_scans = Arc::new(AtomicUsize::new(0));
    let indexed_scans = Arc::new(AtomicUsize::new(0));
    let stamp = Arc::new(AtomicUsize::new(1));
    let store = CountingStore {
        inner: local,
        raw_scans: Arc::clone(&raw_scans),
        indexed_scans: Arc::clone(&indexed_scans),
        stamp: Arc::clone(&stamp),
    };
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(store));

    // Warm the events-index as a real multi-segment session has on disk.
    let filter = EventFilter::parse(Some(&json!(super::NAMING_KINDS))).unwrap();
    let skip = |d: &[u8], k: &[u8]| filter.surely_skips(d, k);

    // Measure BEFORE baseline: 20 raw scan_back calls across the whole log.
    let t_raw = std::time::Instant::now();
    for img_id in &img_ids {
        let mut found = false;
        hub.store
            .scan_back("img-chat", 0, u64::MAX, &skip, &mut |rec| {
                if filter.matches(&rec)
                    && rec.msg.get("images").and_then(Value::as_array).is_some_and(|arr| {
                        arr.iter().any(|img| img.get("id").and_then(Value::as_str) == Some(img_id))
                    })
                {
                    found = true;
                    return false;
                }
                true
            })
            .unwrap();
        assert!(found);
    }
    let raw_ms = t_raw.elapsed().as_secs_f64() * 1000.0;
    raw_scans.store(0, Ordering::Relaxed);
    indexed_scans.store(0, Ordering::Relaxed);

    // Measure AFTER: 20 lookups via lookup_prompt_image_mime (1 indexed scan + 19 cache hits).
    let t_opt = std::time::Instant::now();
    for img_id in &img_ids {
        let mime = hub.lookup_prompt_image_mime("img-chat", img_id).unwrap();
        assert_eq!(mime, Some(Some(json!("image/svg+xml"))));
    }
    let opt_ms = t_opt.elapsed().as_secs_f64() * 1000.0;
    eprintln!(
        "PROMPT_IMAGE_BENCH: 20 images over ~3.4MB log: raw_scan_back={raw_ms:.2}ms vs indexed_cached={opt_ms:.2}ms (raw_scans={}, indexed_scans={})",
        raw_scans.load(Ordering::Relaxed),
        indexed_scans.load(Ordering::Relaxed)
    );
    assert_eq!(raw_scans.load(Ordering::Relaxed), 0, "must never fall back to raw scan_back");
    assert_eq!(
        indexed_scans.load(Ordering::Relaxed),
        1,
        "all 20 images should answer from 1 indexed scan + 19 cache hits"
    );

    // Unknown image triggers one incremental scan from through_seq and returns None.
    let missing_id = format!("{:064x}", 999);
    assert_eq!(hub.lookup_prompt_image_mime("img-chat", &missing_id).unwrap(), None);
    assert_eq!(indexed_scans.load(Ordering::Relaxed), 2);

    // Newly appended prompt image is picked up incrementally on miss without invalidating old ones.
    let new_id = format!("{:064x}", 200);
    hub.store
        .append(
            "img-chat",
            &EventRecord {
                seq,
                at: seq,
                dir: "mux".into(),
                kind: "user_message".into(),
                msg: json!({
                    "text": "newer prompt",
                    "images": [{"id": new_id, "mimeType": "image/webp"}],
                }),
                host_seq: None,
            },
        )
        .unwrap();
    assert_eq!(
        hub.lookup_prompt_image_mime("img-chat", &new_id).unwrap(),
        Some(Some(json!("image/webp")))
    );
    assert_eq!(indexed_scans.load(Ordering::Relaxed), 3);
    // Repeated lookup of the new image hits cache with 0 scans.
    assert_eq!(
        hub.lookup_prompt_image_mime("img-chat", &new_id).unwrap(),
        Some(Some(json!("image/webp")))
    );
    assert_eq!(indexed_scans.load(Ordering::Relaxed), 3);

    // Bumping log_stamp invalidates the cached session entry.
    stamp.store(2, Ordering::Relaxed);
    assert_eq!(
        hub.lookup_prompt_image_mime("img-chat", &img_ids[0]).unwrap(),
        Some(Some(json!("image/svg+xml")))
    );
    assert_eq!(indexed_scans.load(Ordering::Relaxed), 4);
}
