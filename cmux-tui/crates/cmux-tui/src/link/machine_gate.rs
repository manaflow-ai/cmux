//! One request to a cmux daemon's local socket, under a budget: `staged_update.rs` asks the
//! session daemon's `identify` with it. (The machine checks that once used this file went with
//! Cloud machines.)

use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

/// How long one request may take in all.
const REQUEST_BUDGET: Duration = Duration::from_secs(15);
/// The longest answer line read.
const MAX_ANSWER_BYTES: u64 = 1 << 20;
/// How many other lines (events, other answers) are read past before giving up.
const MAX_OTHER_ANSWERS: usize = 16;

/// One request on the daemon's socket: its `data`, or why not (the daemon's
/// `error_code: error`, or what went wrong reading it).
pub(crate) fn call(socket: &Path, mut request: Value) -> Result<Value, String> {
    let budget = REQUEST_BUDGET;
    let deadline = Instant::now() + budget;
    let stream = UnixStream::connect(socket).map_err(|e| format!("cannot connect: {e}"))?;
    stream.set_write_timeout(Some(budget)).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream);
    request.set("id", json!(1));
    let mut line = request.to_string();
    line.push('\n');
    reader
        .get_mut()
        .write_all(line.as_bytes())
        .map_err(|e| format!("cannot send the request: {e}"))?;
    for _ in 0..=MAX_OTHER_ANSWERS {
        let line = read_line(&mut reader, deadline, budget).map_err(|failure| failure.why)?;
        let answer: Value = serde_json::from_slice(&line).map_err(|e| e.to_string())?;
        if answer["id"] != json!(1) {
            continue;
        }
        if answer["ok"] == json!(true) {
            return Ok(answer["data"].clone());
        }
        let code = answer["error_code"].as_str().unwrap_or("refused");
        return Err(format!("{code}: {}", answer["error"].as_str().unwrap_or_default()));
    }
    Err("the daemon kept answering other requests".into())
}

/// Why [`read_line`] read no line.
struct ReadFailure {
    why: String,
}

/// One answer line, newline included; or why none came within `budget`
/// (ending at `deadline`): the time ran out, the daemon closed the
/// connection, or the line passed [`MAX_ANSWER_BYTES`].
fn read_line(
    reader: &mut BufReader<UnixStream>,
    deadline: Instant,
    budget: Duration,
) -> Result<Vec<u8>, ReadFailure> {
    let mut line = Vec::new();
    let failed = |why: String| ReadFailure { why };
    let timed_out = |line: &[u8]| {
        failed(format!(
            "the daemon did not answer within {} s ({} bytes of its answer arrived)",
            budget.as_secs(),
            line.len()
        ))
    };
    loop {
        let Some(left) = deadline.checked_duration_since(Instant::now()).filter(|l| !l.is_zero())
        else {
            return Err(timed_out(&line));
        };
        reader.get_ref().set_read_timeout(Some(left)).map_err(|e| failed(e.to_string()))?;
        let available = match reader.fill_buf() {
            Ok(available) => available,
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Err(timed_out(&line));
            }
            Err(error) => {
                return Err(ReadFailure {
                    why: format!(
                        "the connection to the daemon failed after {} bytes of its answer: {error}",
                        line.len()
                    ),
                });
            }
        };
        if available.is_empty() {
            return Err(ReadFailure {
                why: format!(
                    "the daemon closed the connection after {} bytes of its answer",
                    line.len()
                ),
            });
        }
        let (taken, done) = match available.iter().position(|byte| *byte == b'\n') {
            Some(end) => (end + 1, true),
            None => (available.len(), false),
        };
        line.extend_from_slice(available.get(..taken).unwrap_or(available));
        reader.consume(taken);
        if line.len() as u64 > MAX_ANSWER_BYTES + 1 {
            return Err(failed(format!(
                "the daemon's answer passed the {MAX_ANSWER_BYTES}-byte limit ({} bytes read)",
                line.len()
            )));
        }
        if done {
            return Ok(line);
        }
    }
}
