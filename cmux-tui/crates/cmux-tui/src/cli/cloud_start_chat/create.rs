//! A chat's new machine made in an explicit configuration (`--environment`, `--provider`), and the wait
//! until the app lists it. Moved out of `cloud_start_chat.rs` unchanged.

use super::*;

/// The pause between reads of the app's machine list while a new machine is being made.
const CREATE_POLL_PAUSE: Duration = Duration::from_secs(3);

/// The machine a `cloud new-machine` answered `pending` for (`creation_id`), once the app lists it: its
/// create row leaves `creating` and a machine of the run's `name`, or else the one machine the first list
/// (`listed`) did not have, appears. Waits
/// only while the `--timeout` deadline has time left, each pause bounded by it; `pending` is the answer
/// when it runs out.
pub(super) fn await_created(
    runner: &mut dyn Runner,
    request: &Request,
    listed: &Value,
    created: &Value,
    name: &str,
    deadline: Deadline,
    pending: &dyn Fn() -> Outcome,
) -> Result<String, Outcome> {
    let ids = |list: &Value| -> Vec<String> {
        at(list, "machines")
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|row| at(row, "machine_id").as_str().map(str::to_owned))
            .collect()
    };
    let before = ids(listed);
    let creation = at(created, "creation_id").as_str();
    loop {
        if !deadline.is_bounded() || deadline.passed(runner) {
            return Err(pending());
        }
        let pause = deadline.bound(runner, CREATE_POLL_PAUSE);
        runner.pause(pause);
        if deadline.passed(runner) {
            return Err(pending());
        }
        let Ok(now) = step_result(&runner.cmux(&words(&["cloud", "list-machines", "--json"])))
        else {
            continue;
        };
        let row = at(&now, "creating")
            .as_array()
            .into_iter()
            .flatten()
            .find(|row| creation.is_some() && at(row, "creation_id").as_str() == creation);
        if let Some(row) = row {
            if at(row, "status").as_str() == Some("failed") {
                return Err(create_failed(request, created, row, &now));
            }
            continue;
        }
        // The run's own name, when the app lists it: that machine, whatever else appeared beside it; else the one
        // machine the first list did not have.
        let rows: Vec<&Value> = at(&now, "machines")
            .as_array()
            .into_iter()
            .flatten()
            .filter(|row| {
                at(row, "machine_id").as_str().is_some_and(|id| !before.iter().any(|b| b == id))
            })
            .collect();
        let found = match rows.iter().find(|row| at(row, "title").as_str() == Some(name)) {
            Some(row) => Some(*row),
            None => match rows.as_slice() {
                [row] => Some(*row),
                // The create row can leave the list a moment before its machine is listed: read again.
                [] => None,
                _ => return Err(pending()),
            },
        };
        let Some(row) = found else { continue };
        // A machine that failed is the create's failure, never the chat's machine.
        if at(row, "status").as_str() == Some("failed") {
            return Err(create_failed(request, created, row, &now));
        }
        if let Some(id) = at(row, "machine_id").as_str() {
            return Ok(id.to_owned());
        }
    }
}

/// `--environment`: the chat's machine, made first in that environment (`--name`'s name when no machine
/// has it yet); its id. A machine that exists already has its environment, so that is a usage error. The
/// name is made only on a list the app loaded (`loaded: false` lists no machines, which says nothing) with no
/// create of it on its way: one in flight answers pending, one that failed (it waits in cmux for Retry) is
/// refused, so a rerun or a second start never makes a second machine of that name.
pub(super) fn in_configuration(
    runner: &mut dyn Runner,
    request: &Request,
    listed: &Value,
    deadline: Deadline,
    progress: &mut Progress,
) -> Result<String, Outcome> {
    let machine = &request.machine;
    let configuration = if request.provider.is_some() { "--provider" } else { "--environment" };
    if matches!(machine, Machine::Target(_)) {
        return Err(failed(
            "usage.invalid",
            format!("{configuration} makes a new machine; use a new --name"),
            json!({}),
            2,
        ));
    }
    if let Machine::Named(name) = machine {
        if at(listed, "loaded").as_bool() == Some(false) {
            return Err(list_unread(
                runner,
                format!(
                    "the app has not loaded its Cloud machines yet, so no machine was made with {configuration}: \
                     one named {name} may exist already. Run this command again in a moment"
                ),
                json!({"machine_name": name, "list": "cmux cloud list-machines --json"}),
            ));
        }
        in_flight(listed, name)?;
        let mut rows = at(listed, "machines").as_array().into_iter().flatten();
        if rows.any(|row| at(row, "title").as_str() == Some(name.as_str())) {
            return Err(failed(
                "usage.invalid",
                format!(
                    "{configuration} makes a new machine, and {name} exists already: give a new --name, \
                     or leave out {configuration}"
                ),
                json!({"machine_name": name}),
                2,
            ));
        }
    }
    let name = match machine {
        Machine::Named(name) => Some(name.as_str()),
        _ => None,
    };
    new_machine(runner, request, listed, name, request.environment.as_deref(), deadline, progress)
}

/// `--provider` is deliberately a closed choice: the platform's start-chat providers are
/// `gcp`, `own-host`, and `freestyle`; passing another value would otherwise silently select the default.
pub(super) fn provider_word(word: &str) -> Result<String, UsageError> {
    match word.trim() {
        "gcp" | "own-host" | "freestyle" => Ok(word.trim().to_owned()),
        value => {
            Err(UsageError::new(format!("--provider {value:?}: use gcp, own-host or freestyle")))
        }
    }
}
