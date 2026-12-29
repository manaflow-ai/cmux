//! A cold segment's kind copy, compressed (`store/kind_index_sealed.rs`): a round trip gives
//! back the very bytes, whole or by window.

use super::*;
use std::io::SeekFrom;

/// Lines of every length a copy holds: none, short ones, and one longer than a chunk.
fn lines() -> Vec<u8> {
    let mut out = Vec::new();
    for n in 0..3000u64 {
        let text = format!("{n} a prompt of the chat, {}", "word ".repeat((n % 97) as usize));
        out.extend_from_slice(
            format!("{{\"seq\":{n},\"kind\":\"user_message\",\"msg\":\"{text}\"}}\n").as_bytes(),
        );
        if n == 1500 {
            out.extend_from_slice(
                format!("{{\"long\":\"{}\"}}\n", "y".repeat(3 * CHUNK_RAW)).as_bytes(),
            );
        }
    }
    out
}

fn header_of(bytes: &[u8]) -> Header {
    let end = bytes.iter().position(|b| *b == b'\n').unwrap();
    serde_json::from_slice(&bytes[..end]).unwrap()
}

#[test]
fn a_compressed_copy_reads_back_the_same_bytes() {
    let id = (COLD_DEV, 7, 9);
    for lines in [Vec::new(), b"{\"one\":1}\n".to_vec(), lines()] {
        let bytes = encode(id, 1 << 20, true, &lines).unwrap();
        let header = header_of(&bytes);
        assert_eq!(header.schema, SCHEMA_ZST);
        assert_eq!(header.lines_len, lines.len() as u64);
        assert_eq!(header.lines_hash, fnv_on(FNV_START, &lines));
        // The seal is a plain copy's of the same lines.
        let plain = Header::new(id, 1 << 20, true, lines.len() as u64, fnv_on(FNV_START, &lines));
        assert_eq!(header.seal, plain.seal);
        assert_eq!(lines_of(&bytes, &header).unwrap(), lines);
        if lines.len() > CHUNK_RAW {
            assert!(bytes.len() * 4 < lines.len(), "{} of {}", bytes.len(), lines.len());
        }
    }
}

#[test]
fn a_window_on_a_compressed_copy_reads_as_the_plain_copy() {
    let lines = lines();
    let bytes = encode((COLD_DEV, 1, 3), 5, false, &lines).unwrap();
    let header = header_of(&bytes);
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("000001.ndjson");
    std::fs::write(&path, &bytes).unwrap();
    let head = bytes[..HEADER_WIDTH].to_vec();
    let mut window =
        Lines::open(std::fs::File::open(&path).unwrap(), head.clone(), &header).unwrap();
    let start = HEADER_WIDTH as u64;
    // The whole view: the header, then the lines.
    let mut all = Vec::new();
    window.read_to_end(&mut all).unwrap();
    assert_eq!(&all[..HEADER_WIDTH], &head[..]);
    assert_eq!(&all[HEADER_WIDTH..], &lines[..]);
    // Reads at places across chunk ends, forward and back, and from the end.
    let mut at = 0usize;
    let mut places = Vec::new();
    while at < lines.len() {
        places.push(at);
        at += 4093;
    }
    places.reverse();
    for at in places {
        let len = 9000.min(lines.len() - at);
        window.seek(SeekFrom::Start(start + at as u64)).unwrap();
        let mut got = vec![0u8; len];
        window.read_exact(&mut got).unwrap();
        assert_eq!(got, lines[at..at + len], "at {at}");
    }
    assert_eq!(window.seek(SeekFrom::End(0)).unwrap(), start + lines.len() as u64);
    let mut none = [0u8; 4];
    assert_eq!(window.read(&mut none).unwrap(), 0);
    window.seek(SeekFrom::End(-4)).unwrap();
    window.read_exact(&mut none).unwrap();
    assert_eq!(&none, &lines[lines.len() - 4..]);
    assert!(window.seek(SeekFrom::Current(-(start as i64) - 10_000_000)).is_err());
}

/// A damaged frame or table is read as no copy, never as other lines.
#[test]
fn a_damaged_compressed_copy_reads_as_none() {
    let lines = lines();
    let bytes = encode((COLD_DEV, 1, 3), 5, true, &lines).unwrap();
    let header = header_of(&bytes);
    let mut frame = bytes.clone();
    let last = frame.len() - 8;
    frame[last] ^= 0x5a;
    assert_eq!(lines_of(&frame, &header), None);
    let mut table = bytes.clone();
    table[HEADER_WIDTH] = b'{';
    assert_eq!(lines_of(&table, &header), None);
    assert_eq!(lines_of(&bytes[..bytes.len() - 1], &header), None);
}

/// On macOS APFS, `st_dev` can shift across reboots while `(ino, born_ns)` stay invariant.
/// Existing `events-index` files must still validate and append without rewriting, while
/// `COLD_DEV` and changed `(ino, born_ns)` still invalidate.
#[test]
fn kind_index_survives_shifted_st_dev_across_reboot() {
    let root = std::env::temp_dir().join(format!("acpmux-kind-dev-{}", uuid::Uuid::now_v7()));
    let store = LocalStore::new(root.clone(), 8 << 20).unwrap();
    std::fs::create_dir_all(store.dir("c")).unwrap();
    let line = b"{\"seq\":1,\"at\":10,\"dir\":\"mux\",\"kind\":\"queued\",\"msg\":{}}\n";
    let before_reboot =
        Stamp { id: (16_777_230, 372_742_727, 1_793_665_237_312_853_768), len: 512 };
    let after_reboot = Stamp { id: (16_777_232, 372_742_727, 1_793_665_237_312_853_768), len: 512 };
    let wrong_ino = Stamp { id: (16_777_232, 372_742_728, 1_793_665_237_312_853_768), len: 512 };
    let wrong_birth = Stamp { id: (16_777_232, 372_742_727, 1_793_665_237_312_853_769), len: 512 };
    let cold = Stamp { id: (COLD_DEV, 372_742_727, 1_793_665_237_312_853_768), len: 512 };

    let check =
        store.write_kind_index("c", 1, &before_reboot, 512, true, line).unwrap().expect("written");
    store.kind_index_checks.set("c", 1, check);

    let copied = store
        .read_kind_index("c", 1, &after_reboot)
        .expect("shifted st_dev must hit existing kind index");
    assert_eq!(copied.lines, line);
    assert_eq!(copied.len, 512);
    assert!(
        store.kind_index_window("c", 1, &after_reboot).is_some(),
        "kind_index_window must also accept shifted st_dev"
    );
    assert!(store.read_kind_index("c", 1, &wrong_ino).is_none());
    assert!(store.read_kind_index("c", 1, &wrong_birth).is_none());
    assert!(store.read_kind_index("c", 1, &cold).is_none());

    let more = b"{\"seq\":2,\"at\":20,\"dir\":\"mux\",\"kind\":\"dequeued\",\"msg\":{}}\n";
    let grown = Stamp { id: after_reboot.id, len: 1024 };
    assert!(
        store
            .append_kind_index(
                "c",
                1,
                &grown,
                1024,
                true,
                (copied.lines.len() as u64, copied.hash),
                more,
            )
            .unwrap()
            .is_some(),
        "append_kind_index must extend an index written before a st_dev shift"
    );
    let updated = store.read_kind_index("c", 1, &grown).expect("appended copy reads");
    assert_eq!(updated.len, 1024);
    assert_eq!(updated.lines, [line.as_slice(), more.as_slice()].concat());
    let _ = std::fs::remove_dir_all(&root);
}
