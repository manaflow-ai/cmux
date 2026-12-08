//! Help for the app scopes (cli/app.rs), the app's browser pages, `notify`
//! and `status`, which route before the resource grammar's help.

use std::io::Write;

/// Prints the help `args` asks for (`<scope> … --help` or `help <scope>`)
/// when an app scope, a browser page or `notify` owns it. `None` leaves the
/// request to the resource grammar's help.
pub(in crate::cli) fn print(args: &[String]) -> Option<i32> {
    if let Some(code) = process_help(args) {
        return Some(code);
    }
    let text = text(args)?;
    let mut stdout = std::io::stdout().lock();
    let _ = stdout.write_all(text.as_bytes());
    let _ = stdout.flush();
    Some(0)
}

/// `help acp|mcp|billing|auth|link` runs that command's own `--help`, so the
/// two spellings print the same text.
fn process_help(args: &[String]) -> Option<i32> {
    let [help, scope] = args else { return None };
    if help.as_str() != "help" {
        return None;
    }
    let flag = || vec![scope.clone(), "--help".to_owned()];
    match scope.as_str() {
        "acp" => Some(crate::acp::run(vec!["--help".into()])),
        "link" => Some(crate::link::run(&["--help".to_owned()])),
        "mcp" => super::super::mcp::run_if_requested(&flag()),
        "billing" => super::super::billing::run_if_requested(&flag()),
        "auth" => super::super::auth_token::run_if_requested(&flag()),
        _ => None,
    }
}

/// The help words of `args`: the words before `--`, without options or a leading `help`.
fn help_words(args: &[String]) -> Vec<&str> {
    let words = args
        .iter()
        .take_while(|arg| arg.as_str() != "--")
        .filter(|arg| !arg.starts_with('-'))
        .map(String::as_str)
        .collect::<Vec<_>>();
    match words.as_slice() {
        ["help", rest @ ..] => rest.to_vec(),
        all => all.to_vec(),
    }
}

/// A scope's whole help (`cmux <scope> --help`) ends with the catalog's app
/// verbs for it (cli/app_action_help.rs); a verb's or a page's help does not.
pub(in crate::cli) fn text(args: &[String]) -> Option<String> {
    let text = scope_text(args)?;
    match help_words(args).as_slice() {
        [scope] => Some(super::super::app_action_help::append(scope, &text).unwrap_or(text)),
        _ => Some(text),
    }
}

fn scope_text(args: &[String]) -> Option<String> {
    let words = help_words(args);
    let words = words.as_slice();
    let messages = &crate::localization::catalog().app_control;
    let usage = match words {
        ["browser", target, ..]
            if *target == "page" || *target == "right" || target.starts_with("tab_") =>
        {
            format!("{}\n", messages.browser_page_usage)
        }
        ["notify", ..] => return Some(super::super::scope_help::NOTIFY_HELP.to_owned()),
        ["space", ..] => return Some(super::super::scope_help::SPACE_HELP.to_owned()),
        ["status", ..] => return Some(super::super::scope_help::STATUS_HELP.to_owned()),
        ["agent", "open"] => return Some(messages.agent_open_usage.to_owned()),
        ["agent", "open-tab"] => return Some(messages.agent_open_tab_usage.to_owned()),
        ["cloud", verb] => {
            let japanese = crate::localization::catalog().is_japanese();
            return Some(
                super::super::cloud_help::verb_help(verb, japanese)
                    .unwrap_or_else(|| super::super::cloud_help::overview(japanese)),
            );
        }
        ["cloud", ..] => {
            return Some(super::super::cloud_help::overview(
                crate::localization::catalog().is_japanese(),
            ));
        }
        // The classic `cmux identify|ping|capabilities` are `cmux app …`.
        ["identify" | "ping" | "capabilities"] => {
            return Some(format!("{APP_HELP}\n\n{}", APP_FOOTER.replace("{scope}", "app")));
        }
        ["settings" | "config", "change-background", ..] => {
            return Some(format!("{}\n", super::super::change_background::USAGE));
        }
        ["settings" | "config", ..] => return Some(format!("{}\n", messages.settings_usage)),
        ["live", ..] => return Some(format!("{}\n", messages.live.usage)),
        ["nightly", ..] => return Some(format!("{}\n", messages.nightly.usage)),
        ["app", "try", ..] => return Some(format!("{}\n", messages.app_try.usage)),
        ["app", "versions" | "use", ..] => return Some(format!("{}\n", messages.nightly.usage)),
        ["app", "web-pieces", ..] => {
            return Some(format!("{}\n", super::super::app::WEB_PIECES_USAGE));
        }
        ["app", "web-cas", ..] => {
            return Some(format!("{}\n", super::super::app::WEB_CAS_USAGE));
        }
        ["app", "share", ..] => return Some(format!("{}\n", messages.app_share.usage)),
        [scope, ..] if super::super::app::APP_SCOPES.contains(scope) => app_usage(scope, messages)?,
        _ => return None,
    };
    let scope = words[0];
    Some(format!("{usage}\n{}", APP_FOOTER.replace("{scope}", scope)))
}

fn app_usage(scope: &str, messages: &crate::localization::AppControlMessages) -> Option<String> {
    let text = match scope {
        "keybinding" => messages.keybinding_usage,
        "app" => APP_HELP,
        "window" => WINDOW_HELP,
        "action" => {
            return Some(format!(
                "{ACTION_LIST_USAGE}{}\n{}\n",
                messages.action_describe_usage, messages.action_run_usage
            ));
        }
        "events" => EVENTS_HELP,
        "history" => HISTORY_HELP,
        "bookmark" => BOOKMARK_HELP,
        "accounts" => ACCOUNTS_HELP,
        "open" => OPEN_HELP,
        "ghostty" => GHOSTTY_HELP,
        "errors" => ERRORS_HELP,
        "team" => TEAM_HELP,
        _ => return None,
    };
    Some(format!("{}\n", text.trim_end()))
}

const APP_FOOTER: &str = "\
The cmux app answers this scope: run it inside a cmux terminal, with the cmux
bundled in the app, or with --app-socket <path>. Other words run the app
action with that CLI name: `cmux action list --noun {scope}` lists them.
";

const APP_HELP: &str = "\
usage: cmux app ping | identify | capabilities
       cmux identify | ping | capabilities      (the classic spelling, same answer)
       cmux app renderers [--interval-ms <n>]   (Chromium renderer pids, their pages and tabs)
       cmux app renderers profile --browser <id> [--seconds <n>]  (one cmux page's heap and CPU profile; needs defaults key CMUXPageProfiler)
       cmux app chat perf --tab <tab> [--seconds <1-60>]  (a chat's frames and record-to-paint times)
       cmux app chat memory [--empty-tab <tab>] [--empty-bytes <n>]  (each chat page's memory, the app's and daemon's, and the ratio to an empty chat)
       cmux app chat perf --page-source         (how each chat page was made: warm spare, kept, cold and why)
       cmux app remote-views [--tab <tab>]      (Cloud desktop tabs: viewer, connected, who has control)
       cmux app mac-screens [--tab <tab>]       (Mac Screen tabs: state, error, frame size, first frame ms, fps, round trip, drops; --tab takes a tab id)
       cmux app mac-screen-replay --path <movie> [--tab <tab>] [--frames <1-120>] [--loops <N>] [--timeout <s>]  (plays a recorded screen share in a Screen Sharing tab, no host; prints decode_present p50 once the frames are presented)
       cmux app clicks [--limit <n>]            (your last clicks: the window each reached, what took it, the page's focus)
       cmux app machines [--no-refresh]         (the Machines section's machines and their link state)
       cmux app hangs [--limit <n>]             (main-thread stalls: counts over 100 and 250 ms, max, busy share)
       cmux app try . [--from APP] | . --extract | . --stop  (your working tree in a copy of your NIGHTLY: no dev build)
       cmux app try <PR|branch|sha> [--dry-run] | undo | status  (another commit's cmux in this app, live when it can)
       cmux app versions [--limit N]            (the recent builds: * this one, kept, pulled)
       cmux app use previous|next|latest|<build>  (go back or forward to that build, every session kept)
       cmux app try ours/<branch> [--dry-run]   (our own branch's Release app, beside your cmux)
       cmux app try <PR|branch|sha> --beside    (a second copy with its own bundle id and data; default for a branch, --in-place opts out)
       cmux app try <share link> [--dry-run]    (a build someone shared, beside your cmux)
       cmux app share [--app APP] [--bundle] [--dry-run]  (the build you run, as one `cmux app try` line: a SHA when it can)
       cmux app join-line [--mint] [--name <name>] [--no-open]  (Add Device's join line)
       cmux app launch-times [--limit <n>] [--file <path>] [--phases]  (the last launches' times and phases, from a file; no app needed)
       cmux app health [--since-ms <ms>] [--open-chat] [--json]  (chat, model picker, relay refusals, terminal echo; exit 1 on a failure)
       cmux app web-pieces check --state <dir> --channel <channel> [--offline] | status --state <dir>  (what each web piece of a web update serves; no app needed)
       cmux app publish [NAME] [--port P] [--cmd CMD] [--dir DIR] [--ref REF] [--include-dirty] [--share team]
                                                (this Cloud machine's preview as a new app version; no app needed)
       cmux app versions NAME | rollback NAME [--to N] | ls  (published apps on this machine)
       cmux app call <method> [<json-object>]   (debug builds only)
       cmux app <verb...> [--<argument> <value>]...";

const WINDOW_HELP: &str = "\
usage: cmux window list
       cmux window record [--target <id>] [--seconds <1-60>] [--fps <1-60>] [--out <file.mp4|folder>]
                                        (a clip of the window, no Screen Recording permission)
       cmux window <verb...> [--target <id>]   (an app action)";

const ACTION_LIST_USAGE: &str =
    "usage: cmux action list [--category <category>] [--noun <noun>] [--available]\n";

const EVENTS_HELP: &str = "\
usage: cmux events [--after <seq>] [--name <name>]... [--category <category>]...
       [--no-heartbeats] [--timeout <duration>]
       [--until <name>|<prefix>*] [--match <path>=<value>]...
Prints one JSON line per app event until interrupted.
--timeout 30s|5m|1500ms|<seconds>  stop then: exit 124; --json/--jsonl print a
  last line {\"type\":\"timeout\",\"timed_out\":true,\"waited_ms\":...}.
--until <name>  wait for one event and print only it, then exit 0: an exact
  name (action.catalog.changed) or a prefix ending in * (mobile.*). Waits on
  workspaces and agents: cmux agents events --until workspace.changed.
--match <path>=<value>  (repeatable, with or without --until) the event's
  field at a dotted path equals value: payload.state=ready, seq=3.
A wait has no default timeout: agents pass --timeout. Start the wait before
the action it waits for, or pass --after <seq> so replayed events count.";

const HISTORY_HELP: &str = "\
usage: cmux history [--since 1h] [--kind <kind>] [--actor user|all|agent|chief] [--all] [--target <kind>] [--workspace <ws_…>] [--limit <n>] [--json]
       cmux history actions [--since 1h] [--kind <kind>] [--all] [--json]
         Read the user & agent action journal (workspace/tab/pane opens & closes, renames, splits,
         menu/shortcut commands, clicks, scrubbed shell commands, chat sends, and typing presence
         without keystrokes). Defaults to --actor user (only your own actions inside cmux);
         pass --all or --actor all|agent|chief to include agent/CLI/MCP actions.
       cmux history list [--kind <kind,...>] [--range <range>] [--profile <profile>] [--limit <n>]
       cmux history search <text> [--kind <kind,...>] [--range <range>] [--profile <profile>] [--limit <n>]
       cmux history remove <entry id>...
       cmux history remove-site <host> [--profile <profile>]
       cmux history clear-range --range <range> [--kind <kind,...>] [--profile <profile>]
       cmux history restore <restore id>
       cmux history <verb...>   (an app action: show, back, forward, reopen, clear, ...)
The session daemon keeps history, so these work while the app is closed.
Every removal of page visits answers a restore id. Removing or clearing a
closed item deletes it for good: it cannot be reopened.";

const BOOKMARK_HELP: &str = "\
usage: cmux bookmark list [--folder <folder>] [--profile <profile>] [--limit <n>]
       cmux bookmark search <text> [--folder <folder>] [--profile <profile>] [--limit <n>]";

const ACCOUNTS_HELP: &str = "\
usage: cmux accounts list
Lists the app's AI provider accounts; secrets are never printed.";

const OPEN_HELP: &str = "\
usage: cmux open <path|url>... [--workspace <ws_…>] [--focus [true|false]] [--no-focus]
       cmux open --as-text <file>... [--focus [true|false]] [--no-focus]
       cmux open - [--workspace <ws_…>] [--focus [true|false]] [--no-focus]
       cmux open --link [--caller <names>] [--target <target>] (<url>... | -)
URLs open as a browser tab where the caller is: in the column right of an
agent's chat, in a terminal's own pane. With --workspace the tab goes to that
workspace's pane, or, when that pane holds an agent chat, to the column right
of the chat (made when there is none), never among the chat's own tabs. Folders
open in a new workspace, files in the app. `open -` reads one http(s) URL per
stdin line, so a URL with a token never appears in argv; it checks every line
first and stops at the first URL the app refuses.
--as-text (or --source) opens HTML, SVG and Markdown files as their source in
the code editor instead of rendered; Edit Source and Open as Page on a tab
switch between the two (cmux browser edit-source, cmux file open-as-page).
--link opens each URL the way a program's browser in a cmux terminal does
(BROWSER=cmux-open-url): where the terminal.linkOpener setting says, a cmux
browser tab beside the caller by default. --caller names the programs that
asked (comma-separated, matched by caller: rules); --target picks the target
(cmux, system, chrome, app:<name>, ...) over the setting. A command: target
runs in this shell with the URL in CMUX_LINK_URL and on stdin; it opens the URL
itself, or prints a target on its first line.";

const ERRORS_HELP: &str = "\
usage: cmux errors [list] [--since <90s|15m|2h|3d>] [--source <source>]... [--level <level>]
                   [--text <text>] [--top] [--limit <n>] [--no-harvest]
       cmux errors clear [--fingerprint <fingerprint>]...
The app's error journal: its warnings, errors, faults and crashes, one entry
per kind with a count, first and last seen, and one redacted sample. Sources:
app, page:<page>, acpmux, acpmux-app, chief, crash, system:<subsystem>,
journal (`--source page` matches every page). --level shows that level and
worse (warning, error, fault, crash); --top orders by count instead of most
recent. Each list reads new log lines first unless --no-harvest. The journal
is under ~/Library/Application Support/<bundle id>/errors, at most about 8 MB.";

const TEAM_HELP: &str = "\
usage: cmux team invite --email <address>
       (the same as cmux home invite-to-team --email <address>)
Opens Invite to Team for the active team in the app, prefilled with the
address and the line that an agent asked. The dialog shows what one more
member costs the team; nothing is sent until the person clicks Send, and the
command waits for that answer (up to about 3 minutes).";

const GHOSTTY_HELP: &str = "\
usage: cmux ghostty diagnostics
The Ghostty config keys and keybind actions cmux does not apply.";
