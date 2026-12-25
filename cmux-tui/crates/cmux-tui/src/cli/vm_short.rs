//! `cmux vm ls|status|pause|shutdown|resume|rm|resize|fork|rename|exec|ssh|move [NAME|ID]`: the short Cloud VM verbs
//! (Leo's CLI walkthrough, 2026-11-07, cmuxterm-hq#7487). A VM is named by its id or its one
//! title, or not at all when you have one VM, instead of `--target machine:ID`. Each runs the
//! app's Cloud verb (`pause-machine --target machine:ID`, ...), so the app's answers, refusals
//! and confirmations are unchanged; the long spellings keep working. `cmux cloud`, the old name
//! of `vm`, takes the same short verbs (no `cloud` verb has one of their names).
//!
//! Leo, 2026-11-10: "We need to keep cleaning up the cli commands so they're nice to type and
//! intuitive and ergonomic and go with best practices". So `vm exec dev -- uname -a` (was `vm exec
//! --target machine:ID --command 'uname -a'`), `vm ssh dev` and `vm move dev` name the VM the same
//! way; `vm ls` prints a table for a person (the app's answer stays the `--json` shape); and `vm rm
//! dev` asks `[y/N]` at a terminal, `--yes`/`-y` skips the question (`--confirm` still works, with a
//! one-line rename note): only the destructive verb asks.
//!
//! With no cmux app here (CI, a headless agent) nothing changes: `vm pause|resume|rm|fork|ls`
//! stay the VM API's verbs (vm.rs). A name the app does not list that looks like a VM API id
//! (`vm_…`) goes there too.

#[cfg(test)]
mod tests;

use serde_json::{Value, json};

use super::GlobalArgs;

/// Each short verb and the app's Cloud verb it runs (`cli_invoked_actions` checks each is a
/// CLI action of the catalog).
pub(super) const VERBS: &[(&str, &str)] = &[
    ("ls", "list-machines"),
    ("list", "list-machines"),
    ("status", "machine-status"),
    ("pause", "pause-machine"),
    // Leo, 2026-11-08: "how would I be able to shut it down?" `shutdown` is `pause` (the disk and
    // memory stay; `rm` deletes). Not `stop`: the VM API's `vm stop` is its own verb (vm.rs).
    ("shutdown", "pause-machine"),
    ("resume", "resume-machine"),
    ("rm", "kill-machine"),
    ("resize", "resize-machine"),
    ("fork", "fork-machine"),
    ("rename", "rename-machine"),
    // The VM by name, not `--target machine:ID`: `vm exec dev -- uname -a`, `vm ssh dev`, `vm move
    // dev` (the chat tab you are in goes to dev).
    ("exec", "exec"),
    ("ssh", "ssh"),
    ("move", "move"),
];

/// The app's Cloud verb a short verb runs (`pause` → `pause-machine`), for its `--help`.
pub(super) fn long_verb(short: &str) -> Option<&'static str> {
    VERBS.iter().find(|(name, _)| *name == short).map(|(_, long)| *long)
}

/// The short verbs the VM API (vm.rs) also has: with no signed-in app to answer, they go there.
pub(super) const API_VERBS: &[&str] =
    &["ls", "list", "pause", "shutdown", "resume", "rm", "fork", "exec"];

/// Options only the VM API reads (its issuer, team and page size): a short verb with one goes
/// there, app or not.
const API_OPTIONS: &[&str] = &["--team", "--base-url", "--config", "--limit"];

/// The verbs' flags that take the next word as their value.
const TAKES_VALUE: &[&str] = &[
    "--target",
    "--size",
    "--name",
    "--minutes",
    "--command",
    "--machine",
    "--path",
    "--timeout-ms",
    "--arg",
];

/// What to run next when a short verb names no VM it can find.
const LIST: &str = "cmux vm ls";

/// A short verb's words.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Short {
    /// The app's Cloud verb.
    pub(super) cloud_verb: &'static str,
    /// The VM named by position (`cmux vm pause dev`).
    pub(super) named: Option<String>,
    /// `--target` was given: the words already name the VM.
    pub(super) targeted: bool,
    /// The words after the verb, without `named`.
    pub(super) tail: Vec<String>,
    /// The VM API has this verb too ([`API_VERBS`]).
    pub(super) api_verb: bool,
    /// `exec`'s command: the words after the VM's name (or after `--`), shell-quoted when there
    /// are several (vm_exec_input.rs).
    pub(super) command: Vec<String>,
    /// `exec`'s `--stdin` or `--no-stdin`: whether what is piped in reaches the command.
    pub(super) stdin: super::vm_exec_input::StdinMode,
}

/// `Some` for `vm VERB …` (or `cloud VERB …`) with a short verb, no help flag and at most one
/// name.
pub(super) fn parse(command: &[String]) -> Option<Short> {
    let [scope, verb, rest @ ..] = command else { return None };
    if scope != "vm" && scope != "cloud" {
        return None;
    }
    let cloud_verb = VERBS.iter().find(|(short, _)| short == verb).map(|(_, cloud)| *cloud)?;
    let api_only = |word: &String| {
        API_OPTIONS.iter().any(|option| {
            word == option || word.strip_prefix(option).is_some_and(|rest| rest.starts_with('='))
        })
    };
    if rest.iter().take_while(|word| *word != "--").any(api_only) {
        return None;
    }
    let exec = cloud_verb == "exec";
    let mut named = None;
    let mut targeted = false;
    let mut tail = Vec::new();
    let mut command = Vec::new();
    let mut value_next = false;
    let mut passthrough = false;
    // `--name` given (as a flag or as rename's second word): a third word is no rename.
    let mut renamed = rest.iter().any(|word| word == "--name" || word.starts_with("--name="));
    let mut stdin = super::vm_exec_input::StdinMode::Auto;
    for word in rest {
        if passthrough && exec {
            command.push(word.clone());
            continue;
        }
        if passthrough || value_next {
            value_next = false;
            tail.push(word.clone());
            continue;
        }
        if word == "--" {
            passthrough = true;
            if exec {
                continue;
            }
        } else if word == "-h" || word == "--help" {
            return None;
        } else if exec && (word == "--stdin" || word == "--no-stdin") {
            stdin = if word == "--stdin" {
                super::vm_exec_input::StdinMode::On
            } else {
                super::vm_exec_input::StdinMode::Off
            };
            continue;
        } else if word == "--target" || word.starts_with("--target=") {
            targeted = true;
            value_next = word == "--target";
        } else if TAKES_VALUE.contains(&word.as_str()) {
            value_next = true;
        } else if !word.starts_with('-') {
            if named.is_some() || targeted {
                // `vm exec dev uname -a`: the command, unquoted, after the name.
                if exec {
                    command.push(word.clone());
                    passthrough = true;
                    continue;
                }
                // `vm rename OLD NEW`: the new name after the VM's, as `--name NEW`. Before, the
                // second word sent the whole line to the app as an unknown action, which printed
                // only `usage: cmux cloud <action>`.
                if cloud_verb == "rename-machine" && !renamed {
                    tail.extend(["--name".to_owned(), word.clone()]);
                    renamed = true;
                    continue;
                }
                return None;
            }
            named = Some(word.clone());
            continue;
        }
        tail.push(word.clone());
    }
    Some(Short {
        cloud_verb,
        named,
        targeted,
        tail,
        api_verb: API_VERBS.contains(&verb.as_str()),
        command,
        stdin,
    })
}

/// Which VM a short verb runs on, from the app's `cloud list-machines` answer.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Resolved {
    /// The VM's machine id.
    Id(String),
    /// A name the app does not list that looks like a VM API id: the VM API takes it.
    VmApi,
    /// A refusal, with what to run next.
    Refused(Value),
}

/// The app has not loaded its VM list yet (`loaded: false`): a retryable refusal, so no caller
/// reads its empty list as "you have none".
pub(super) fn not_loaded(listed: &Value) -> Option<Value> {
    (listed.get("loaded") == Some(&Value::Bool(false))).then(|| {
        retryable(refusal(
            "cloud.not_loaded",
            "the cmux app has not loaded your Cloud VMs yet",
            "run this command again in a moment",
            json!({}),
        ))
    })
}

pub(super) fn resolve(named: Option<&str>, listed: &Value) -> Resolved {
    // Not loaded yet, the app lists no VMs: say to retry, never that you have none or that a
    // `vm_…` id is the VM API's.
    if let Some(error) = not_loaded(listed) {
        return Resolved::Refused(error);
    }
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    // A VM the app is still making (`creating`, not failed): you have it, it is not listed yet.
    let making = listed.get("creating").and_then(Value::as_array).is_some_and(|rows| {
        rows.iter().any(|row| row.get("status").and_then(Value::as_str) != Some("failed"))
    });
    let text = |row: &Value, key: &str| row.get(key).and_then(Value::as_str).map(str::to_owned);
    let titles: Vec<String> = rows.iter().filter_map(|row| text(row, "title")).collect();
    let Some(named) = named else {
        return match rows {
            [only] => {
                text(only, "machine_id").map_or_else(|| refused_unknown("", &titles), Resolved::Id)
            }
            [] if making => Resolved::Refused(retryable(refusal(
                "cloud.vm_starting",
                "your Cloud VM is still being made",
                LIST,
                json!({}),
            ))),
            [] => Resolved::Refused(refusal(
                "cloud.no_machines",
                "you have no Cloud VMs",
                "cmux vm new",
                json!({}),
            )),
            _ => Resolved::Refused(refusal(
                "cloud.which_machine",
                &format!("you have {} Cloud VMs; name one: {}", rows.len(), titles.join(", ")),
                LIST,
                json!({"names": titles}),
            )),
        };
    };
    let id = super::vm_words::bare_id(named);
    if rows.iter().any(|row| text(row, "machine_id").as_deref() == Some(id)) {
        return Resolved::Id(id.to_owned());
    }
    let titled: Vec<String> = rows
        .iter()
        .filter(|row| text(row, "title").as_deref() == Some(named))
        .filter_map(|row| text(row, "machine_id"))
        .collect();
    if titled.is_empty()
        && let Some(refused) = being_made(named, listed)
    {
        return refused;
    }
    match titled.as_slice() {
        [only] => Resolved::Id(only.clone()),
        [] if id.starts_with("vm_") => Resolved::VmApi,
        [] => refused_unknown(named, &titles),
        several => Resolved::Refused(refusal(
            "cloud.ambiguous_machine",
            &format!("{} Cloud VMs are named {named}; name one by its id", several.len()),
            LIST,
            json!({"name": named, "ids": several}),
        )),
    }
}

/// A VM the app is still making, or failed to make, under the name `named` (`cmux vm new dev`,
/// then `cmux vm pause dev`): a retry while it is made, its reason once it failed, never "no
/// Cloud VM of yours has the name" (lifecycle p4 R2).
fn being_made(named: &str, listed: &Value) -> Option<Resolved> {
    let rows = listed.get("creating").and_then(Value::as_array)?;
    let mine: Vec<&Value> =
        rows.iter().filter(|row| row.get("name").and_then(Value::as_str) == Some(named)).collect();
    if mine.iter().any(|row| row.get("status").and_then(Value::as_str) != Some("failed")) {
        return Some(Resolved::Refused(retryable(refusal(
            "cloud.vm_starting",
            &format!("your Cloud VM {named} is still being made"),
            LIST,
            json!({"name": named}),
        ))));
    }
    let failed = mine.first()?;
    let reason = failed.get("reason").and_then(Value::as_str).unwrap_or("no reason was given");
    Some(Resolved::Refused(refusal(
        "cloud.create_failed",
        &format!("making your Cloud VM {named} failed: {reason}"),
        "cmux vm new",
        json!({"name": named, "reason": reason}),
    )))
}

fn refused_unknown(named: &str, titles: &[String]) -> Resolved {
    Resolved::Refused(refusal(
        "cloud.unknown_machine",
        &format!("no Cloud VM of yours has the id or name {named}"),
        LIST,
        json!({"name": named, "names": titles}),
    ))
}

/// Why `short`'s words do not make a command, if they do not: a VM named two ways, or a name
/// given to `ls`, which lists every VM.
pub(super) fn misuse(short: &Short) -> Option<&'static str> {
    match (short.named.is_some(), short.targeted, short.cloud_verb) {
        (true, true, _) => Some("name the VM by position or with --target, not both"),
        (true, _, "list-machines") => Some("`cmux vm ls` lists every VM; it takes no name"),
        _ => None,
    }
}

/// `vm pause --all` (or `shutdown --all`): a mass pause, which only the app runs.
pub(super) fn pause_all_requested(short: &Short) -> bool {
    short.cloud_verb == "pause-machine" && short.tail.iter().any(|word| word == "--all")
}

/// `vm pause --all` with any other word (`--all --minutes 15`): refused, so a mass pause never
/// runs with a flag it quietly drops.
pub(super) fn pause_all_misuse(short: &Short) -> Option<String> {
    if short.cloud_verb != "pause-machine" || !short.tail.iter().any(|word| word == "--all") {
        return None;
    }
    let extra = short.tail.iter().find(|word| word.as_str() != "--all")?;
    Some(format!("`--all` pauses every VM; it takes no `{extra}`"))
}

/// `error`, marked retryable.
fn retryable(mut error: Value) -> Value {
    if let Some(map) = error.as_object_mut() {
        map.insert("retryable".to_owned(), json!(true));
    }
    error
}

/// A refusal whose message and `details.next` say what to run next.
fn refusal(code: &str, message: &str, next: &str, mut details: Value) -> Value {
    if let Some(map) = details.as_object_mut() {
        map.insert("next".to_owned(), json!(next));
    }
    json!({"code": code, "message": format!("{message}; run `{next}`"), "details": details,
           "retryable": false})
}

/// The app's `cloud list-machines` answer (`read`) when the app can run `short`: it answers only
/// when it lists your VMs. Else `Err(None)` for a verb the VM API has, which goes there, when
/// `api_credential` says the VM API has a key to reach the VM with (CMUX_VM_API_KEY, its config,
/// a stored token); `Err(Some(refusal))` for one it has not, or with no key: the app's own error.
///
/// 2026-12-06 (a1184): a `cmux vm exec` whose app read failed ("Couldn't reach cmux Cloud") went to
/// the VM API with no key and printed only "no API key: run `cmux vm token create`", which hid the
/// app's error behind a fix that does not apply (the app, signed in, was what ran these verbs).
pub(super) fn app_list(
    short: &Short,
    read: Result<Value, Value>,
    api_credential: bool,
) -> Result<Value, Option<Value>> {
    match read {
        Ok(listed) if listed.pointer("/account/signed_in") != Some(&Value::Bool(false)) => {
            Ok(listed)
        }
        _ if short.api_verb && api_credential => Err(None),
        Ok(_) => {
            Err(Some(refusal("cloud.signed_out", "cmux is signed out", "cmux login", json!({}))))
        }
        Err(error) => Err(Some(error)),
    }
}

/// The app's words for `short` on machine `id`: `--target machine:ID` (`move` names its VM with
/// `--machine`), the rest as typed, `exec`'s command as its `--command`, and `--yes`/`-y` as the
/// app's `--confirm`.
pub(super) fn cloud_words(short: &Short, id: Option<&str>) -> Vec<String> {
    let mut words = Vec::new();
    if let Some(id) = id {
        let flag = if short.cloud_verb == "move" { "--machine" } else { "--target" };
        words.extend([flag.to_owned(), format!("machine:{id}")]);
    }
    words.extend(super::vm::yes_words(short.cloud_verb, &short.tail));
    if !short.command.is_empty() {
        words.extend(["--command".to_owned(), super::vm_exec_input::join_command(&short.command)]);
    }
    words
}

/// `vm move --machine vm:ID`: the global scan took `--machine`, the VM to move to. It names the
/// VM; with `--target` (the chat tab to move) it goes back as the app's `--machine machine:ID`.
pub(super) fn restore_machine(short: &mut Short, machine: Option<String>) {
    let Some(machine) = machine else { return };
    let id = super::vm_words::bare_id(&machine).to_owned();
    if short.named.is_none() && !short.targeted {
        short.named = Some(id);
    } else {
        short.tail.extend(["--machine".to_owned(), format!("machine:{id}")]);
    }
}

/// Whether `short` already says yes to a delete: `--yes`, `-y`, or the old `--confirm`.
pub(super) fn confirmed(short: &Short) -> bool {
    short.tail.iter().any(|word| matches!(word.as_str(), "--yes" | "-y" | "--confirm"))
}

/// The one-line note for the old `--confirm`: `--yes` replaced it (every `cmux` delete takes
/// `--yes`, as `settings set` and the VM API's `vm rm` do).
pub(super) const CONFIRM_NOTE: &str = "cmux: `--confirm` is now `--yes` (or `-y`); both work.";

/// The people-facing table `cmux vm ls` prints from the app's `list-machines` answer: one row per
/// VM (and per VM still being made), its name first because that is what the verbs take. TEAM is
/// there only when the VMs are in more than one team.
pub(super) fn table(listed: &Value) -> String {
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let creating = listed.get("creating").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    // A VM's name is a person's words (a teammate's VM too): no control characters reach the
    // terminal.
    let text = |row: &Value, key: &str| {
        let text =
            row.get(key).and_then(Value::as_str).filter(|text| !text.is_empty()).unwrap_or("-");
        super::wire::sanitize_remote_text(text)
    };
    let team = |row: &Value| {
        if row.get("team").is_some() { text(row, "team") } else { "personal".to_owned() }
    };
    let teams: Vec<String> = rows.iter().map(team).collect();
    let by_team = teams.iter().any(|name| Some(name) != teams.first());
    let mut lines: Vec<Vec<String>> = rows
        .iter()
        .map(|row| {
            let created = text(row, "created_at");
            vec![
                text(row, "title"),
                format!("vm:{}", text(row, "machine_id")),
                text(row, "status"),
                created.get(..10).unwrap_or(&created).to_owned(),
                disk_cell(row.get("disk")),
            ]
        })
        .collect();
    lines.extend(creating.iter().map(|row| {
        // The app names a VM being made `name` (a listed VM's is `title`).
        vec![text(row, "name"), "-".to_owned(), text(row, "status"), "-".to_owned(), "-".to_owned()]
    }));
    if by_team {
        // A VM still being made is in the personal team, where the app makes its VMs.
        let cells = teams.into_iter().chain(std::iter::repeat("personal".to_owned()));
        for (line, name) in lines.iter_mut().zip(cells) {
            line.insert(2, name);
        }
    }
    if lines.is_empty() && listed.get("loaded").and_then(Value::as_bool) == Some(false) {
        return "The VM list has not loaded yet; run `cmux vm ls` again in a moment.\n".to_owned();
    }
    if lines.is_empty() {
        return "No Cloud VMs. Make one: cmux vm new (or cmux chat --on vm:new 'PROMPT')\n"
            .to_owned();
    }
    let mut heads = vec!["NAME", "ID", "STATUS", "CREATED", "DISK"];
    if by_team {
        heads.insert(2, "TEAM");
    }
    let columns = heads.len();
    lines.insert(0, heads.into_iter().map(str::to_owned).collect());
    let widths: Vec<usize> = (0..columns)
        .map(|column| {
            lines
                .iter()
                .map(|line| line.get(column).map_or(0, |cell| cell.chars().count()))
                .max()
                .unwrap_or(0)
        })
        .collect();
    let mut out = String::new();
    for line in &lines {
        let cells: Vec<String> =
            line.iter().zip(&widths).map(|(cell, width)| format!("{cell:<width$}")).collect();
        out.push_str(cells.join("  ").trim_end());
        out.push('\n');
    }
    out.push_str(&failure_notes(rows, creating));
    out
}

/// One line per VM whose last change failed (`error`), whose start waits on an error
/// (`pending_error`), or whose create failed (its `reason`): the list answer carries why, so the
/// table says it instead of a bare status (lifecycle p4 R3).
fn failure_notes(rows: &[Value], creating: &[Value]) -> String {
    let message = |value: Option<&Value>| {
        value
            .and_then(|error| error.get("message").and_then(Value::as_str))
            .filter(|text| !text.is_empty())
            .map(str::to_owned)
    };
    let name = |row: &Value, key: &str| {
        row.get(key).and_then(Value::as_str).filter(|text| !text.is_empty()).map(str::to_owned)
    };
    let mut notes = Vec::new();
    for row in rows {
        let who = name(row, "title")
            .or_else(|| name(row, "machine_id").map(|id| format!("vm:{id}")))
            .unwrap_or_else(|| "-".to_owned());
        if let Some(text) = message(row.get("error")) {
            notes.push(format!("{who}: last change failed: {text}"));
        }
        if let Some(text) = message(row.get("pending_error")) {
            notes.push(format!("{who}: {text}"));
        }
    }
    for row in creating {
        if row.get("status").and_then(Value::as_str) != Some("failed") {
            continue;
        }
        let who = name(row, "name").unwrap_or_else(|| "-".to_owned());
        let reason = name(row, "reason").unwrap_or_else(|| "no reason was given".to_owned());
        notes.push(format!("{who}: create failed: {reason}"));
    }
    if notes.is_empty() {
        return String::new();
    }
    let mut out = String::from("\n");
    for note in notes {
        out.push_str(&super::wire::sanitize_remote_cell(&note));
        out.push('\n');
    }
    out
}

/// A row's disk bar (cmux-cloud-disk's view) as the DISK cell: used over allocated, then the
/// system / project / caches split when the guest reports one ("13.2 / 20 GB system 5.3 project
/// 6.2 caches 1.7"); "-" when nothing says how big the disk is.
fn disk_cell(disk: Option<&Value>) -> String {
    let Some(label) = disk.and_then(|disk| disk.get("label")).and_then(Value::as_str) else {
        return "-".to_owned();
    };
    let segments = disk.and_then(|disk| disk.get("segments")).and_then(Value::as_array);
    let split = segments.map_or(&[][..], Vec::as_slice).iter().filter_map(|segment| {
        let kind = segment.get("kind").and_then(Value::as_str)?;
        let gb = segment.get("gb").and_then(Value::as_f64)?;
        matches!(kind, "system" | "project" | "caches")
            .then(|| format!("{kind} {}", cmux_cloud_disk::number(gb)))
    });
    std::iter::once(label.to_owned()).chain(split).collect::<Vec<_>>().join(" ")
}

/// Cleanup reads the selected app's machine list through its daemon
/// and submits actions through its control socket. Bind both before
/// the first read. A missing selection must never mean "already gone".
pub(super) fn pin_cleanup(global: &mut GlobalArgs) -> Result<bool, i32> {
    let source = global.clone();
    if !pin_owner(global)? {
        return Ok(false);
    }
    let response = super::mcp::agent_app(
        global,
        "agent.acpmux",
        serde_json::json!({"include_daemon": true}),
        super::app::READ_TIMEOUT,
        None,
    )
    .map_err(|error| super::wire::print_local_error(&error, global.output, 1))?;
    let daemon = response
        .get("daemon_socket_path")
        .and_then(serde_json::Value::as_str)
        .map(std::path::PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or_else(|| usage(global, "the selected cmux app has no connected local daemon"))?;
    if source.socket.is_some() || source.session.is_some() || source.paired_daemon_socket.is_some()
    {
        let (named, _) = super::wire::resolve_socket_or_report(&source)?;
        let same = super::agents::chat::same_socket;
        // A single --socket may itself name the control socket.
        let control = source.socket.is_some()
            && source.paired_daemon_socket.is_none()
            && global.app_socket.as_deref().is_some_and(|app| same(&named, app));
        if !control && !same(&named, &daemon) {
            return Err(usage(global, "the selected app and daemon belong to different sessions"));
        }
    }
    let daemon = daemon.canonicalize().map_err(|error| usage(global, &error.to_string()))?;
    cmux_tui_core::server::verify_session_socket_directory(&daemon)
        .map_err(|error| usage(global, &error.to_string()))?;
    // The runner's children receive socket flags, not the session
    // selector or the parent's internal paired_daemon_socket.
    global.socket = Some(super::agent_move_v2::connection_path(daemon));
    global.session = None;
    Ok(true)
}

/// All steps of a Chief VM action belong to one app. A child process
/// only receives socket flags, so resolve a named daemon here, before
/// looking at the owner default. A signed-out or missing app cannot
/// authorize a retry against a separately stored VM API account.
pub(super) fn pin_owner(global: &mut GlobalArgs) -> Result<bool, i32> {
    if !std::env::var_os(super::chief_target::OWNER_KEY).is_some_and(|v| !v.is_empty()) {
        return Ok(false);
    }
    *global = super::agent_move_v2::pin_source(global)
        .map_err(|error| super::wire::print_local_error(&error, global.output, 1))?;
    Ok(true)
}

/// `Some(exit code)` when `args` is a short `vm` verb and the cmux app is here; `None` leaves
/// it to the VM API (vm.rs).
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, mut command) = super::parse_globals(args).ok()?;
    // The MCP launcher may use an older CLI. Put the required marker
    // before the verb, so that CLI sees no valid VM API command.
    let required = matches!(command.as_slice(), [noun, flag, ..] if noun=="vm" && flag=="--require-app-socket");
    if required {
        if global.app_socket.is_none() {
            return Some(usage(&global, "--require-app-socket requires --app-socket"));
        }
        command.remove(1);
        if let [_, verb, tail @ ..] = command.as_slice()
            && verb == "new"
        {
            return Some(run(&global, "cloud new-machine", tail));
        }
    }
    let mut short = match parse(&command) {
        Some(short) => short,
        None if required => return Some(usage(&global, "expected an app VM command")),
        None => return None,
    };
    match pin_owner(&mut global) {
        Ok(true) => short.api_verb = false,
        Ok(false) if required => short.api_verb = false,
        Ok(false) => {}
        Err(code) => return Some(code),
    }
    if short.cloud_verb == "move" {
        restore_machine(&mut short, global.machine.take());
    }
    let app = super::vm::app_present(
        global.app_socket.is_some(),
        global.socket.is_some(),
        || super::app::connect_command(&global).is_ok(),
        super::cloud_machines::app_found,
    );
    if !app {
        return None;
    }
    let action = format!("cloud {}", short.cloud_verb);
    if let Some(message) = misuse(&short) {
        return Some(usage(&global, message));
    }
    if let Some(message) = pause_all_misuse(&short) {
        return Some(usage(&global, &message));
    }
    let env = |name: &str| std::env::var(name).ok();
    let api_credential = short.api_verb
        && (super::vm::has_own_credential(&env)
            || cmux_vm::token::load(&env).is_ok_and(|token| token.is_some()));
    let listed =
        match app_list(&short, super::cloud_start_chat::app_machines(&global), api_credential) {
            Ok(listed) => listed,
            // The VM API has no `--all`: with no app, `pause --all` is refused, never handed on.
            Err(None) if pause_all_requested(&short) => {
                return Some(usage(
                    &global,
                    "`--all` pauses every VM through the cmux app; run `cmux login` and open cmux",
                ));
            }
            Err(None) => return None,
            Err(Some(error)) => {
                return Some(super::wire::print_local_error(&error, global.output, 1));
            }
        };
    if pause_all_requested(&short) {
        if short.named.is_some() || short.targeted {
            return Some(usage(&global, "`--all` pauses every VM; it takes no name or --target"));
        }
        // Not loaded yet, the app lists no VMs: "none running" would be a false success.
        if let Some(error) = not_loaded(&listed) {
            return Some(super::wire::print_local_error(&error, global.output, 1));
        }
        return Some(pause_all(&global, &listed));
    }
    if short.cloud_verb == "list-machines"
        && short.tail.is_empty()
        && global.output == super::OutputMode::Human
    {
        print!("{}", super::vm_words::respell(&table(&listed)));
        return Some(0);
    }
    // `vm move` with no name: the app picks (a connected VM, else any, else a new one).
    let unnamed_move = short.cloud_verb == "move" && short.named.is_none();
    let status_here =
        short.cloud_verb == "machine-status" && global.output == super::OutputMode::Human;
    if status_here && short.targeted {
        return Some(print_status(&global, &action, &cloud_words(&short, None), &listed));
    }
    if short.cloud_verb == "list-machines" || short.targeted || unnamed_move {
        if let Err(code) = forward_stdin(&global, &mut short, None) {
            return Some(code);
        }
        return Some(run(&global, &action, &cloud_words(&short, None)));
    }
    match resolve(short.named.as_deref(), &listed) {
        Resolved::Id(id) => {
            if let Err(code) = forward_stdin(&global, &mut short, Some(&id)) {
                return Some(code);
            }
            if short.cloud_verb == "kill-machine" {
                if let Some(code) = ask_delete(&global, &short, &id, &listed) {
                    return Some(code);
                }
                // A person said yes: the app's delete needs that said.
                if !confirmed(&short) {
                    short.tail.push("--yes".to_owned());
                }
            }
            if status_here {
                let words = cloud_words(&short, Some(&id));
                return Some(print_status(&global, &action, &words, &listed));
            }
            if short.cloud_verb == "exec" && global.output == super::OutputMode::Human {
                return Some(exec_here(&global, &action, &cloud_words(&short, Some(&id))));
            }
            Some(run(&global, &action, &cloud_words(&short, Some(&id))))
        }
        // Only a verb the VM API has goes there; any other (`status`, `rename`, `resize`) names a
        // VM the app does not list, so it says that, with the id as typed.
        Resolved::VmApi if short.api_verb => None,
        Resolved::VmApi => Some(super::wire::print_local_error(
            &not_listed(short.named.as_deref().unwrap_or_default()),
            global.output,
            1,
        )),
        Resolved::Refused(error) => Some(super::wire::print_local_error(&error, global.output, 1)),
    }
}

/// The VMs `vm pause --all` pauses: every listed VM that is running (a paused, failed or
/// still-creating one is left as it is), as (id, name).
pub(super) fn pausable(listed: &Value) -> Vec<(String, String)> {
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    rows.iter()
        .filter(|row| row.get("status").and_then(Value::as_str) == Some("running"))
        .filter_map(|row| {
            let id = row.get("machine_id").and_then(Value::as_str)?.to_owned();
            let name = row
                .get("title")
                .and_then(Value::as_str)
                .map_or_else(|| format!("vm:{id}"), super::wire::sanitize_remote_text);
            Some((id, name))
        })
        .collect()
}

/// `cmux vm pause --all` (and `shutdown --all`): pause every running VM, one app `pause-machine`
/// each, and say which paused and which did not. Leo, 2026-11-20 (ask-b97d36a28a): a mass pause.
/// Exit 0 when every one paused (or none was running), 1 when any failed.
fn pause_all(global: &GlobalArgs, listed: &Value) -> i32 {
    // Each pause is its own request: one caller key would make the second replay the first.
    let mut one = global.clone();
    one.idempotency_key = None;
    let mut results = Vec::new();
    for (id, name) in pausable(listed) {
        let words = [
            "cloud".to_owned(),
            "pause-machine".to_owned(),
            "--target".to_owned(),
            format!("machine:{id}"),
        ];
        let answer = super::cloud_start_chat::app_step(&one, &words);
        results.push((id, name, answer));
    }
    let failed = results.iter().filter(|(_, _, answer)| answer.is_err()).count();
    if global.output == super::OutputMode::Human {
        if results.is_empty() {
            println!("No running Cloud VMs to pause.");
        }
        for (_, name, answer) in &results {
            match answer {
                Ok(_) => println!("paused {name}"),
                Err(error) => {
                    let why = error.get("message").and_then(Value::as_str).unwrap_or("failed");
                    println!("not paused {name}: {}", super::wire::sanitize_remote_text(why));
                }
            }
        }
    } else {
        let rows: Vec<Value> = results
            .iter()
            .map(|(id, name, answer)| match answer {
                Ok(_) => json!({"machine_id": id, "name": name, "paused": true}),
                Err(error) => {
                    json!({"machine_id": id, "name": name, "paused": false, "error": error})
                }
            })
            .collect();
        println!(
            "{}",
            json!({"ok": failed == 0, "paused": results.len() - failed, "failed": failed, "machines": rows})
        );
    }
    i32::from(failed > 0)
}

/// A `vm_…` id the app does not list, for a verb only the app runs: deleted, another team's or
/// mistyped. The id stays verbatim.
pub(super) fn not_listed(named: &str) -> Value {
    refusal(
        "cloud.unknown_machine",
        &format!(
            "no Cloud VM of yours has the id {named} (it may have been deleted, or be another \
             team's)"
        ),
        LIST,
        json!({"name": named}),
    )
}

/// `vm rm NAME` without `--yes`: ask at a terminal (`None` on yes: the delete runs); with no
/// terminal, the usage error that names `--yes`. `--confirm` runs with its rename note.
fn ask_delete(global: &GlobalArgs, short: &Short, id: &str, listed: &Value) -> Option<i32> {
    use std::io::IsTerminal as _;
    if short.tail.iter().any(|word| word == "--confirm") && std::io::stderr().is_terminal() {
        eprintln!("{CONFIRM_NOTE}");
    }
    if confirmed(short) {
        return None;
    }
    let name = listed
        .get("machines")
        .and_then(Value::as_array)
        .and_then(|rows| {
            rows.iter().find(|row| row.get("machine_id").and_then(Value::as_str) == Some(id))
        })
        .and_then(|row| row.get("title").and_then(Value::as_str))
        .map(super::wire::sanitize_remote_text)
        .map_or_else(|| format!("vm:{id}"), |title| format!("{title} (vm:{id})"));
    let typed = short.named.as_deref().unwrap_or(id);
    if !std::io::stdin().is_terminal() || global.output != super::OutputMode::Human {
        let error = refusal(
            "usage.confirm_needed",
            &format!("deleting {name} needs --yes when no one at a terminal can say yes"),
            &format!("cmux vm rm {typed} --yes"),
            json!({"vm": id}),
        );
        return Some(super::wire::print_local_error(&error, global.output, 2));
    }
    if super::machine_join::confirm(&format!("Delete {name} and everything on it?")) {
        return None;
    }
    eprintln!("cmux: kept {name}");
    Some(1)
}

/// `vm status dev` for a person: a line per fact instead of the answer's field names.
fn print_status(global: &GlobalArgs, action: &str, words: &[String], listed: &Value) -> i32 {
    let mut args: Vec<String> = action.split(' ').map(str::to_owned).collect();
    args.extend(words.iter().cloned());
    match super::cloud_start_chat::app_step(global, &args) {
        Ok(answer) => {
            print!("{}", super::vm_words::respell(&status_lines(&answer, listed)));
            0
        }
        Err(error) => super::wire::print_local_error(&error, global.output, 1),
    }
}

/// The app's `machine-status` answer as those lines; a fact it does not have has no line. The team
/// comes from the VM's row in the list, and only a shared team's VM has one.
pub(super) fn status_lines(answer: &Value, listed: &Value) -> String {
    let text = |from: &Value, key: &str| {
        let text = from.get(key).and_then(Value::as_str).filter(|text| !text.is_empty())?;
        Some(super::wire::sanitize_remote_text(text))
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
        ("CPUs", number("cpus").map(|cpus| format!("{cpus:.0}"))),
        ("Memory", memory),
        ("Disk", answer.get("disk").map(|disk| disk_cell(Some(disk)))),
        ("Address", text(answer, "address")),
        ("Last change failed", error),
    ];
    let known: Vec<(&str, String)> =
        facts.into_iter().filter_map(|(name, fact)| Some((name, fact?))).collect();
    let width = known.iter().map(|(name, _)| name.len()).max().unwrap_or(0);
    known.iter().map(|(name, fact)| format!("{name:<width$}  {fact}\n")).collect()
}

/// `vm exec dev -- CMD` for a person: the command's stdout and stderr as it printed them, and its
/// exit code as this command's, as `ssh HOST CMD` does (`--json` keeps the app's
/// answer with `exit_code`, `stdout` and `stderr`).
pub(super) fn exec_here(global: &GlobalArgs, action: &str, words: &[String]) -> i32 {
    use std::io::Write as _;
    let mut args: Vec<String> = action.split(' ').map(str::to_owned).collect();
    args.extend(words.iter().cloned());
    match super::cloud_start_chat::app_step(global, &args) {
        Ok(answer) => {
            let text = |key: &str| answer.get(key).and_then(Value::as_str).unwrap_or_default();
            // Text from the VM: no terminal controls reach this terminal.
            let _ = std::io::stdout()
                .write_all(super::wire::sanitize_remote_text(text("stdout")).as_bytes());
            let _ = std::io::stderr()
                .write_all(super::wire::sanitize_remote_text(text("stderr")).as_bytes());
            let code = answer.get("exit_code").and_then(Value::as_i64).unwrap_or(1);
            i32::try_from(code).unwrap_or(1)
        }
        Err(error) => super::wire::print_local_error(&error, global.output, 1),
    }
}

/// `vm exec NAME -- CMD` with stdin piped in: the stdin reaches CMD (vm_exec_input.rs). Input
/// too large for one command is staged on the machine first; `short.command` becomes the line
/// that feeds it to CMD. `Err` is the exit code of a refusal or a failed staging step, said.
fn forward_stdin(global: &GlobalArgs, short: &mut Short, id: Option<&str>) -> Result<(), i32> {
    use super::vm_exec_input as input;
    if short.cloud_verb != "exec" || short.command.is_empty() {
        return Ok(());
    }
    let target = match id {
        Some(id) => format!("machine:{id}"),
        None => match given_target(&short.tail) {
            Some(target) => target,
            None => return Ok(()),
        },
    };
    let bytes = match input::read_input(short.stdin) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return Ok(()),
        Err(message) => return Err(usage(global, &message)),
    };
    let scratch = input::scratch_path().map_err(|message| usage(global, &message))?;
    let plan =
        input::plan(&input::join_command(&short.command), &bytes, &scratch, input::CHUNK_BASE64);
    // Each staging step is its own run: the caller's idempotency key belongs to the command.
    let staging = GlobalArgs { idempotency_key: None, ..global.clone() };
    let step = |line: &str| {
        let args =
            ["cloud", "exec", "--target", target.as_str(), "--command", line].map(str::to_owned);
        super::cloud_start_chat::app_step(&staging, &args)
    };
    for line in &plan.stage {
        let failed = match step(line) {
            Ok(answer) if answer.get("exit_code").and_then(Value::as_i64) == Some(0) => None,
            Ok(answer) => Some(json!({
                "code": "cloud.stdin_stage_failed",
                "message": format!(
                    "cmux: could not stage stdin on the machine: {}",
                    answer.get("stderr").and_then(Value::as_str).unwrap_or("no stderr").trim()
                ),
            })),
            Err(error) => Some(error),
        };
        if let Some(error) = failed {
            if let Some(cleanup) = &plan.cleanup {
                let _ = step(cleanup);
            }
            return Err(super::wire::print_local_error(&error, global.output, 1));
        }
    }
    short.command = vec![plan.command];
    Ok(())
}

/// The `--target` value among a short verb's words (`--target X` or `--target=X`).
fn given_target(tail: &[String]) -> Option<String> {
    let mut words = tail.iter();
    while let Some(word) = words.next() {
        if word == "--target" {
            return words.next().cloned();
        }
        if let Some(value) = word.strip_prefix("--target=") {
            return Some(value.to_owned());
        }
    }
    None
}

fn run(global: &GlobalArgs, action: &str, words: &[String]) -> i32 {
    super::app::run_cli_action(global, action, words).unwrap_or_else(|| {
        super::app::failure(
            "app.unreachable",
            &format!("the cmux app does not answer `{action}`; see `cmux {action} --help`"),
            global.output,
            3,
        )
    })
}

fn usage(global: &GlobalArgs, message: &str) -> i32 {
    super::app::failure("usage.invalid", &format!("cmux: {message}"), global.output, 2)
}
