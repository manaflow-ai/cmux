use super::*;

fn line(value: &serde_json::Value) -> Vec<u8> {
    let mut line = serde_json::to_vec(value).unwrap();
    line.push(b'\n');
    line
}

/// A line's long strings become references and expand back byte for byte: escapes, quotes and
/// backslashes inside them included, short strings and keys left as they are, a repeat one blob.
#[test]
fn a_packed_line_expands_back_byte_for_byte_and_a_repeat_is_one_blob() {
    let session = tempfile::tempdir().unwrap();
    let big = format!("a \"quoted\" \\ back\\slash\n{}", "z".repeat(BLOB_MIN));
    let raw = line(&serde_json::json!({
        "kind": "tool_call_update",
        "content": [{"text": big}, {"text": "short"}, {"data": big}],
        "other": "q".repeat(BLOB_MIN + 1),
    }));
    let mut packer = Packer::new(session.path(), 3);
    let packed = packer.pack(&raw, usize::MAX).unwrap().expect("long strings");
    assert!(packed.len() < 400, "{} bytes packed", packed.len());
    assert_eq!(packer.chunk.len(), 2, "the repeated string is one blob");
    let mut out = Vec::new();
    expand(&dir(session.path()), &packed, raw.len() as u64, &mut out).unwrap();
    assert_eq!(out, raw);
    // Two lines in one chunk expand together.
    let both = [packed.clone(), packed].concat();
    expand(&dir(session.path()), &both, 2 * raw.len() as u64, &mut out).unwrap();
    assert_eq!(out, [raw.clone(), raw].concat());
}

/// A line that holds a raw `MARK` byte, a string that does not end (a piece of a line), one with
/// nothing long, or one still too long once packed is never packed.
#[test]
fn a_line_that_cannot_be_packed_is_left_whole() {
    let session = tempfile::tempdir().unwrap();
    let mut packer = Packer::new(session.path(), 3);
    let long = "x".repeat(BLOB_MIN);
    let mut marked = line(&serde_json::json!({"a": long}));
    marked.insert(3, MARK);
    assert_eq!(packer.pack(&marked, usize::MAX).unwrap(), None);
    let piece = format!("{{\"a\":\"{long}");
    assert_eq!(packer.pack(piece.as_bytes(), usize::MAX).unwrap(), None);
    let small =
        line(&serde_json::json!({"a": "x".repeat(BLOB_MIN - 1), "b": "y".repeat(BLOB_MIN - 1)}));
    assert_eq!(packer.pack(&small, usize::MAX).unwrap(), None);
    let many = line(&serde_json::json!({"a": long, "rest": vec!["y".repeat(100); 100]}));
    assert_eq!(packer.pack(&many, 1000).unwrap(), None, "still past the bound packed");
    assert!(!dir(session.path()).exists(), "no blob written for a line left whole");
}

/// A blob that is gone, damaged or not its name's bytes is a clear error, never other text.
#[test]
fn a_missing_or_damaged_blob_is_a_clear_error() {
    let session = tempfile::tempdir().unwrap();
    let raw = line(&serde_json::json!({"a": "w".repeat(BLOB_MIN * 2)}));
    let mut packer = Packer::new(session.path(), 3);
    let packed = packer.pack(&raw, usize::MAX).unwrap().unwrap();
    let hash = packer.chunk.iter().next().unwrap().clone();
    let file = path(&dir(session.path()), &hash);
    let mut out = Vec::new();
    // Another blob's bytes under its name.
    let mut other = zstd::bulk::Compressor::new(3).unwrap();
    std::fs::write(&file, other.compress(b"not it").unwrap()).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let err = expand(&dir(session.path()), &packed, raw.len() as u64, &mut out).unwrap_err();
    assert!(err.to_string().contains("does not hash to its name"), "{err}");
    std::fs::remove_file(&file).unwrap();
    assert!(expand(&dir(session.path()), &packed, raw.len() as u64, &mut out).is_err());
    // A cut reference.
    let cut = &packed[..packed.len() - 40];
    assert!(expand(&dir(session.path()), cut, raw.len() as u64, &mut out).is_err());
}
