use std::collections::BTreeMap;
use std::sync::atomic::{AtomicUsize, Ordering};

use super::super::local::{LocalFile, Source};
use super::hash_all;

static READS: AtomicUsize = AtomicUsize::new(0);

fn counted(file: &LocalFile) -> anyhow::Result<(String, u64)> {
    READS.fetch_add(1, Ordering::Relaxed);
    match &file.source {
        Source::Bytes(bytes) if bytes.is_empty() => anyhow::bail!("unreadable"),
        Source::Bytes(bytes) => {
            Ok((String::from_utf8_lossy(bytes).into_owned(), bytes.len() as u64))
        }
        _ => anyhow::bail!("not bytes"),
    }
}

fn bytes(text: &str) -> LocalFile {
    LocalFile { source: Source::Bytes(text.as_bytes().to_vec()), permissions: 0o644, id: None }
}

/// Each listed file is read once, on whichever thread, and its hash and size are found by its
/// path; one that cannot be read keeps its error for the push to fail at, and counts no bytes.
#[test]
fn every_file_is_hashed_once_and_found_by_its_path() {
    let mut files: BTreeMap<String, LocalFile> =
        (0..500).map(|n| (format!("f{n}"), bytes(&format!("body {n}")))).collect();
    files.insert("broken".to_owned(), bytes(""));
    let before = READS.load(Ordering::Relaxed);
    let mut hashed = hash_all(&files, counted);
    assert_eq!(READS.load(Ordering::Relaxed) - before, 501);
    for n in 0..500 {
        let body = format!("body {n}");
        assert_eq!(hashed.size(&format!("f{n}")), body.len() as u64);
        assert_eq!(
            hashed.take(&format!("f{n}")).unwrap().unwrap(),
            (body.clone(), body.len() as u64)
        );
    }
    assert_eq!(hashed.size("broken"), 0);
    assert!(hashed.take("broken").unwrap().is_err());
    assert!(hashed.take("f0").is_none(), "taken once");
}

/// The real hash: a file's SHA-256 and its length, from one read.
#[test]
fn a_hash_names_the_bytes_it_read() {
    let (sha, size) = super::super::hash_sized(&bytes("abc")).unwrap();
    assert_eq!(sha, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(size, 3);
}
