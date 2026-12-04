//! A chat's new machine made in an explicit configuration (`--environment`, `--provider`), and the wait
//! until the app lists it. Moved out of `cloud_start_chat.rs` unchanged.

use super::*;

/// The pause between reads of the app's machine list while a new machine is being made: the first comes after
/// [`CREATE_POLL_FIRST`], then each doubles up to this. A create can answer in about 4 s, so a flat 3 s poll
/// could add most of another 3 s to it.
const CREATE_POLL_PAUSE: Duration = Duration::from_secs(3);
const CREATE_POLL_FIRST: Duration = Duration::from_millis(500);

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
    let mut every = CREATE_POLL_FIRST;
    loop {
        if !deadline.is_bounded() || deadline.passed(runner) {
            return Err(pending());
        }
        let pause = deadline.bound(runner, every);
        every = (every * 2).min(CREATE_POLL_PAUSE);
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
    let configuration = if request.provider.is_some() {
        "--provider"
    } else if request.environment.is_some() {
        "--environment"
    } else {
        "--size"
    };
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
/// `--size`: a Cloud size ladder name (the composer's Cloud options, `link start-chat`'s `size`).
pub(in crate::cli) fn size_word(word: &str) -> Result<String, UsageError> {
    match word.trim() {
        size @ ("sm" | "md" | "lg" | "xl" | "2xl") => Ok(size.to_owned()),
        value => Err(UsageError::new(format!("--size {value:?}: use sm, md, lg, xl or 2xl"))),
    }
}

/// The `cloud new-machine --size` shape (`VCPUxGIB`) of a ladder size from [`size_word`]: the exact vCPUs and
/// memory the ladder names (cmux-platform `Sizes.ts`), so the server makes that shape.
pub(super) fn machine_shape(size: &str) -> Option<&'static str> {
    match size {
        "sm" => Some("2x4"),
        "md" => Some("4x8"),
        "lg" => Some("8x16"),
        "xl" => Some("16x32"),
        "2xl" => Some("32x64"),
        _ => None,
    }
}

/// `--snapshot ID` and `--team ID`: 1 to 128 ASCII letters, digits, `_`, `-` and `.`.
pub(in crate::cli) fn option_id(flag: &str, word: &str) -> Result<String, UsageError> {
    let word = word.trim();
    if (1..=128).contains(&word.len())
        && word.chars().all(|ch| ch.is_ascii_alphanumeric() || "_-.".contains(ch))
    {
        Ok(word.to_owned())
    } else {
        Err(UsageError::new(format!("{flag} {word:?}: an id (letters, digits, _, - and .)")))
    }
}

/// `--snapshot`: the chat's machine, a new one restored from the snapshot (`cloud restore-machine`, which asks the
/// person first when an agent runs it); its id. The restore names any listed machine as its context, as the
/// command asks with no Cloud workspace focused; the new machine does not depend on it. With no machine listed,
/// nothing runs: `cloud.snapshot.no_machine`.
pub(super) fn restored(
    runner: &mut dyn Runner,
    request: &Request,
    listed: &Value,
    progress: &mut Progress,
) -> Result<String, Outcome> {
    let Some(snapshot) = request.snapshot.as_deref() else {
        return Err(failed("usage.invalid", "no --snapshot to restore", json!({}), 2));
    };
    let mut args = words(&["cloud", "restore-machine", "--snapshot"]);
    args.push(snapshot.to_owned());
    let context = at(listed, "machines")
        .as_array()
        .into_iter()
        .flatten()
        .find_map(|row| at(row, "machine_id").as_str().map(str::to_owned));
    // `cloud restore-machine` needs a machine as its context; with none listed, it would fail with a usage error
    // that names no snapshot, so say what to do instead.
    let Some(context) = context else {
        return Err(failed(
            "cloud.snapshot.no_machine",
            format!(
                "snapshot {snapshot} needs one Cloud machine on the account to restore from: start a Cloud chat or machine first, then run this again"
            ),
            json!({"snapshot_id": snapshot}),
            1,
        ));
    };
    args.extend(["--target".to_owned(), format!("machine:{context}")]);
    if request.no_focus {
        args.push("--no-focus".to_owned());
    }
    args.push("--json".to_owned());
    let made =
        step_result(&runner.cmux(&args)).map_err(|error| start_refused(error, listed, request))?;
    let Some(id) = at(&made, "machine_id").as_str().map(str::to_owned) else {
        return Err(failed(
            "cloud.restore_failed",
            format!("the restore of snapshot {snapshot} answered no machine"),
            json!({"snapshot_id": snapshot, "app": made}),
            1,
        ));
    };
    progress.created = Some(id.clone());
    progress.made = Some(id.clone());
    progress.machine = Some(Machine::Target(id.clone()));
    Ok(id)
}

/// `--team`'s check of one `cloud list-machines` answer: the app's active team is that team, else nothing starts.
pub(super) fn on_team(request: &Request, listed: &Value) -> Result<(), Outcome> {
    let Some(want) = request.team.as_deref() else { return Ok(()) };
    let now =
        listed.pointer("/account/team_id").and_then(Value::as_str).filter(|team| !team.is_empty());
    if now == Some(want) {
        return Ok(());
    }
    Err(failed(
        "cloud.team_changed",
        format!(
            "the cmux app is on {}, not team {want}: switch teams in the app (Settings > Account), then run this again",
            now.map_or_else(|| "no team".to_owned(), |team| format!("team {team}"))
        ),
        json!({"team": want, "app_team": now}),
        1,
    ))
}

pub(super) fn provider_word(word: &str) -> Result<String, UsageError> {
    match word.trim() {
        "gcp" | "own-host" | "freestyle" => Ok(word.trim().to_owned()),
        value => {
            Err(UsageError::new(format!("--provider {value:?}: use gcp, own-host or freestyle")))
        }
    }
}
