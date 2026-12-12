//! Every visible acpmux command has a row in docs/cmux-commands.md: its `cmux` spelling (or why it
//! has none) and a line saying what it does. Leo, 2026-12-01, after `session move-leftovers`
//! shipped with no cmux spelling or instructions: "for all of these acpmux things, do we have the
//! proper (when reasonable) cmux aliases for them/instructions for them? we ought to". The cmux
//! side (cmux-tui cli/tests) checks that each `cmux agent …` spelling here reaches acpmux.

use super::command::Cli;
use clap::CommandFactory;

const TABLE: &str = include_str!("../../docs/cmux-commands.md");

/// The table's rows: (acpmux command words, cmux column, description column).
fn rows() -> Vec<(String, String, String)> {
    TABLE
        .lines()
        .filter_map(|line| line.strip_prefix("| `acpmux "))
        .map(|rest| {
            let (command, rest) =
                rest.split_once("` | ").expect("a row: | `acpmux CMD` | cmux | what |");
            let rest = rest.strip_suffix(" |").expect("a row ends with \" |\"");
            let (cmux, what) = rest.split_once(" | ").expect("a row has three columns");
            (command.to_owned(), cmux.to_owned(), what.to_owned())
        })
        .collect()
}

/// Every visible command and subcommand, as its words (`session move`), with its about line.
fn visible_commands() -> Vec<(String, String)> {
    fn walk(command: &clap::Command, prefix: &str, out: &mut Vec<(String, String)>) {
        for sub in command.get_subcommands() {
            if sub.is_hide_set() || sub.get_name() == "help" {
                continue;
            }
            let words = if prefix.is_empty() {
                sub.get_name().to_owned()
            } else {
                format!("{prefix} {}", sub.get_name())
            };
            let about = sub.get_about().map(ToString::to_string).unwrap_or_default();
            out.push((words.clone(), about));
            walk(sub, &words, out);
        }
    }
    let mut out = Vec::new();
    walk(&Cli::command(), "", &mut out);
    out
}

/// The about line's first sentence, as a starting row for a command the table lacks.
fn first_sentence(about: &str) -> String {
    let mut out = String::new();
    let mut code = false;
    let mut chars = about.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '`' {
            code = !code;
        }
        if c == '.' && !code && chars.peek().is_none_or(|next| *next == ' ') {
            break;
        }
        out.push(c);
    }
    out.replace('|', "\\|").trim().to_owned()
}

#[test]
fn cmux_commands_table_names_every_command_once() {
    let rows = rows();
    let commands = visible_commands();
    let missing: Vec<String> = commands
        .iter()
        .filter(|(words, _)| !rows.iter().any(|(row, _, _)| row == words))
        .map(|(words, about)| {
            format!("| `acpmux {words}` | `cmux agent {words}` | {} |", first_sentence(about))
        })
        .collect();
    assert!(
        missing.is_empty(),
        "docs/cmux-commands.md has no row for these commands. Add each, deciding its cmux \
         spelling (`cmux agent …`, a plain `cmux WORD`, `app: …` or `no: REASON`) and saying \
         what it does; a start:\n{}",
        missing.join("\n")
    );
    let stale: Vec<&str> = rows
        .iter()
        .map(|(words, _, _)| words.as_str())
        .filter(|words| !commands.iter().any(|(command, _)| command == words))
        .collect();
    assert!(
        stale.is_empty(),
        "docs/cmux-commands.md lists commands acpmux does not have: {stale:?}"
    );
    let mut seen = std::collections::HashSet::new();
    let twice: Vec<&str> = rows
        .iter()
        .map(|(words, _, _)| words.as_str())
        .filter(|words| !seen.insert(*words))
        .collect();
    assert!(twice.is_empty(), "docs/cmux-commands.md lists these twice: {twice:?}");
}

#[test]
fn cmux_commands_table_rows_decide_and_describe() {
    for (words, cmux, what) in rows() {
        let decided = cmux.starts_with(&format!("`cmux agent {words}`"))
            || cmux.starts_with("`cmux ")
            || cmux.strip_prefix("app: ").is_some_and(|why| !why.trim().is_empty())
            || cmux.strip_prefix("no: ").is_some_and(|why| !why.trim().is_empty());
        assert!(
            decided,
            "`acpmux {words}`: the cmux column is `cmux agent {words}`, a plain `cmux WORD`, \
             `app: …` or `no: REASON`, not {cmux:?}"
        );
        assert!(!what.trim().is_empty(), "`acpmux {words}`: say what it does");
    }
}
