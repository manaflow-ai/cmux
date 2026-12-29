use serde_json::json;

use super::{CHUNK_MAX, CHUNK_MIN, chunks, serves_fetch};

#[test]
fn an_identify_answer_without_capabilities_says_nothing_about_fetch() {
    // Unknown, so the push takes the fence of a machine it cannot read.
    assert_eq!(serves_fetch(&json!({"build_id": "b"})), None);
    assert_eq!(serves_fetch(&json!({"capabilities": "blob-fetch-v2"})), None);
    assert_eq!(serves_fetch(&json!({"capabilities": ["fs-v1"]})), Some(false));
    assert_eq!(serves_fetch(&json!({"capabilities": ["fs-v1", "blob-fetch-v2"]})), Some(true));
}

fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut state = seed;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state as u8
        })
        .collect()
}

#[test]
fn chunks_cover_the_file_within_bounds() {
    let data = noise(40 * 1024 * 1024 + 123, 7);
    let pieces = chunks(&mut data.as_slice()).unwrap();
    assert_eq!(pieces.iter().map(|p| p.size).sum::<u64>(), data.len() as u64);
    let mut offset = 0;
    for (index, piece) in pieces.iter().enumerate() {
        assert_eq!(piece.offset, offset);
        assert!(piece.size as usize <= CHUNK_MAX);
        if index + 1 < pieces.len() {
            assert!(piece.size as usize > CHUNK_MIN);
        }
        offset += piece.size;
    }
    assert!(pieces.len() >= 5, "{} pieces", pieces.len());
}

#[test]
fn an_edit_in_the_middle_changes_only_the_pieces_around_it() {
    let data = noise(48 * 1024 * 1024, 11);
    let mut edited = data.clone();
    edited.splice(20 * 1024 * 1024..20 * 1024 * 1024, b"inserted line\n".iter().copied());
    let before: std::collections::BTreeSet<String> =
        chunks(&mut data.as_slice()).unwrap().into_iter().map(|p| p.sha256).collect();
    let after = chunks(&mut edited.as_slice()).unwrap();
    let new = after.iter().filter(|p| !before.contains(&p.sha256)).count();
    assert!(new <= 2, "{new} of {} pieces changed", after.len());
}

#[test]
fn the_same_bytes_always_cut_the_same_way() {
    let data = noise(20 * 1024 * 1024, 3);
    assert_eq!(chunks(&mut data.as_slice()).unwrap(), chunks(&mut data.as_slice()).unwrap());
}

#[test]
fn chunks_short_reads_encode_plan_and_hex_match_expected() {
    use super::super::local::{LocalFile, Source};
    use super::{Pending, Piece, encode_plan, hex};
    use std::io::Read;

    struct ShortReader<'a> {
        data: &'a [u8],
        pos: usize,
        step: usize,
    }
    impl Read for ShortReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let rem = self.data.len().saturating_sub(self.pos);
            let n = rem.min(self.step).min(buf.len());
            buf[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
            self.pos += n;
            Ok(n)
        }
    }

    assert!(chunks(&mut [].as_slice()).unwrap().is_empty());

    let data = noise(20 * 1024 * 1024 + 333, 29);
    let contiguous = chunks(&mut data.as_slice()).unwrap();
    let streamed = chunks(&mut ShortReader { data: &data, pos: 0, step: 65_537 }).unwrap();
    assert_eq!(contiguous, streamed);

    assert_eq!(hex(&[]), "");
    assert_eq!(hex(&[0x00, 0x09, 0x0a, 0x7f, 0x80, 0xff]), "00090a7f80ff");

    let local = LocalFile { permissions: 0o755, id: None, source: Source::Bytes(Vec::new()) };
    let pending = vec![
        Pending { target: "empty.txt".into(), file: &local, sha256: "e3b0".into(), size: 0 },
        Pending { target: "small.txt".into(), file: &local, sha256: "abcd".into(), size: 12 },
        Pending { target: "big.bin".into(), file: &local, sha256: "ffff".into(), size: 100 },
    ];
    let file_pieces = vec![
        vec![],
        vec![Piece { offset: 0, size: 12, sha256: "abcd".into() }],
        vec![
            Piece { offset: 0, size: 60, sha256: "1111".into() },
            Piece { offset: 60, size: 40, sha256: "2222".into() },
        ],
    ];
    let plan: serde_json::Value =
        serde_json::from_slice(&encode_plan(&pending, &file_pieces).unwrap()).unwrap();
    assert_eq!(
        plan,
        json!({
            "version": 1,
            "files": [
                {"path": "empty.txt", "permissions": 0o755, "size": 0, "sha256": "e3b0"},
                {"path": "small.txt", "permissions": 0o755, "size": 12, "sha256": "abcd"},
                {
                    "path": "big.bin",
                    "permissions": 0o755,
                    "size": 100,
                    "sha256": "ffff",
                    "chunks": [
                        {"sha256": "1111", "size": 60},
                        {"sha256": "2222", "size": 40},
                    ],
                },
            ],
        })
    );
}
