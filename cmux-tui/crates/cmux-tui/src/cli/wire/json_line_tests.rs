//! Every `--json` line is strict JSON (FEEDBACK 8): terminal output text
//! carries ESC, BEL, CR and NUL, and `jq` refuses a string holding them raw
//! ("control characters from U+0000 through U+001F must be escaped").

use serde_json::{Value, json};

use super::{encode_json_line, json_error_envelope};

/// Every C0 control, DEL and a C1 control, as `terminal.output_read` text
/// and as an error message could carry them.
fn hostile() -> String {
    let mut text: String = (0u8..0x20).map(char::from).collect();
    text.push('\u{7f}');
    text.push('\u{9b}');
    text.push_str("\u{1b}[31mred\u{1b}[0m\r\n\u{7}done");
    text
}

/// What `jq -e .` checks of a line: one strict JSON value, no raw control
/// byte before its final line feed.
fn assert_jq_strict(line: &[u8], expected: &Value) {
    let (body, end) = line.split_at(line.len() - 1);
    assert_eq!(end, b"\n", "a JSON line ends in one line feed");
    if let Some(raw) = body.iter().position(|byte| *byte < 0x20) {
        panic!("raw control byte {:#04x} at {raw}: {}", body[raw], String::from_utf8_lossy(body));
    }
    let parsed: Value = serde_json::from_slice(body).expect("strict JSON");
    assert_eq!(&parsed, expected, "the line does not round-trip");
}

#[test]
fn output_read_result_lines_escape_every_control_character() {
    let result = json!({
        "text": hostile(),
        "start_offset": "0",
        "next_offset": "42",
        "end_offset": "42",
        "complete": true,
        "snapshot": false,
    });
    let line = encode_json_line(&result).unwrap();
    assert_jq_strict(&line, &result);
    // Nested values and keys too (titles, cwd, extra maps).
    let nested = json!({"terminals": [{"title": hostile(), "extra": {hostile(): [hostile()]}}]});
    assert_jq_strict(&encode_json_line(&nested).unwrap(), &nested);
}

#[test]
fn error_lines_escape_every_control_character() {
    let error =
        json!({"code": "operation.failed", "message": hostile(), "details": {"reason": hostile()}});
    let envelope = json_error_envelope(&error);
    assert_jq_strict(&encode_json_line(&envelope).unwrap(), &envelope);
}

/// `jq` itself, when the runner has it: the same lines through `jq -e .`.
#[test]
fn jq_reads_the_lines_when_installed() {
    use std::io::Write as _;
    use std::process::{Command, Stdio};
    let Ok(mut jq) = Command::new("jq")
        .args(["-e", "."])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
    else {
        eprintln!("jq not installed; the strict parse above covers the lines");
        return;
    };
    let mut stdin = jq.stdin.take().unwrap();
    for value in [json!({"text": hostile()}), json!([hostile(), {"k": hostile()}])] {
        stdin.write_all(&encode_json_line(&value).unwrap()).unwrap();
    }
    drop(stdin);
    let out = jq.wait_with_output().unwrap();
    assert!(out.status.success(), "jq refused a line: {}", String::from_utf8_lossy(&out.stderr));
}
