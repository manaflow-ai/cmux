//! `cmux --machine NAME …`: the one place that decides where such a command runs.
//!
//! The rule: a command with `--machine` runs on that machine, or it is refused with an error and
//! a non-zero exit. It never runs on this one instead. A command sent to `studio` that studio
//! refused once created its workspace here, and another ignored the flag, both with exit 0.
//!
//! So nothing is allowed by omission:
//!
//! - The commands that go to another machine are the daemon's own ([`Way::There`]): the whole
//!   command goes over the route to that machine's session daemon (cloud_route.rs).
//! - A few commands take the machine as an argument of their own (`agent move`, `computer-use`);
//!   they run here and hand it on ([`names_its_target`]).
//! - Every other command, also one added tomorrow, is refused ([`Way::Refused`]).
//!
//! Below that, the connections: once a machine is selected, this process opens no socket but the
//! one that leads there (`cmux_unix_socket::selected_machine`, which every connect asks). A code
//! path that would still ask this machine's daemon or app gets an error, not an answer.

#[cfg(unix)]
use std::path::Path;

use serde_json::{Value, json};

use super::command::{CommandPlan, ParsedCommand};
use super::{GlobalArgs, Surface, canonical_scope};
use cmux_unix_socket::selected_machine;

/// The words for this machine: `--machine current` says where the command runs anyway.
fn is_here(selector: &str) -> bool {
    matches!(selector, "current" | "local")
}

/// Runs `args` as a CLI command when it [`leads`] with another machine: before main.rs looks at
/// any scope word, because the scopes it runs itself (`chats`, `link`, …) read their own words
/// only.
pub(crate) fn run_if_leading(args: &[String]) -> Option<i32> {
    if !leads(args) {
        return None;
    }
    crate::discard_provider_secret_environment();
    if let Err(error) = crate::install_signal_handlers() {
        let message =
            crate::localization::catalog().runtime.signal_handlers_failed(&error.to_string());
        eprintln!("cmux: {message}");
        return Some(1);
    }
    Some(super::run(args, &crate::usage()))
}

/// Scopes that main.rs runs itself on this machine and that ignore a `--machine` in their words
/// (the others own the flag or refuse one they do not know).
const HERE_ONLY: &[&str] = &["hooks", "remote-probe", "sessions"];

/// Refuses a [`HERE_ONLY`] scope with a `--machine` of another machine, before main.rs runs it.
pub(crate) fn refuse_here_only(args: &[String]) -> Option<i32> {
    let command: Vec<String> =
        args.iter().skip_while(|word| word.starts_with("--json")).cloned().collect();
    let scope = command.first()?;
    if !HERE_ONLY.contains(&scope.as_str()) || super::has_help_option(&command) {
        return None;
    }
    let selector = taken_as_a_value(&command).filter(|selector| !is_here(selector))?;
    let json = args.iter().any(|word| word == "--json");
    let output = if json { super::OutputMode::Json } else { super::OutputMode::Human };
    Some(super::wire::print_local_error(&unsupported(&command, selector, None), output, 2))
}

/// The words of an app command, and its global options. The `--machine` of an action that takes
/// one is the action's (`cloud computer-control --machine ID`), so it stays with its words.
#[cfg(unix)]
pub(super) fn app_words(args: &[String]) -> Option<(GlobalArgs, Vec<String>)> {
    if names_its_target(args) {
        return super::parse_action_globals(args).ok();
    }
    super::parse_globals(args).ok()
}

/// Whether `args` starts with a `--machine` of another machine and a command follows. `cmux
/// --machine NAME` with no command starts the interface there.
fn leads(args: &[String]) -> bool {
    let mut machine = None;
    let mut rest = args.iter();
    while let Some(word) = rest.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) => (flag, Some(value.to_owned())),
            None => (word.as_str(), None),
        };
        match flag {
            "--json" | "--jsonl" | "--quiet" | "--all-sessions" => {}
            "--machine" => machine = inline.or_else(|| rest.next().cloned()),
            "--socket" | "--session" | "--app-socket" | "--idempotency-key" => {
                if inline.is_none() {
                    rest.next();
                }
            }
            command => {
                return !command.starts_with('-')
                    && command != "attach"
                    && machine.is_some_and(|machine| !is_here(&machine));
            }
        }
    }
    false
}

/// What a command with `--machine` does.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Way {
    /// It takes the machine as its own argument and hands it on.
    Own,
    /// It prints its help.
    Help,
    /// It goes to the machine's session daemon.
    There,
    /// It refuses `--machine` with its own words, before it does anything.
    RefusesItself,
    /// It has no meaning on another machine, or none yet. `why`: its own usage error, if any.
    Refused { why: Option<String> },
}

/// What the command of `args` does. `command`: its words without the global options.
pub(super) fn way(args: &[String], command: &[String], surface: Surface) -> Way {
    let help = command.first().is_some_and(|word| word == "help");
    if help || super::has_help_option(command) {
        return Way::Help;
    }
    if names_its_target(args) {
        return Way::Own;
    }
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    match words.as_slice() {
        // `status run` runs a command here and shows its state beside it.
        ["status", "set" | "clear" | "list" | "wait", ..] => return Way::There,
        ["status", ..] => return Way::Refused { why: None },
        [scope, _, "send" | "run" | "wait", ..] if canonical_scope(scope) == "terminal" => {
            return Way::There;
        }
        [scope, "list", flags @ ..]
            if canonical_scope(scope) == "terminal" && flags.contains(&"--agents") =>
        {
            return Way::There;
        }
        _ => {}
    }
    match super::parse(args, surface) {
        // Every plan by name: a new kind of command has to say here what it does.
        Ok(ParsedCommand::Command { global, plan }) => match plan {
            _ if global.all_sessions => Way::Refused { why: None },
            CommandPlan::Protocol(_)
            | CommandPlan::RawCommand(_)
            | CommandPlan::AgentMessage(_)
            | CommandPlan::AgentInbox(_) => Way::There,
            CommandPlan::Server(_) | CommandPlan::SessionResetState(_) => Way::RefusesItself,
            CommandPlan::AgentHooks(_)
            | CommandPlan::Plugin(_)
            | CommandPlan::ProviderAuthority(_) => Way::Refused { why: None },
        },
        Ok(ParsedCommand::Help(_)) => Way::Help,
        Ok(ParsedCommand::Docs(_) | ParsedCommand::CodeMode(_)) => Way::Refused { why: None },
        Err(failure) => {
            let known = command.first().is_some_and(|scope| super::is_public_scope(scope));
            Way::Refused { why: known.then(|| failure.error.to_string()) }
        }
    }
}

/// The commands whose `--machine` is their own argument: they run here, and the machine is in
/// what they ask for. With `after`, only when it is typed after the command's words: before them
/// the flag is the global one, which these do not read.
#[cfg(unix)]
fn names_its_target(args: &[String]) -> bool {
    let Ok((before, words)) = super::parse_action_globals(args) else { return false };
    let after = before.machine.is_none();
    let typed: Vec<&str> = words.iter().map(String::as_str).collect();
    match typed.as_slice() {
        ["computer-use", verb, ..] => super::computer_use::takes_machine(verb),
        ["vm" | "cloud", "move", ..] => true,
        ["inference", "route" | "setup", ..] if after => true,
        ["automation", verb, ..] if after && !is_app_action(&["automation", verb]) => true,
        _ => {
            super::agent_move::is_move(&words)
                || super::vm_logout::verb_args(args).is_some()
                || super::cloud_machine_auth::verb_args(args).is_some()
                || (after && is_app_action_with_machine(&typed))
        }
    }
}

#[cfg(not(unix))]
fn names_its_target(_args: &[String]) -> bool {
    false
}

#[cfg(unix)]
fn is_app_action(words: &[&str]) -> bool {
    super::action_hint::offered_app_action(&words.join(" "))
}

/// Whether `words` run an app action that has a `machine` argument (`workspace new-on-machine`).
#[cfg(unix)]
fn is_app_action_with_machine(words: &[&str]) -> bool {
    use super::action_hint::{action_takes_argument, offered_app_action};
    let count = words.iter().take_while(|word| !word.starts_with('-')).count();
    (1..=count)
        .rev()
        .filter_map(|count| Some(words.get(..count)?.join(" ")))
        .find(|name| offered_app_action(name))
        .is_some_and(|name| action_takes_argument(&name, "machine"))
}

/// The machine of a `--machine` the scan of the global options took for the value of the flag
/// before it (`agent message release … --approve --machine studio`): the command would run here
/// without a word. `action run` has its action's own.
fn taken_as_a_value(command: &[String]) -> Option<&str> {
    if command.starts_with(&["action".to_owned(), "run".to_owned()]) {
        return None;
    }
    let mut words = command.iter().take_while(|word| *word != "--");
    while let Some(word) = words.next() {
        if word == "--machine" {
            return Some(words.next().map_or("", String::as_str));
        }
        if let Some(machine) = word.strip_prefix("--machine=") {
            return Some(machine);
        }
    }
    None
}

/// Runs the command of `args` on the machine its `--machine` names, or refuses it. `None` when it
/// names none or this one, and for the commands that take the machine themselves: the caller goes
/// on. After `None` for a help, nothing connects any more.
pub(super) fn run_if_selected(args: &[String], surface: Surface) -> Option<i32> {
    let (global, command) = super::parse_globals(args).ok()?;
    if global.machine.is_none()
        && let Some(selector) = taken_as_a_value(&command)
        && !names_its_target(args)
    {
        let why = "put `--machine NAME` before the command";
        let error = unsupported(&command, selector, Some(why));
        return Some(super::wire::print_local_error(&error, global.output, 2));
    }
    let selector = global.machine.as_deref()?;
    if command.is_empty() || is_here(selector) {
        return None;
    }
    let refused =
        |error: &Value, exit| Some(super::wire::print_local_error(error, global.output, exit));
    match way(args, &command, surface) {
        Way::Own => None,
        Way::Help | Way::RefusesItself => {
            selected_machine::select(selector, None);
            None
        }
        Way::Refused { why } => refused(&unsupported(&command, selector, why.as_deref()), 2),
        // The daemon's own words: its id, or the machine at the socket the command names.
        Way::There if selector.starts_with("machine_") || global.socket.is_some() => {
            let error = is_the_daemons(&global, selector).err()?;
            refused(&error, 1)
        }
        #[cfg(unix)]
        Way::There => Some(there(args, &global, selector, surface)),
        #[cfg(not(unix))]
        Way::There => refused(&not_found(selector), 1),
    }
}

/// The command of `args` on the machine `selector`, over the route to it.
#[cfg(unix)]
fn there(args: &[String], global: &GlobalArgs, selector: &str, surface: Surface) -> i32 {
    use super::cloud_route::{Route, route};
    let refused = |error: &Value| super::wire::print_local_error(error, global.output, 1);
    match route(global, selector) {
        Route::Link { machine_id, socket, mac } => {
            let socket = Path::new(&socket);
            selected_machine::select(selector, Some(socket));
            let _ = THERE.set(There { selector: selector.to_owned(), machine_id, mac });
            send(&routed(args, socket), surface)
        }
        Route::Refused(error) => match listed_by_app(args, &error, surface) {
            Some(code) => code,
            None => refused(&error),
        },
        Route::Local => refused(&not_found(selector)),
    }
}

/// `workspace list` of a Cloud VM the app has no link to: the app's own rows for it.
#[cfg(unix)]
fn listed_by_app(args: &[String], error: &Value, surface: Surface) -> Option<i32> {
    if error.get("code").and_then(Value::as_str) != Some("machine.unreachable") {
        return None;
    }
    match super::parse(args, surface).ok()? {
        ParsedCommand::Command { global, plan: CommandPlan::Protocol(plan) } => {
            use super::wire::{list_filter, print_operation_error, print_result};
            let error = json!({"code": "selector.not_found"});
            let listed = super::cloud_workspaces::for_machine(&global, &plan, &error)?;
            Some(match listed.and_then(|rows| list_filter::apply_listed(&plan, rows)) {
                Ok(result) => print_result(&global, &plan, result),
                Err(error) => print_operation_error(&error, global.output),
            })
        }
        _ => None,
    }
}

/// `args` for the daemon behind `socket`: without `--machine`, because that daemon is its own
/// `current` machine.
#[cfg(unix)]
fn routed(args: &[String], socket: &Path) -> Vec<String> {
    let mut words = vec!["--socket".to_owned(), socket.to_string_lossy().into_owned()];
    let mut rest = args.iter();
    while let Some(word) = rest.next() {
        match word.as_str() {
            "--machine" => {
                rest.next();
            }
            "--" => {
                words.push(word.clone());
                words.extend(rest.by_ref().cloned());
            }
            word if word.starts_with("--machine=") => {}
            _ => words.push(word.clone()),
        }
    }
    words
}

/// Runs `args`, whose `--socket` leads to the other machine.
#[cfg(unix)]
fn send(args: &[String], surface: Surface) -> i32 {
    // The other machine's names (`terminal alpha send`), not this one's.
    let args = match super::agent_names::rewrite_args(args) {
        Ok(Some(rewritten)) => rewritten,
        Ok(None) => args.to_vec(),
        Err(code) => return code,
    };
    let scope = super::parse_globals(&args)
        .ok()
        .and_then(|(_, command)| command.first().map(|scope| canonical_scope(scope).to_owned()));
    if matches!(scope.as_deref(), Some("status" | "terminal"))
        && let Some(code) = super::status::run_args(&args)
    {
        return code;
    }
    let (global, plan) = match super::parse(&args, surface) {
        Ok(ParsedCommand::Command { global, plan }) => (global, plan),
        Ok(_) => return 2,
        Err(failure) => {
            let message = format!("cmux: {}", failure.error);
            return super::app::failure("usage.invalid", &message, failure.output, 2);
        }
    };
    if let Some(refusal) = super::chief_write_refusal(&plan) {
        return super::wire::print_operation_error(&refusal, global.output);
    }
    match plan {
        CommandPlan::Protocol(request) => super::wire::run(global, *request),
        CommandPlan::RawCommand(command) => super::raw::run(global, command),
        CommandPlan::AgentMessage(plan) => super::agent_message::run_message(global, *plan),
        CommandPlan::AgentInbox(plan) => super::agent_message::run_inbox(global, plan),
        CommandPlan::Server(_)
        | CommandPlan::SessionResetState(_)
        | CommandPlan::AgentHooks(_)
        | CommandPlan::Plugin(_)
        | CommandPlan::ProviderAuthority(_) => {
            let error = unsupported(&args, "another machine", None);
            super::wire::print_local_error(&error, global.output, 2)
        }
    }
}

/// Whether the session daemon this command reaches is the machine `selector`: Err with its answer
/// when it is not, or none answers. A read; the command itself is not sent before.
fn is_the_daemons(global: &GlobalArgs, selector: &str) -> Result<(), Value> {
    use super::resolve::{Failure, call_as_on};
    use cmux_tui_core::resource::ResourceOperation::MachineGet;
    let unreachable = |message: String| json!({"code": "socket.unreachable", "message": message, "details": {}, "retryable": true});
    let (socket, derived) = super::wire::resolve_socket_with_origin(global)
        .map_err(|error| super::wire::resolve_failure(&error))?;
    let stream = cmux_tui_core::server::connect_session_socket(&socket, derived)
        .map_err(|error| unreachable(super::wire::connect_failure(&socket, &error)))?;
    // timeout: a daemon that does not answer is not known to be that machine, so nothing runs.
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(5)));
    let mut reader = std::io::BufReader::new(stream);
    let named = serde_json::Map::from_iter([("machine".to_owned(), json!(selector))]);
    match call_as_on(&mut reader, Some(&socket), MachineGet, named, None, None) {
        Ok(_) => Ok(()),
        Err(Failure::Resource(error) | Failure::Local { error, .. }) => Err(error),
        Err(Failure::Transport(message)) => Err(unreachable(message)),
        Err(_) => Err(unreachable("the session did not answer".to_owned())),
    }
}

fn not_found(selector: &str) -> Value {
    json!({
        "code": "selector.not_found",
        "message": format!(
            "no machine named {selector} is reachable from here, and nothing ran on this one; \
             `cmux machine list` shows your machines, and without --machine a command runs here"
        ),
        "details": {"scope": "machine", "selector": selector, "next": "cmux machine list"},
        "retryable": false,
    })
}

fn unsupported(command: &[String], selector: &str, why: Option<&str>) -> Value {
    let words = command.iter().take_while(|word| !word.starts_with('-')).take(2);
    let words = words.map(String::as_str).collect::<Vec<_>>().join(" ");
    let why = why.map(|why| format!(": {why}")).unwrap_or_default();
    json!({
        "code": "machine.unsupported_command",
        "message": format!(
            "cmux {words} does not run on another machine ({selector}), and nothing ran on this \
             one{why}"
        ),
        "details": {"machine": selector, "command": words},
        "retryable": false,
    })
}

/// The machine this process sent its command to.
#[cfg(unix)]
struct There {
    selector: String,
    machine_id: String,
    /// One of the person's Macs: its person can turn the access off.
    mac: bool,
}

#[cfg(unix)]
static THERE: std::sync::OnceLock<There> = std::sync::OnceLock::new();

/// Why the running command on another machine lost it: that machine is asked again. `None` when
/// the command runs here.
#[cfg(unix)]
pub(super) fn why_it_ended() -> Option<Value> {
    let there = THERE.get()?;
    let selector = &there.selector;
    let refusal = there.mac.then(|| {
        selected_machine::while_routing(|| {
            super::cloud_route::ask_again(selector, &there.machine_id)
        })
    });
    let refusal = refusal.and_then(Result::err);
    let why = refusal.as_ref().and_then(|error| error.get("message")).and_then(Value::as_str);
    let why = why.unwrap_or("the connection was cut; run this again");
    let code = refusal.as_ref().and_then(|error| error.get("code")).and_then(Value::as_str);
    Some(json!({
        "code": code.unwrap_or("machine.connection_lost"),
        "message": format!("{selector} ended this command: {why}"),
        "details": {"machine": selector, "id": there.machine_id},
        "retryable": true,
    }))
}

#[cfg(not(unix))]
pub(super) fn why_it_ended() -> Option<Value> {
    None
}

/// The exit code of a stream whose connection ended: this machine's daemon went away (0, as it
/// always was), or the machine `--machine` names ended it, which is said with its reason.
pub(super) fn ended_by_other_side(output: super::OutputMode) -> i32 {
    why_it_ended().map_or(0, |why| super::wire::print_local_error(&why, output, 3))
}

#[cfg(test)]
#[path = "machine_gate_tests.rs"]
mod tests;
