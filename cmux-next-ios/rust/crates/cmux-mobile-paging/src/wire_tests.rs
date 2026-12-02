use serde_json::json;

use super::*;

fn names(count: usize) -> Vec<String> {
    (0..count).map(|n| format!("r{n}")).collect()
}

#[test]
fn fnv1a_matches_the_reference_vectors() {
    assert_eq!(fnv1a(b""), 0xcbf2_9ce4_8422_2325);
    assert_eq!(fnv1a(b"a"), 0xaf63_dc4c_8601_ec8c);
    assert_eq!(fnv1a(b"foobar"), 0x8594_4171_f739_67e8);
}

#[test]
fn ids_hash_is_fnv1a_over_lines() {
    assert_eq!(ids_hash([]), fnv1a(b""));
    assert_eq!(ids_hash(["a", "b"]), fnv1a(b"a\nb\n"));
    assert_ne!(ids_hash(["ab"]), ids_hash(["a", "b"]));
}

#[test]
fn digests_round_trip_as_sixteen_hex_digits() {
    let text = digest_text(fnv1a(b"row"));
    assert_eq!(text.len(), 16);
    assert_eq!(parse_digest(&text), Some(fnv1a(b"row")));
    assert_eq!(digest_text(1), "0000000000000001");
    for bad in ["", "xyz", "00000000000000000", "-1", "+1"] {
        assert_eq!(parse_digest(bad), None, "{bad:?}");
    }
}

#[test]
fn a_prefix_is_cut_into_runs_of_64_from_the_top() {
    let prefix = names(CHUNK_ROWS * 2 + 5);
    let chunks = chunks_of(&prefix);
    let sizes: Vec<usize> = chunks.iter().map(|chunk| chunk.rows).collect();
    assert_eq!(sizes, vec![CHUNK_ROWS, CHUNK_ROWS, 5]);
    assert_eq!(chunks[1].first, format!("r{CHUNK_ROWS}"));
    assert_eq!(chunks[2].last, format!("r{}", CHUNK_ROWS * 2 + 4));
    assert_eq!(chunks[0].hash, ids_hash(prefix[..CHUNK_ROWS].iter().map(String::as_str)));
    assert_eq!(chunks[2].wire(), json!([chunks[2].first, chunks[2].last, 5, digest_text(chunks[2].hash)]));
    assert!(chunks_of(&[]).is_empty());
}

#[test]
fn segments_parse_and_expand_against_the_held_prefix() {
    let held = names(CHUNK_ROWS * 3);
    let segments =
        parse_segments(&json!([{"c": [0, 0]}, {"ids": ["new"]}, {"c": [2, 2]}])).expect("segments");
    let prefix = expand(&held, &segments).expect("expand");
    let mut want = held[..CHUNK_ROWS].to_vec();
    want.push("new".into());
    want.extend_from_slice(&held[CHUNK_ROWS * 2..]);
    assert_eq!(prefix, want);
    // The last chunk may be short.
    let short = names(CHUNK_ROWS + 3);
    let prefix = expand(&short, &[Segment::Chunks { from: 0, to: 1 }]).expect("expand");
    assert_eq!(prefix, short);
    assert_eq!(expand(&short, &[]).expect("expand"), Vec::<String>::new());
}

#[test]
fn a_malformed_prefix_is_an_error() {
    for bad in [
        json!({"c": [0, 0]}),
        json!([{"c": [1, 0]}]),
        json!([{"c": [0]}]),
        json!([{"ids": [1]}]),
        json!([{"x": []}]),
    ] {
        assert!(parse_segments(&bad).is_err(), "{bad}");
    }
    let held = names(10);
    assert!(expand(&held, &[Segment::Chunks { from: 0, to: 1 }]).is_err());
}
