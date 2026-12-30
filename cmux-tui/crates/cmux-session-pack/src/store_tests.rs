use super::{CODEC_RAW, CODEC_ZSTD, KIND_EVENTS, decode_chunk, encode_chunk};

#[test]
fn rejects_expanded_lengths_before_allocating() {
    for codec in [CODEC_RAW, CODEC_ZSTD] {
        let mut file = vec![codec, KIND_EVENTS];
        file.extend_from_slice(&u32::MAX.to_le_bytes());
        let err = decode_chunk(&file).unwrap_err().to_string();
        assert!(err.contains("chunk limit"), "{err}");
    }
}

#[test]
fn rejects_raw_body_length_before_copying() {
    let mut file = vec![CODEC_RAW, KIND_EVENTS];
    file.extend_from_slice(&4u32.to_le_bytes());
    file.extend_from_slice(b"too short");
    let err = decode_chunk(&file).unwrap_err().to_string();
    assert!(err.contains("raw chunk"), "{err}");
}

#[test]
fn compressed_chunks_reject_mutated_lengths_and_truncated_frames() {
    let payload = vec![b'x'; 100_000];
    let valid = encode_chunk(KIND_EVENTS, &payload, 3).unwrap();
    assert_eq!(valid[0], CODEC_ZSTD);
    assert_eq!(decode_chunk(&valid).unwrap().1, payload);
    for len in [0u32, 1, 99_999, 100_001, 128 << 20, 256 << 20, u32::MAX] {
        let mut bad = valid.clone();
        bad[2..6].copy_from_slice(&len.to_le_bytes());
        assert!(decode_chunk(&bad).is_err(), "declared length {len}");
    }
    for end in 0..valid.len() {
        assert!(decode_chunk(&valid[..end]).is_err(), "cut {end}");
    }
}

#[test]
fn compressed_chunks_reject_a_window_above_128_mib() {
    // A zstd frame without a content size, window descriptor 0x90 = 256 MiB,
    // followed by an empty final raw block. The decoded payload is empty.
    let mut file = vec![CODEC_ZSTD, KIND_EVENTS, 0, 0, 0, 0];
    file.extend_from_slice(&[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x90, 1, 0, 0]);
    assert!(decode_chunk(&file).is_err());
}

/// A chunk no manifest names goes once past the grace; a named one and a young one stay; and an
/// unreadable manifest stops the sweep before anything goes.
#[test]
fn sweep_removes_only_old_chunks_no_manifest_names() {
    use super::{KIND_EVENTS, Store, chunk_id};
    use std::time::{Duration, SystemTime};
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path());
    let put = |text: &[u8]| {
        let id = chunk_id(KIND_EVENTS, text);
        store.put_stored(&id, &encode_chunk(KIND_EVENTS, text, 3).unwrap()).unwrap();
        id
    };
    let (named, old, young) = (put(b"named"), put(b"old tail"), put(b"young tail"));
    let hour_ago = SystemTime::now() - Duration::from_secs(3600);
    for id in [named, old] {
        std::fs::File::options()
            .write(true)
            .open(store.chunk_path(&id))
            .unwrap()
            .set_modified(hour_ago - Duration::from_secs(60))
            .unwrap();
    }
    let manifest = serde_json::json!({
        "schema": crate::SCHEMA, "name": "chat", "lines": 1, "rawBytes": 6, "finalNewline": true,
        "params": crate::Params::default(),
        "segments": [{"line": 0, "lines": 1, "raw": 6, "rawHash": "0".repeat(64), "seq": null,
            "blob": 0, "blobs": 0, "events": super::hex(&named), "blobChunks": null,
            "sealed": true, "stored": 1, "marks": []}],
    });
    std::fs::create_dir_all(dir.path().join("sessions")).unwrap();
    let path = store.manifest_path("chat");
    std::fs::write(&path, b"{ not a manifest").unwrap();
    assert!(store.sweep_unnamed(hour_ago).is_err());
    assert_eq!(store.ids().unwrap().len(), 3, "an unreadable manifest sweeps nothing");
    std::fs::write(&path, serde_json::to_vec(&manifest).unwrap()).unwrap();
    let swept = store.sweep_unnamed(hour_ago).unwrap();
    assert_eq!(swept.chunks, 1);
    assert!(store.has(&named) && store.has(&young) && !store.has(&old));
}

#[test]
fn sweep_unnamed_with_manifest_matches_disk_sweep_and_preserves_other_manifests() {
    use super::{KIND_EVENTS, Store, chunk_id};
    use std::time::{Duration, SystemTime};
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path());
    let put = |text: &[u8]| {
        let id = chunk_id(KIND_EVENTS, text);
        store.put_stored_new(&id, &encode_chunk(KIND_EVENTS, text, 3).unwrap()).unwrap();
        id
    };
    let (primary, other, orphan, young) =
        (put(b"primary"), put(b"other-session"), put(b"old-orphan"), put(b"young-orphan"));
    let hour_ago = SystemTime::now() - Duration::from_secs(3600);
    for id in [primary, other, orphan] {
        std::fs::File::options()
            .write(true)
            .open(store.chunk_path(&id))
            .unwrap()
            .set_modified(hour_ago - Duration::from_secs(60))
            .unwrap();
    }
    let make_manifest = |name: &str, id: &super::Id| -> crate::Manifest {
        serde_json::from_value(serde_json::json!({
            "schema": crate::SCHEMA, "name": name, "lines": 1, "rawBytes": 6, "finalNewline": true,
            "params": crate::Params::default(),
            "segments": [{"line": 0, "lines": 1, "raw": 6, "rawHash": "0".repeat(64), "seq": null,
                "blob": 0, "blobs": 0, "events": super::hex(id), "blobChunks": null,
                "sealed": true, "stored": 1, "marks": []}],
        }))
        .unwrap()
    };
    let m_primary = make_manifest("chat-a", &primary);
    let m_other = make_manifest("chat-b", &other);
    m_primary.save(&store).unwrap();
    m_other.save(&store).unwrap();

    // Even if chat-a.json on disk is absent, passing `m_primary` in memory protects its chunks
    // while still reading chat-b.json from disk and removing only old unnamed chunks.
    std::fs::remove_file(store.manifest_path("chat-a")).unwrap();
    let swept = store.sweep_unnamed_with_manifest(hour_ago, &m_primary).unwrap();
    assert_eq!(swept.chunks, 1);
    assert!(store.has(&primary));
    assert!(store.has(&other));
    assert!(store.has(&young));
    assert!(!store.has(&orphan));
}

#[test]
#[ignore = "paired BEFORE->AFTER microbenchmark for sweep_unnamed and put_stored_new"]
fn bench_sweep_and_put_stored_new_before_after() {
    use super::{KIND_EVENTS, Store, chunk_id, write_atomic};
    use std::time::{Duration, Instant, SystemTime};

    // 1) Sweep benchmark: 500 sealed segments (1,500 chunks across 256 shards) + 20 seals.
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path());
    let mut segments = Vec::with_capacity(500);
    for i in 0..500u64 {
        let e = chunk_id(KIND_EVENTS, format!("ev-{i}").as_bytes());
        let b = chunk_id(super::KIND_BLOBS, format!("bl-{i}").as_bytes());
        let t = chunk_id(super::KIND_TABLE, format!("tb-{i}").as_bytes());
        for (k, id) in [(KIND_EVENTS, e), (super::KIND_BLOBS, b), (super::KIND_TABLE, t)] {
            store
                .put_stored_new(&id, &encode_chunk(k, b"payload-data-for-bench", 1).unwrap())
                .unwrap();
        }
        segments.push(serde_json::json!({
            "line": i * 100, "lines": 100, "raw": 4_194_304, "rawHash": "0".repeat(64),
            "seq": [i * 100 + 1, (i + 1) * 100], "blob": i * 10, "blobs": 10,
            "events": super::hex(&e), "blobChunks": [super::hex(&b), super::hex(&t)],
            "sealed": true, "stored": 1024, "marks": []
        }));
    }
    let manifest: crate::Manifest = serde_json::from_value(serde_json::json!({
        "schema": crate::SCHEMA, "name": "bench-chat", "lines": 50_000,
        "rawBytes": 500u64 * 4_194_304, "finalNewline": true,
        "params": crate::Params::default(), "segments": segments,
    }))
    .unwrap();
    manifest.save(&store).unwrap();
    let before_cutoff = SystemTime::now() - Duration::from_secs(3600);

    // BEFORE: sweeping every seal (20 seals in 15 min) via full disk manifest re-parse + 256-dir walk.
    let t_before = Instant::now();
    for _ in 0..20 {
        let s = store.sweep_unnamed(before_cutoff).unwrap();
        assert_eq!(s.chunks, 0);
    }
    let sweep_before_ms = t_before.elapsed().as_secs_f64() * 1000.0;

    // AFTER: throttled to 1 sweep per 15 min window + in-memory manifest reuse.
    let t_after = Instant::now();
    let s = store.sweep_unnamed_with_manifest(before_cutoff, &manifest).unwrap();
    assert_eq!(s.chunks, 0);
    let sweep_after_ms = t_after.elapsed().as_secs_f64() * 1000.0;

    // 2) Chunk write benchmark: 100 chunks with per-chunk sync_data() (BEFORE) vs put_stored_new (AFTER).
    let dir_sync = tempfile::tempdir().unwrap();
    let dir_nosync = tempfile::tempdir().unwrap();
    let store_sync = Store::new(dir_sync.path());
    let store_nosync = Store::new(dir_nosync.path());
    let sample = encode_chunk(KIND_EVENTS, &vec![b'a'; 4096], 1).unwrap();
    let ids: Vec<super::Id> =
        (0..100u32).map(|i| chunk_id(KIND_EVENTS, format!("chunk-write-{i}").as_bytes())).collect();

    let t_sync = Instant::now();
    for id in &ids {
        write_atomic(&store_sync.chunk_path(id), &sample).unwrap();
    }
    let write_before_ms = t_sync.elapsed().as_secs_f64() * 1000.0;

    let t_nosync = Instant::now();
    for id in &ids {
        store_nosync.put_stored_new(id, &sample).unwrap();
    }
    let write_after_ms = t_nosync.elapsed().as_secs_f64() * 1000.0;

    eprintln!(
        "BENCH sweep (20 seals, 1500 chunks): before={sweep_before_ms:.2}ms after={sweep_after_ms:.2}ms speedup={:.1}x",
        sweep_before_ms / sweep_after_ms.max(0.001)
    );
    eprintln!(
        "BENCH put_stored_new (100 chunks): before={write_before_ms:.2}ms (per-chunk sync_data) after={write_after_ms:.2}ms (unsynced chunks + synced manifest) speedup={:.1}x",
        write_before_ms / write_after_ms.max(0.001)
    );
}

#[cfg(unix)]
#[test]
fn atomic_writes_use_owner_only_permissions() {
    use super::{KIND_EVENTS, Store, chunk_id, encode_chunk, write_atomic};
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path());
    let payload = b"private transcript bytes";
    let id = chunk_id(KIND_EVENTS, payload);
    let stored = encode_chunk(KIND_EVENTS, payload, 1).unwrap();
    store.put_stored_new(&id, &stored).unwrap();
    let chunk_mode = std::fs::metadata(store.chunk_path(&id)).unwrap().permissions().mode() & 0o777;
    assert_eq!(chunk_mode, 0o600, "chunk files must be owner-only (0600)");

    let meta_path = dir.path().join("manifest.json");
    write_atomic(&meta_path, b"{}").unwrap();
    let meta_mode = std::fs::metadata(&meta_path).unwrap().permissions().mode() & 0o777;
    assert_eq!(meta_mode, 0o600, "atomic writes must be owner-only (0600)");
}
