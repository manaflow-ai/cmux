//! Help for the agents command and its individual verbs.

pub(super) const HELP: &str = "Usage: cmux agents <snapshot|workspace|tab|terminal|palette|dialog|chat|wait|events|doctor>\n\nAgent-facing JSON topology. Mutations return the changed result and a fresh topology snapshot. Palette and dialogs are owned by the cmux app.\n\n  cmux agents snapshot\n  cmux agents workspace select <workspace-id>\n  cmux agents workspace create [--name <name>] [--empty] [--top]\n  cmux agents tab select <tab-id>\n  cmux agents terminal focus <tab-id>\n  cmux agents terminal split <left|right|up|down> [--surface <pane-id>]\n  cmux agents palette open\n  cmux agents dialog list [--all]\n  cmux agents dialog answer <request-id> --mode <mode>\n  cmux agents dialog answer <request-id> --selection <value> [--selection <value> ...]\n  cmux agents chat new [--workspace <ws>|--pane <pane>|--top] [--harness <h>] [--model <m>] [--inference-mode free|free_zdr|zdr] [--effort <e>] [--service-tier <tier>] [--mode <m>] [--policy <p>] [--cwd <dir>] [--name <n>] [--attach <file>]... [--] [<prompt>]\n  cmux agents chat send <chat> [--] <text>\n  cmux agents chat read <chat> [--after <item-id>] [--limit <n>]\n  cmux agents chat state <chat>\n  cmux agents chat interrupt <chat>\n  cmux agents chat continue <chat> [[--] <text>]\n  cmux agents chat set-model <chat> <model>\n  cmux agents chat set-mode <chat> <mode>\n  cmux agents chat set-effort <chat> <effort>\n  cmux agents chat set-config <chat> <config> <value>\n  cmux agents wait --until idle|dialog|text [--target <id>] [--text <text> [--regex]] [--timeout <seconds>]\n  cmux agents events [--after <cursor>] [--kind dialog|notification|tab|workspace|agent ...] [--timeout <seconds>] [--limit <n>] [--json]\n  cmux agents events --until <kind>.<change>|<prefix>* [--match <path>=<value> ...] [--timeout <duration>] [--json]   (the first matching event; exit 124 on timeout)\n  cmux agents doctor [--json]\n";

/// `cmux agents chat new --help`: the lines of [`HELP`] for the verb asked about (the longest
/// run of its words that has any), `None` for the whole help. Before, every verb printed it all
/// (the Cloud and remote command matrix).
pub(super) fn verb_help(args: &[String]) -> Option<String> {
    let words = args
        .iter()
        .take_while(|arg| *arg != "--")
        .filter(|arg| !arg.starts_with('-'))
        .map(String::as_str)
        .collect::<Vec<_>>();
    let (verb, lines) = (1..=words.len()).rev().find_map(|count| {
        let verb = words.get(..count)?.join(" ");
        let prefix = format!("  cmux agents {verb}");
        let lines = HELP
            .lines()
            .filter(|line| {
                line.strip_prefix(&prefix)
                    .is_some_and(|rest| rest.is_empty() || rest.starts_with(' '))
            })
            .collect::<Vec<_>>();
        (!lines.is_empty()).then_some((verb, lines))
    })?;
    let mut text = format!("Usage: cmux agents {verb}\n\n{}", lines.join("\n"));
    if verb == "chat new" || verb == "chat" {
        text.push_str("\n\n");
        text.push_str(crate::localization::catalog().chat_inference.usage);
        text.push_str(
            "\n\n`cmux agents chat new --on vm:ID|NAME|new` starts the chat on a Cloud machine, as \
             `cmux chat --on` does (`cmux chat --help`).",
        );
    }
    Some(text)
}

/// `--help` or `-h` before any `--` (chat text after `--` may hold either).
pub(super) fn asks_help(args: &[String]) -> bool {
    args.iter().take_while(|arg| *arg != "--").any(|arg| matches!(arg.as_str(), "--help" | "-h"))
}
