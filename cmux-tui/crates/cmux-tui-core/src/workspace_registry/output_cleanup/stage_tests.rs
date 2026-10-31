//! Phase A keeps every non-output record of a sealed segment, whatever its
//! segment kind map says: a legacy kind backfill killed partway leaves a
//! mixed segment listed as output only, and nothing later tells it apart.

use std::io::Write as _;

use sha2::{Digest, Sha256};

use super::*;

#[test]
fn a_mixed_segment_listed_as_output_only_keeps_its_other_records() {
    let source = Connection::open_in_memory().unwrap();
    source
        .execute_batch(
            "CREATE TABLE journal_segments(
               segment_id TEXT PRIMARY KEY, codec TEXT, content BLOB,
               uncompressed_bytes INTEGER, sha256 BLOB, actors_json TEXT);
             CREATE TABLE journal_segment_kinds(segment_id TEXT, kind TEXT);",
        )
        .unwrap();
    let json = br#"[{"sequence":1,"kind":"terminal.output","payload":{"data":"aGk="}},{"sequence":2,"kind":"terminal.title","payload":{"title":"build"}}]"#;
    let mut encoder =
        flate2::GzBuilder::new().mtime(0).write(Vec::new(), flate2::Compression::fast());
    encoder.write_all(json).unwrap();
    source
        .execute(
            "INSERT INTO journal_segments VALUES('mixed', 'gzip-json-v1', ?1, ?2, ?3, NULL)",
            params![
                encoder.finish().unwrap(),
                i64::try_from(json.len()).unwrap(),
                Sha256::digest(json).as_slice()
            ],
        )
        .unwrap();
    // The backfill was killed after its first kind row for this segment.
    source.execute("INSERT INTO journal_segment_kinds VALUES('mixed', ?1)", [OUTPUT_KIND]).unwrap();

    let kept = kept_segment_records(&source, "mixed", 1, 2, 2).unwrap();
    let kept: Vec<(u64, &str)> = kept.iter().map(|record| (record.0, record.1.as_str())).collect();
    assert_eq!(kept, vec![(2, "terminal.title")], "the title record is not output");
}
