//! What `cmux vm status NAME` prints for a person.

use serde_json::Value;

use super::super::GlobalArgs;

/// `vm status dev` for a person: a line per fact instead of the answer's field names.
pub(super) fn print_status(
    global: &GlobalArgs,
    action: &str,
    words: &[String],
    listed: &Value,
) -> i32 {
    let mut args: Vec<String> = action.split(' ').map(str::to_owned).collect();
    args.extend(words.iter().cloned());
    match super::super::cloud_start_chat::app_step(global, &args) {
        Ok(answer) => {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |since| i64::try_from(since.as_secs()).unwrap_or(0));
            print!("{}", super::super::vm_words::respell(&status_lines(&answer, listed, now)));
            0
        }
        Err(error) => super::super::wire::print_local_error(&error, global.output, 1),
    }
}

/// The app's `machine-status` answer as those lines; a fact it does not have has no line. The team
/// comes from the VM's row in the list, and only a shared team's VM has one.
pub(super) fn status_lines(answer: &Value, listed: &Value, now: i64) -> String {
    let text = |from: &Value, key: &str| {
        let text = from.get(key).and_then(Value::as_str).filter(|text| !text.is_empty())?;
        Some(super::super::wire::sanitize_remote_text(text))
    };
    let number = |key: &str| answer.get(key).and_then(Value::as_f64);
    let id = text(answer, "machine_id");
    let row = listed
        .get("machines")
        .and_then(Value::as_array)
        .and_then(|rows| rows.iter().find(|row| text(row, "machine_id") == id));
    let memory = number("memory_used_mb")
        .zip(number("memory_total_mb"))
        .map(|(used, total)| format!("{used:.0} of {total:.0} MB"));
    let error = answer.get("error").and_then(|error| text(error, "message"));
    let facts = [
        ("Name", text(answer, "title")),
        ("ID", id.map(|id| format!("vm:{id}"))),
        ("Team", row.and_then(|row| text(row, "team"))),
        ("State", text(answer, "state").or_else(|| text(answer, "status"))),
        ("Awake", answer.get("awake").and_then(|why| super::awake::line(why, now))),
        ("CPUs", number("cpus").map(|cpus| format!("{cpus:.0}"))),
        ("Memory", memory),
        ("Disk", answer.get("disk").map(|disk| super::disk_cell(Some(disk)))),
        ("Address", text(answer, "address")),
        ("Last change failed", error),
    ];
    let known: Vec<(&str, String)> =
        facts.into_iter().filter_map(|(name, fact)| Some((name, fact?))).collect();
    let width = known.iter().map(|(name, _)| name.len()).max().unwrap_or(0);
    known.iter().map(|(name, fact)| format!("{name:<width$}  {fact}\n")).collect()
}
