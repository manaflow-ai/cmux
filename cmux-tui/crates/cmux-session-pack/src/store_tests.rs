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
