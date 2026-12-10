use super::*;

/// A scratch folder, removed at the end of the test.
struct TempHome(PathBuf);

impl TempHome {
    fn new() -> Self {
        let nanos =
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let dir =
            std::env::temp_dir().join(format!("cmux-agy-model-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempHome {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A protobuf varint.
fn varint(mut value: usize) -> Vec<u8> {
    let mut bytes = Vec::new();
    while value >= 0x80 {
        bytes.push(u8::try_from(value & 0x7f).unwrap() | 0x80);
        value >>= 7;
    }
    bytes.push(u8::try_from(value).unwrap());
    bytes
}

/// One protobuf length-delimited field: key `number`, wire type 2.
fn field(number: usize, value: &[u8]) -> Vec<u8> {
    let mut bytes = varint((number << 3) | 2);
    bytes.extend(varint(value.len()));
    bytes.extend_from_slice(value);
    bytes
}

/// A `gen_metadata` row the way agy writes one: message 1 holds the model id
/// (field 19), a varint and the label (field 21) among other fields; message
/// 3 holds the request's model id (field 28).
fn row(label: &str) -> Vec<u8> {
    let mut inner = field(19, b"gemini-4-neon");
    inner.extend([0xa0, 0x01, 0x05]); // field 20, varint 5
    inner.extend(field(21, label.as_bytes()));
    let mut row = vec![0x08, 0x2a]; // field 1 as a varint first: skipped
    row.extend(field(1, &inner));
    row.extend(field(3, &field(28, b"gemini-4-neon-high")));
    row
}

#[test]
fn agy_row_label_is_field_1_21() {
    assert_eq!(label(&row("Gemini 4 Neon (High)")).as_deref(), Some("Gemini 4 Neon (High)"));
}

#[test]
fn agy_row_that_does_not_parse_has_no_label() {
    assert_eq!(label(&[]), None);
    assert_eq!(label(&[0x0a, 0x7f, 0x01]), None, "a length past the end");
    assert_eq!(label(&[0x0b]), None, "wire type 3 (group) is not read");
    let mut bad = row("Gemini 4 Neon (High)");
    bad.truncate(bad.len() - 3);
    assert_eq!(label(&bad), None, "a truncated row");
    assert_eq!(label(&row("")), None, "an empty label");
    assert_eq!(label(&row("--settings")), None, "a label that reads as a flag");
    assert_eq!(label(&row("Gemini\n4")), None, "a control character");
}

#[cfg(unix)]
#[test]
fn agy_last_model_reads_the_newest_turn_of_the_conversation_file() {
    let home = TempHome::new();
    let db = conversation_db(home.path(), "c1");
    std::fs::create_dir_all(db.parent().unwrap()).unwrap();
    let connection = rusqlite::Connection::open(&db).unwrap();
    connection
        .execute_batch("CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0);")
        .unwrap();
    for (idx, label) in [
        (0, "Gemini 4 Neon (Medium)"),
        (2, "Gemini 4 Neon (High)"),
        (1, "Claude Opus 5.5 (Medium)"),
    ] {
        connection
            .execute(
                "INSERT INTO gen_metadata (idx, data) VALUES (?1, ?2)",
                rusqlite::params![idx, row(label)],
            )
            .unwrap();
    }
    // A newer row that does not parse does not hide the last good one.
    connection
        .execute(
            "INSERT INTO gen_metadata (idx, data) VALUES (3, ?1)",
            rusqlite::params![vec![0x0bu8]],
        )
        .unwrap();
    drop(connection);
    assert_eq!(last_model(&db).as_deref(), Some("Gemini 4 Neon (High)"));
    assert_eq!(last_model(&conversation_db(home.path(), "missing")), None);
}

#[cfg(unix)]
#[test]
fn agy_last_model_is_none_for_a_file_of_another_schema() {
    let home = TempHome::new();
    let db = home.path().join("other.db");
    rusqlite::Connection::open(&db)
        .unwrap()
        .execute_batch("CREATE TABLE steps (idx integer);")
        .unwrap();
    assert_eq!(last_model(&db), None);
    std::fs::write(home.path().join("text.db"), "not sqlite").unwrap();
    assert_eq!(last_model(&home.path().join("text.db")), None);
}
