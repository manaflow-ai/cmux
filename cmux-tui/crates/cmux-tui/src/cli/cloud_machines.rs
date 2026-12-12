//! `cmux machine list` also lists the cmux Cloud machines the app knows.
//!
//! The daemon's machine catalog holds this machine and the routes the app
//! published (ids `machine_<hex>`); a Cloud machine is named by its Cloud id
//! (`vm-…`), which only the app's Cloud store has. So after the daemon
//! answers, the CLI asks the app's control socket for `cloud.machines` (a
//! main-actor read of the store, no network) and appends one row per Cloud
//! machine, marked `kind: "cloud"`. The daemon's rows stay as they were.
//! A connected Cloud machine's daemon is also in `--catalog` under its
//! `machine_<hex>` id; the app's row names that id (`machine_id`), so the
//! machine is listed once, as the daemon's row.
//!
//! With no app listening, the rows come from the session daemon instead
//! (`daemon_copy`): the Cloud app server it runs keeps the machine list it
//! last read, and answers it with no call, so `machine list` shows the Cloud
//! machines with the app closed. Those rows have no daemon link (`daemon:
//! "unknown"`), which only the app knows. An app that answers, a refusal
//! (Cloud turned off) included, is never second-guessed from the daemon.
//!
//! It fails open: with neither a readable app nor a daemon that has listed
//! the machines, the daemon's list prints alone and a note on stderr says the
//! Cloud machines are not in it. With no cmux app at all (a Linux or headless
//! host) and nothing listed, there are none to list and no note.

use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::mpsc;
use std::time::Duration;

use serde_json::{Map, Value, json};

use super::{GlobalArgs, OutputMode};

/// How long the best-effort `cloud.machines` read may take, from connect to
/// reply: a short main-actor read, so a slow app costs `machine list` at
/// most this.
const CLOUD_READ_TIMEOUT: Duration = Duration::from_secs(1);

/// The Cloud machines for `machine list`: the app's, or the session daemon's
/// copy when no app is listening; `None` when neither is around to ask
/// (nothing to add, and no note).
pub(super) fn read(global: &GlobalArgs) -> Option<Result<Vec<Value>, String>> {
    read_with(global, daemon_copy)
}

/// [`read`] with the daemon's copy read by `daemon` (tests name their own).
pub(super) fn read_with(
    global: &GlobalArgs,
    daemon: impl FnOnce(&GlobalArgs) -> Option<Vec<Value>>,
) -> Option<Result<Vec<Value>, String>> {
    let socket =
        (global.app_socket.is_some() || app_found()).then(|| super::app::socket_path(global));
    let app = socket.as_ref().map(|socket| socket.clone().and_then(read_by_deadline));
    if let Some(Ok(_)) = &app {
        return app;
    }
    // An app that is still listening answered for itself: a refusal or a slow
    // reply stands. Only an app that is not there is covered by the daemon.
    if let Some(Ok(socket)) = &socket
        && super::app::connect(socket).is_ok()
    {
        return app;
    }
    match daemon(global) {
        Some(rows) => Some(Ok(rows)),
        None => app,
    }
}

/// The Cloud machines the session daemon's Cloud app server holds, as
/// `cloud.machines` rows; `None` when the daemon cannot be asked by
/// [`CLOUD_READ_TIMEOUT`] or no whole listing has filled its copy (a partial
/// copy would read as machines gone: "stop having unreliable machines").
pub(super) fn daemon_copy(global: &GlobalArgs) -> Option<Vec<Value>> {
    let (socket, _) = super::wire::resolve_socket_with_origin(global).ok()?;
    let (sender, receiver) = mpsc::channel();
    std::thread::Builder::new()
        .name("cmux-cloud-machines-daemon".into())
        .spawn(move || {
            let _ = sender.send(daemon_reply(&socket));
        })
        .ok()?;
    daemon_rows(&receiver.recv_timeout(CLOUD_READ_TIMEOUT).ok()??)
}

/// The daemon's answer to `apps-run cmux/cloud cloud.machine.watch`: a read
/// of the app server's projection that calls nothing.
fn daemon_reply(socket: &std::path::Path) -> Option<Value> {
    use std::io::{BufRead, BufReader, Write};
    const ID: &str = "cloud-machines-1";
    let stream = UnixStream::connect(socket).ok()?;
    stream.set_read_timeout(Some(CLOUD_READ_TIMEOUT)).ok()?;
    stream.set_write_timeout(Some(CLOUD_READ_TIMEOUT)).ok()?;
    let request = json!({"id": ID, "cmd": "apps-run", "app": "cmux/cloud",
                         "op": "cloud.machine.watch", "args": {}});
    let mut writer = stream.try_clone().ok()?;
    writeln!(writer, "{request}").ok()?;
    for line in BufReader::new(stream).lines() {
        let Ok(value) = serde_json::from_str::<Value>(&line.ok()?) else { continue };
        if value["id"] == ID {
            return Some(value);
        }
    }
    None
}

/// `cloud.machines` rows from the daemon's `cloud.machine.watch` answer;
/// `None` unless it is a success whose copy a whole listing filled.
pub(super) fn daemon_rows(answer: &Value) -> Option<Vec<Value>> {
    let data = answer.get("data").filter(|_| answer["ok"] == true)?;
    if data["listed"] != true {
        return None;
    }
    let rows = data["machines"].as_array()?.iter().filter_map(|machine| {
        let id = machine.get("id").and_then(Value::as_str).filter(|id| !id.is_empty())?;
        let text = |key: &str| machine.get(key).and_then(Value::as_str).unwrap_or_default();
        Some(json!({"id": id, "title": text("name"), "status": text("status"),
                    "daemon": "unknown"}))
    });
    Some(rows.collect())
}

/// What the app's Cloud machine list says about one machine a command names. A list
/// that is not loaded, carries the app's `last_error`, or was not read at all says
/// nothing about a machine missing from it: that is `Unknown`, never "no such
/// machine" ("stop having unreliable machines"). A list never confirms a machine
/// gone; only the Cloud API's own record does (`confirmed_by: "cloud_api"`,
/// `cloud_start_chat::refusal`).
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Lookup<T> {
    /// The list has it.
    Present(T),
    /// A loaded, error-free list lacks it: the name matches no machine of this account.
    NotListed,
    /// The list cannot tell (why, for the person): retry once the app has read it.
    Unknown(String),
}

/// Why `listed` (a `cloud.machines` / `cloud list-machines --json` answer) cannot
/// say a machine is missing; `None` when it is loaded, has its rows, and no error.
pub(super) fn unread_why(listed: &Value) -> Option<String> {
    if listed.get("loaded") == Some(&Value::Bool(false)) {
        return Some("the cmux app has not loaded its Cloud machines yet".into());
    }
    if let Some(error) =
        listed.get("last_error").and_then(Value::as_str).map(str::trim).filter(|e| !e.is_empty())
    {
        return Some(format!("the cmux app's last Cloud machine read failed ({error})"));
    }
    listed
        .get("machines")
        .and_then(Value::as_array)
        .is_none()
        .then(|| "the cmux app's Cloud machine list has no rows to read".into())
}

/// The [`Lookup`] of a machine `found` (or not) in `listed`, an answer or why it
/// could not be read.
pub(super) fn lookup<T>(found: Option<T>, listed: Result<&Value, String>) -> Lookup<T> {
    match (found, listed) {
        (Some(found), _) => Lookup::Present(found),
        (None, Err(why)) => Lookup::Unknown(why),
        (None, Ok(listed)) => unread_why(listed).map_or(Lookup::NotListed, Lookup::Unknown),
    }
}

/// The daemon's `machine.list` result with `cloud` (a [`read`]) added, and a
/// note on stderr when it could not be read.
pub(super) fn apply(
    global: &GlobalArgs,
    result: Value,
    cloud: Result<Vec<Value>, String>,
) -> Value {
    let (merged, note) = merge_rows(result, cloud);
    if let Some(reason) = note
        && global.output != OutputMode::Quiet
    {
        let messages = &crate::localization::catalog().app_control;
        eprintln!("{}", messages.cloud_machines_unlisted.replace("{reason}", &reason));
    }
    merged
}

/// Whether this process belongs to a cmux app (an app terminal's
/// environment, or the app bundle around the executable).
pub(super) fn app_found() -> bool {
    let exe = std::env::current_exe().ok();
    crate::app_identity::AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref())
        .is_some()
}

/// The app's `cloud.machines` rows from `socket`, read on a helper thread
/// so the whole read (connect included, and a reply that trickles in) ends
/// by [`CLOUD_READ_TIMEOUT`]. A read still running then is left behind, and
/// the command's exit ends it.
pub(super) fn read_by_deadline(socket: PathBuf) -> Result<Vec<Value>, String> {
    reply_by_deadline(socket).map(|reply| rows_of(&reply))
}

/// The app's whole `cloud.machines` answer (`loaded`, `last_error` and its rows), read by
/// [`CLOUD_READ_TIMEOUT`] as [`read_by_deadline`] reads it: what a [`lookup`] needs.
pub(super) fn reply_by_deadline(socket: PathBuf) -> Result<Value, String> {
    let (sender, receiver) = mpsc::channel();
    std::thread::Builder::new()
        .name("cmux-cloud-machines".into())
        .spawn(move || {
            let cloud =
                super::app::connect(&socket).and_then(|mut stream| cloud_reply(&mut stream));
            let _ = sender.send(cloud);
        })
        .map_err(|error| error.to_string())?;
    receiver.recv_timeout(CLOUD_READ_TIMEOUT).unwrap_or_else(|_| {
        let messages = &crate::localization::catalog().app_control;
        Err(messages.timeout.replace("{seconds}", &CLOUD_READ_TIMEOUT.as_secs().to_string()))
    })
}

/// The app's `cloud.machines` rows, or why there are none to add. A reply
/// with no `machines` list is a failed read, not an empty one.
pub(super) fn cloud_machines(stream: &mut UnixStream) -> Result<Vec<Value>, String> {
    cloud_reply(stream).map(|reply| rows_of(&reply))
}

fn rows_of(reply: &Value) -> Vec<Value> {
    reply.get("machines").and_then(Value::as_array).cloned().unwrap_or_default()
}

/// The app's whole `cloud.machines` answer; one with no `machines` list is a failed read.
pub(super) fn cloud_reply(stream: &mut UnixStream) -> Result<Value, String> {
    match super::app::request(stream, "cloud.machines", json!({}), CLOUD_READ_TIMEOUT)? {
        Ok(reply) if reply.get("machines").and_then(Value::as_array).is_some() => Ok(reply),
        Ok(_) => {
            Err(crate::localization::catalog().app_control.cloud_machines_malformed.to_owned())
        }
        Err(error) => Err(error
            .get("message")
            .and_then(Value::as_str)
            .or_else(|| error.get("code").and_then(Value::as_str))
            .unwrap_or("the app refused cloud.machines")
            .to_owned()),
    }
}

/// `result` (the daemon's rows: an array, or `{"items": [...]}`) with one
/// row per Cloud machine appended, unless the daemon already lists it (its
/// Cloud `id`, or the `machine_id` its connected daemon has in `--catalog`);
/// the note's reason when the Cloud machines could not be read.
pub(super) fn merge_rows(
    mut result: Value,
    cloud: Result<Vec<Value>, String>,
) -> (Value, Option<String>) {
    let machines = match cloud {
        Ok(machines) => machines,
        Err(reason) => return (result, Some(reason)),
    };
    let rows = match &mut result {
        Value::Array(rows) => rows,
        Value::Object(object) => match object.get_mut("items") {
            Some(Value::Array(rows)) => rows,
            _ => return (result, None),
        },
        _ => return (result, None),
    };
    for machine in &machines {
        let Some(row) = cloud_row(machine) else { continue };
        let already = |key: &str| {
            row.get(key).is_some_and(|id| rows.iter().any(|listed| listed.get("id") == Some(id)))
        };
        if already("id") || already("machine_id") {
            continue;
        }
        rows.push(row);
    }
    (result, None)
}

/// One Cloud machine as a `machine list` row: the daemon rows' fields
/// (`id`, `name`, `origin`, `status`, `connectable`, `deleted`,
/// `recoverable`) plus `kind: "cloud"`, the `target` that names it to the
/// Cloud verbs (`--target machine:<id>`), its daemon link (`daemon`) and,
/// once its daemon has said, that daemon's machine id (`machine_id`).
fn cloud_row(machine: &Value) -> Option<Value> {
    let id = machine.get("id").and_then(Value::as_str).filter(|id| !id.is_empty())?;
    let text = |key: &str| machine.get(key).and_then(Value::as_str);
    let status = text("status").unwrap_or("unknown");
    let daemon = text("daemon").unwrap_or("disconnected");
    let mut row = Map::new();
    row.insert("id".into(), json!(id));
    row.insert("name".into(), json!(text("title").filter(|title| !title.is_empty()).unwrap_or(id)));
    row.insert("origin".into(), json!("cloud"));
    row.insert("kind".into(), json!("cloud"));
    row.insert("status".into(), json!(status));
    row.insert("connectable".into(), json!(daemon == "connected"));
    row.insert("deleted".into(), json!(status == "destroyed"));
    row.insert("recoverable".into(), json!(false));
    row.insert("target".into(), json!(format!("vm:{id}")));
    row.insert("daemon".into(), json!(daemon));
    if let Some(machine_id) = text("machine_id").filter(|machine_id| !machine_id.is_empty()) {
        row.insert("machine_id".into(), json!(machine_id));
    }
    Some(Value::Object(row))
}

#[cfg(test)]
mod tests;
