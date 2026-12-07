//! `cmux chat snooze|unsnooze|wake|settle|reopen|unsettle|never-settle [SESSION]`:
//! triage an agent chat from the CLI, through `acpmux session snooze|unsnooze|settle|unsettle|auto-settle`.

use std::time::Duration;

use cmux_process::Command;
use serde_json::json;

use super::{UsageError, chat_start::joined, cloud_start_chat, wire};

pub(super) const USAGE: &str = "\
usage:
  cmux chat snooze [SESSION] [--until 1h|tonight|tomorrow|next-week|until-needed|DURATION|ISO] [--wake] [--json]
  cmux chat unsnooze|wake [SESSION] [--json]
  cmux chat settle [SESSION] [--never|--follow] [--json]
  cmux chat reopen|unsettle [SESSION] [--json]
  cmux chat never-settle [SESSION] [on|off] [--json]

Snoozes, wakes, settles (marks done), reopens, or toggles Never Auto-Settle on an agent chat.
Without SESSION, acts on the current chat (ACPMUX_SESSION_ID).

  cmux chat snooze my-chat --until tonight
  cmux chat snooze my-chat --until until-needed
  cmux chat wake my-chat
  cmux chat settle my-chat
  cmux chat reopen my-chat
  cmux chat never-settle my-chat on
";

const RPC_DEADLINE: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Verb {
    Snooze,
    Unsnooze,
    Settle,
    Reopen,
    NeverSettle,
}

impl Verb {
    fn parse(word: &str) -> Option<Self> {
        match word {
            "snooze" => Some(Self::Snooze),
            "unsnooze" | "wake" => Some(Self::Unsnooze),
            "settle" => Some(Self::Settle),
            "reopen" | "unsettle" => Some(Self::Reopen),
            "never-settle" => Some(Self::NeverSettle),
            _ => None,
        }
    }
}

pub(super) fn is_other_verb(word: &str) -> bool {
    super::chat_start::OTHER_VERBS.contains(&word) || Verb::parse(word).is_some()
}

/// Runs whichever dedicated `cmux chat <verb>` subcommand (`send|cd|move|pause|triage`) matches.
pub(super) fn run_chat_verb(args: &[String]) -> Option<i32> {
    super::chat_send::run_if_requested(args)
        .or_else(|| super::chat_cd::run_if_requested(args))
        .or_else(|| super::chat_move::run_if_requested(args))
        .or_else(|| super::chat_pause::run_if_requested(args))
        .or_else(|| run_if_requested(args))
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Action {
    Snooze { session: String, until: String },
    Unsnooze { session: String },
    Settle { session: String },
    Reopen { session: String },
    AutoSettle { session: String, never: bool },
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Parsed {
    Help,
    Run(Action),
}

fn own_chat() -> Option<String> {
    std::env::var("ACPMUX_SESSION_ID").ok().filter(|id| !id.trim().is_empty())
}

pub(super) fn parse_in(
    verb: Verb,
    words: &[String],
    own: Option<String>,
) -> Result<Parsed, UsageError> {
    let mut session: Option<String> = None;
    let mut until: Option<String> = None;
    let mut wake = false;
    let mut never_flag: Option<bool> = None;
    let mut i = 0;

    while let Some(word) = words.get(i).map(String::as_str) {
        match word {
            "--help" | "-h" | "help" => return Ok(Parsed::Help),
            "--until" | "-u" if verb == Verb::Snooze => {
                i += 1;
                let value = words.get(i).ok_or_else(|| {
                    UsageError("--until requires a preset, duration, or timestamp".into())
                })?;
                until = Some(value.clone());
            }
            w if verb == Verb::Snooze && w.starts_with("--until=") => {
                let value = w.trim_start_matches("--until=");
                if value.is_empty() {
                    return Err(UsageError("--until requires a non-empty value".into()));
                }
                until = Some(value.to_owned());
            }
            "--wake" | "--clear" if verb == Verb::Snooze => {
                wake = true;
            }
            "--never" if matches!(verb, Verb::Settle | Verb::NeverSettle) => {
                never_flag = Some(true);
            }
            "--follow" | "--auto" if matches!(verb, Verb::Settle | Verb::NeverSettle) => {
                never_flag = Some(false);
            }
            w if w.starts_with('-') => {
                return Err(UsageError(format!("unknown flag {w}")));
            }
            "on" | "true" | "never" if verb == Verb::NeverSettle && never_flag.is_none() => {
                never_flag = Some(true);
            }
            "off" | "false" | "follow" if verb == Verb::NeverSettle && never_flag.is_none() => {
                never_flag = Some(false);
            }
            w if session.is_none() => session = Some(w.to_owned()),
            w => return Err(UsageError(format!("unexpected argument {w:?}"))),
        }
        i += 1;
    }

    if wake && until.is_some() {
        return Err(UsageError("cannot combine --wake with --until".into()));
    }

    let session = session.filter(|s| s != "@").or(own).ok_or_else(|| {
        UsageError("SESSION is required outside a chat (no ACPMUX_SESSION_ID)".into())
    })?;

    let action = match verb {
        Verb::Snooze if wake => Action::Unsnooze { session },
        Verb::Snooze => Action::Snooze { session, until: until.unwrap_or_else(|| "1h".into()) },
        Verb::Unsnooze => Action::Unsnooze { session },
        Verb::Settle => match never_flag {
            Some(never) => Action::AutoSettle { session, never },
            None => Action::Settle { session },
        },
        Verb::Reopen => Action::Reopen { session },
        Verb::NeverSettle => Action::AutoSettle { session, never: never_flag.unwrap_or(true) },
    };
    Ok(Parsed::Run(action))
}

pub(super) fn acp_args(action: &Action) -> Vec<String> {
    match action {
        Action::Snooze { session, until } => {
            vec![
                "session".into(),
                "snooze".into(),
                session.clone(),
                "--until".into(),
                until.clone(),
                "--json".into(),
            ]
        }
        Action::Unsnooze { session } => {
            vec!["session".into(), "unsnooze".into(), session.clone(), "--json".into()]
        }
        Action::Settle { session } => {
            vec!["session".into(), "settle".into(), session.clone(), "--json".into()]
        }
        Action::Reopen { session } => {
            vec!["session".into(), "unsettle".into(), session.clone(), "--json".into()]
        }
        Action::AutoSettle { session, never } => {
            vec![
                "session".into(),
                "auto-settle".into(),
                session.clone(),
                if *never { "never" } else { "follow" }.into(),
                "--json".into(),
            ]
        }
    }
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command.as_slice() else { return None };
    let verb = Verb::parse(verb).filter(|_| scope == "chat")?;
    let words = cloud_start_chat::lift_output_of(rest, &mut global.output, &["--until", "-u"]);
    let action = match parse_in(verb, &words, own_chat()) {
        Ok(Parsed::Help) => {
            print!("{USAGE}");
            return Some(0);
        }
        Ok(Parsed::Run(action)) => action,
        Err(error) => {
            return Some(super::app::failure(
                "usage.invalid",
                &format!("cmux: {}\n{USAGE}", error.0),
                global.output,
                2,
            ));
        }
    };
    let executable = match std::env::current_exe() {
        Ok(executable) => executable,
        Err(error) => {
            return Some(wire::print_local_error(
                &json!({"code":"acpmux.unreachable","message":format!("cannot find cmux: {error}"),"details":{},"retryable":true}),
                global.output,
                3,
            ));
        }
    };
    let sub_owned = acp_args(&action);
    let sub_refs: Vec<&str> = sub_owned.iter().map(String::as_str).collect();
    let mut command = Command::new(&executable);
    command.arg0("cmux");
    let socket = super::agents::chat::app_acpmux(&global);
    let command = joined::acp_command(command, &sub_refs, socket.as_deref());
    match joined::run_acp(command, &sub_refs, None, RPC_DEADLINE) {
        Ok(answer) => Some(wire::print_local_success(&answer, global.output)),
        Err(error) => Some(wire::print_local_error(&error, global.output, 1)),
    }
}

#[cfg(test)]
#[path = "chat_triage_tests.rs"]
mod tests;
