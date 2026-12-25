//! `cmux vm exec NAME -- CMD`: a paused VM is started first, and the command's output and exit code
//! are this command's.

use std::io::{IsTerminal, Write};

use serde_json::Value;

use super::super::{GlobalArgs, cloud_start_chat, vm_words, wire};

/// Starts the VM `id` when the list says it is paused, and says so on stderr before the wait: a running VM uses the
/// plan's machine time, so a person sees that it was woken. `Err` is the exit code of a start that failed; nothing runs.
pub(super) fn wake(global: &GlobalArgs, id: &str, listed: &Value) -> Result<(), i32> {
    // `cloud exec` runs as a step of this command, a second process that reads the list again. The start was this
    // command's: a list that still says paused must not start the VM a second time.
    if std::env::var_os(vm_words::STEP_ENV).is_some() {
        return Ok(());
    }
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let text = |row: &Value, key: &str| row.get(key).and_then(Value::as_str).map(str::to_owned);
    let Some(row) = rows.iter().find(|row| text(row, "machine_id").as_deref() == Some(id)) else {
        return Ok(());
    };
    if text(row, "status").as_deref() != Some("paused") {
        return Ok(());
    }
    let name = wire::sanitize_remote_text(&text(row, "title").unwrap_or_else(|| id.to_owned()));
    eprintln!("cmux: {name} is paused; starting it");
    // The caller's key is the command's, not this start's.
    let start = GlobalArgs { idempotency_key: None, ..global.clone() };
    let words = ["cloud", "resume-machine", "--target", &format!("machine:{id}")];
    cloud_start_chat::app_step(&start, &words.map(str::to_owned))
        .map(|_| ())
        .map_err(|error| wire::print_local_error(&error, global.output, 1))
}

/// `vm exec dev -- CMD` for a person: the command's stdout and stderr as it printed them, and its
/// exit code as this command's, as `ssh HOST CMD` does (`--json` keeps the app's
/// answer with `exit_code`, `stdout` and `stderr`).
pub(in crate::cli) fn exec_here(global: &GlobalArgs, action: &str, words: &[String]) -> i32 {
    let mut args: Vec<String> = action.split(' ').map(str::to_owned).collect();
    args.extend(words.iter().cloned());
    match cloud_start_chat::app_step(global, &args) {
        Ok(answer) => {
            let text = |key: &str| answer.get(key).and_then(Value::as_str).unwrap_or_default();
            put(text("stdout"), std::io::stdout());
            put(text("stderr"), std::io::stderr());
            let code = answer.get("exit_code").and_then(Value::as_i64).unwrap_or(1);
            i32::try_from(code).unwrap_or(1)
        }
        Err(error) => wire::print_local_error(&error, global.output, 1),
    }
}

/// A file or a pipe gets the VM's text as it is; no terminal controls from there reach this terminal.
fn put(text: &str, mut to: impl Write + IsTerminal) {
    let _ = if to.is_terminal() {
        to.write_all(wire::sanitize_remote_text(text).as_bytes())
    } else {
        to.write_all(text.as_bytes())
    };
    let _ = to.flush();
}
