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

/// Runs `args` as a CLI command when a `--machine` in it names another machine: main.rs asks this
/// before it looks at any scope word, because the scopes it runs itself (`ssh`, `sessions`,
/// `device`, …) read only their own words and would run here.
pub(crate) fn run_first(args: &[String]) -> Option<i32> {
    match first(args) {
        First::NotMeant => None,
        First::Several(machines) => {
            let message = format!("one --machine at a time: {}", machines.join(", "));
            let error = json!({"code": "usage.invalid", "message": message, "details": {}, "retryable": false});
            Some(super::wire::print_local_error(&error, raw_output(args), 2))
        }
        First::Gate => {
            crate::discard_provider_secret_environment();
            if let Err(error) = crate::install_signal_handlers() {
                let messages = &crate::localization::catalog().runtime;
                eprintln!("cmux: {}", messages.signal_handlers_failed(&error.to_string()));
                return Some(1);
            }
            Some(super::run(args, &crate::usage()))
        }
    }
}

/// Where a command line goes before any scope of main.rs.
#[derive(Debug, PartialEq, Eq)]
enum First {
    /// No command for another machine, or a scope that reads its own `--machine`.
    NotMeant,
    /// To the gate ([`run_if_selected`]).
    Gate,
    /// It names more than one machine.
    Several(Vec<String>),
}

fn first(args: &[String]) -> First {
    // The daemon's private modes, and a machine provider's own command line.
    let private = args.first().is_some_and(|word| word.starts_with("__"));
    if private || args.iter().any(|word| word.starts_with("--machine-provider-command")) {
        return First::NotMeant;
    }
    let mut named: Vec<&str> = Vec::new();
    let mut words = args.iter().take_while(|word| *word != "--");
    while let Some(word) = words.next() {
        let machine = match word.strip_prefix("--machine") {
            Some("") => words.next().map(String::as_str),
            Some(inline) => inline.strip_prefix('='),
            None => None,
        };
        if let Some(machine) = machine.filter(|machine| !named.contains(machine)) {
            named.push(machine);
        }
    }
    if named.iter().all(|machine| is_here(machine)) {
        return First::NotMeant;
    }
    // With no command, or `attach`, the interface starts there.
    if command_word(args).is_none_or(|word| word == "attach") || reads_its_own(args) {
        return First::NotMeant;
    }
    if named.len() > 1 {
        return First::Several(named.into_iter().map(str::to_owned).collect());
    }
    First::Gate
}

/// The first word of `args` that is no option and no option's value.
fn command_word(args: &[String]) -> Option<&str> {
    let mut words = args.iter();
    while let Some(word) = words.next() {
        if !word.starts_with('-') {
            return Some(word);
        }
        if super::startup_value_option(word)
            || matches!(word.as_str(), "--app-socket" | "--idempotency-key")
        {
            words.next();
        }
    }
    None
}

/// The scopes main.rs runs itself whose own words hold a `--machine`, and that refuse one where
/// they have none: acpmux's commands, a Cloud machine's carrier, and the link's records of a
/// machine. Typed before the scope, the flag is the CLI's.
fn reads_its_own(args: &[String]) -> bool {
    let Some(scope) = args.first() else { return false };
    #[cfg(unix)]
    if super::agent_acp_scope_args(args).is_some() {
        return true;
    }
    match scope.as_str() {
        "acp" | "harness" | "chats" | "board" | "care" | "carrier" => true,
        "link" => {
            let action = args.iter().skip(1).find(|word| !word.starts_with("--json"));
            matches!(action.map(String::as_str), Some("start-chat" | "access" | "sync"))
        }
        scope => {
            super::TOP_LEVEL_ENGINE_VERBS.contains(&scope) || super::agent_engine_requested(args)
        }
    }
}

/// How `args` wants an error, for a command line no parser took.
fn raw_output(args: &[String]) -> super::OutputMode {
    let json = args.iter().take_while(|word| *word != "--").any(|word| word.starts_with("--json"));
    if json { super::OutputMode::Json } else { super::OutputMode::Human }
}

/// The exit code of the refusal when `args` names its own machine and `rewritten`, another
/// spelling of it, does not any more.
#[cfg(unix)]
pub(super) fn lost_its_machine(args: &[String], rewritten: &[String]) -> Option<i32> {
    if !names_its_target(args) || names_its_target(rewritten) {
        return None;
    }
    let (global, command) = super::parse_globals(args).ok()?;
    let error = unsupported(&command, global.machine.as_deref()?, None);
    Some(super::wire::print_local_error(&error, global.output, 2))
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
    // `vm VERB` is `cloud VERB`.
    let spelled = |words: &[&str]| match words {
        ["vm", rest @ ..] => [&["cloud"], rest].concat().join(" "),
        _ => words.join(" "),
    };
    (1..=count)
        .rev()
        .filter_map(|count| Some(spelled(words.get(..count)?)))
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

/// Whether the command of `args` only reads, whatever its words say: a name that cannot be
/// checked may then stand for the machine. What is not known here to read counts as a change.
#[cfg(unix)]
pub(super) fn only_reads(args: &[String], surface: Surface) -> bool {
    use super::command::WireOperation;
    use cmux_tui_core::resource::{OperationClass, ResourceOperation as Operation};
    let Ok((_, command)) = super::parse_globals(args) else { return false };
    let words: Vec<&str> = command.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["status", verb, ..] => return matches!(*verb, "list" | "wait"),
        [scope, "list", flags @ ..]
            if canonical_scope(scope) == "terminal" && flags.contains(&"--agents") =>
        {
            return true;
        }
        [scope, _, "send" | "run" | "wait", ..] if canonical_scope(scope) == "terminal" => {
            return false;
        }
        _ => {}
    }
    match super::parse(args, surface) {
        Ok(ParsedCommand::Command { plan: CommandPlan::Protocol(plan), .. }) => {
            // A raw operation this build does not know has only the class its caller gave it.
            let WireOperation::Typed(operation) = plan.operation else { return false };
            match operation.class() {
                // In the catalog as reads, but they make or fetch something.
                OperationClass::Read => !matches!(
                    operation,
                    Operation::CredentialMint
                        | Operation::LanguagePacksEnsure
                        | Operation::GitWorktreeSetup
                        | Operation::CloudOwnerHarnessLoginCopy
                ),
                // An attach also types.
                OperationClass::StreamOpen => matches!(
                    operation,
                    Operation::SessionEvents
                        | Operation::SessionJournalSubscribe
                        | Operation::ConversationEvents
                ),
                _ => false,
            }
        }
        Ok(ParsedCommand::Command { plan: CommandPlan::AgentInbox(plan), .. }) => !plan.ack,
        _ => false,
    }
}

/// The command of `args` on the machine `selector`, over the route to it.
#[cfg(unix)]
fn there(args: &[String], global: &GlobalArgs, selector: &str, surface: Surface) -> i32 {
    use super::cloud_route::{Route, route};
    let refused = |error: &Value| super::wire::print_local_error(error, global.output, 1);
    match route(global, selector, only_reads(args, surface)) {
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
