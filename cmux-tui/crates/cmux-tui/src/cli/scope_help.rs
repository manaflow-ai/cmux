//! Help for the scopes `browser`, `notification`, `room`, `closed`, `git`,
//! `status` and `conversation`,
//! kept out of `cli.rs` for its line budget.

use super::{
    APP_ACTION_TOPIC, Surface, UsageError, app_action_help, completion, grammar_runs, internal,
    listed_scope, suggestion,
};

pub(super) const BROWSER_HELP: &str = "\
USAGE
  cmux browser open <url> [--workspace <selector>] [--screen <selector>]
    [--pane <selector>] [--name <value>] [--width-px <n> --height-px <n>]
  cmux browser list
  cmux browser profile list
  cmux browser profile create --name <name> [--color <value>] [--icon <value>]
    [--index <n>]
  cmux browser profile move --profile <id-or-name> --index <n>
  cmux browser profile proxy set --profile <id-or-name>
    --url http|https|socks5://host:port [--bypass <host,...>]
  cmux browser profile proxy clear --profile <id-or-name>
  cmux browser profile open <url> --profile <id-or-name> [--engine webkit|cef]
    [--pane <selector>] [--title <value>] [--background true|false]
  cmux browser <selector> show|navigate|back|forward|reload|activate
  cmux browser <selector> key|text [OPTIONS]
  cmux browser <selector> mouse|wheel --pointer-frame-seq <decimal> [OPTIONS]
  cmux browser <selector> attach|close [OPTIONS]
  cmux browser page|<tab_…> <verb> [ARGS]   Drive a page the cmux app hosts
    (`cmux browser page --help`)
  cmux browser right <verb> [ARGS] [--agent NAME]   The same verbs on the
    browser right of your own chat, in your own workspace (your own tab
    there, opened in a split there when needed; a Chief's is right of the
    Home chat; `cmux browser right release` gives it back)

browser open adds a browser tab, like
`cmux tab create browser --url <url> [--workspace <selector>]`: in the named
workspace, screen or pane, else the current one. --url <url> is the same as
the positional URL.

browser profile list shows each profile's id, name, color, icon and index,
never its cookies, history or site data. browser profile open opens a tab in
the profile, in the named pane, else the focused one; the URL must be http or
https. Without --engine the tab uses the browser.defaultEngine setting.
";

pub(super) const NOTIFICATION_HELP: &str = "\
USAGE
  cmux notification list [--limit <1..256>]
  cmux notification create --title <value> --body <value> [--subtitle <value>]
    [--level info|warning|error] [--terminal <term_id> | --workspace <ws_id>]
  cmux notification clear [--terminal <term_id> | --workspace <ws_id> |
    --notification <notification_id>]
  cmux notification ack --client <id> <notification_id>...
  cmux notification banners
  cmux notification open <banner-id>

clear without a scope clears every notification of the session;
--workspace clears that workspace's rows and those of its terminals;
--notification clears that one row. `cmux
notify` takes the flags of the macOS `cmux notify` (`cmux notify --help`).

banners and open ask the cmux app, not the session. banners lists the macOS
banners the app asked for, newest last, as JSON {banners: [{id, title,
subtitle, body, reply, approval, category, ...}], authorization}, each with
the app's number for the tab it opens; it moves no focus. open shows one
banner's tab, as a click on it does, and moves the app's focus there, then
answers {opened, ...} with that tab's number. An id banners does not list is
not_found and opens nothing. Only a tab's banner opens, and a web page's
banner runs none of the page's click handler: a passkey, pairing, attention
or Run banner acts on the person's own click, so opening one is
person_required.
";

pub(super) const ATTENTION_HELP: &str = "\
USAGE
  cmux attention request --tab <tab_…> --reason <text>
  cmux attention clear --tab <tab_…>
  cmux attention next [--after <tab_…>] [--focus]
  cmux attention list

request marks the tab where the person must act (confirm, log in, approve,
pick): the tab and its workspace show as needing them in every cmux client.
The reason is one line they read (at most 200 bytes). It never moves focus;
to take the person there when they ask, run `cmux tab <tab_…> focus`. The mark stays while they look at the tab and clears
when you clear it, when a browser tab goes to another page, or when the tab
closes. Name the workspace and tab by their titles when you talk to the person,
never by a ws_ or tab_ id.

next answers the tab the person should go to next, as JSON {target,
queue_length, focused}: tabs where they must act first (a request, a blocked
agent or program), then unread error and warning notifications, then
finished agent turns nobody viewed (kind done), then other unread ones (a
bell), each oldest first. target is the first entry, the most urgent one; with
--after it is the entry after that tab, wrapping to the first, so a loop that
passes the last target visits each entry once. null when nothing needs the
person. It moves focus only with --focus. A blocked entry's reason is the
agent's own message (the permission it asks for). list answers the whole
queue as {queue}. The TUI key `Ctrl-b a` (next-attention) visits the same
order from the tab the person looks at; `Ctrl-b A` lists it.
";

pub(super) const NOTIFY_HELP: &str = "\
USAGE
  cmux notify [--title <text>] [--subtitle <text>] [--body <text>]
    [--surface <term_id>|current] [--workspace <ws_id>|current]
    [--reply] [--desktop true|false]
  cmux notify --clear [--surface <term_id>|current] [--workspace <ws_id>|current]

The flags of the macOS `cmux notify`. The notification belongs to the caller's
terminal unless --surface names another terminal or --workspace names a
workspace (--workspace current asks for a session-level row). --clear
--workspace <ws_id> clears that workspace's notifications and those of its
terminals; --workspace current clears the whole session. --title defaults to \"Notification\". --reply asks for a
banner with a Reply field when the notification belongs to a terminal: its
text is typed into that terminal, then Return. --desktop false posts no
banner. --window and --id-format are accepted and ignored.
";

pub(super) const STATUS_HELP: &str = "\
USAGE
  cmux status set [KEY] (TEXT | --label <text>) [--target <ws_…>|current]
    [--state busy|waiting|success|error|info] [--progress 0.4|40%]
    [--style arc|native|dot|none] [--ttl 30s] [--pid <n>] [--keep | --owner none]
  cmux status clear [KEY] [--target <ws_…>|current] [--all]
  cmux status list [--target <ws_…>|current | --all]
  cmux status run [--label <text>] [--target <ws_…>|current] [--badge-ttl 8s] -- CMD …
  cmux status wait KEY [--target <ws_…>|current] [--until settled|cleared|state=<s>]
    [--timeout <500ms|30s|5m>]

Loading indicators for scripts and agents, shown on the workspace's sidebar
row. A shorthand for `cmux workspace [<ws>] status …`: the target is the
caller's terminal (its workspace), else the current workspace.

KEY defaults to cli:<terminal>, so repeated sets from one terminal replace each
other. An entry set from a terminal belongs to that terminal and goes when it
closes; --pid ties it to a process instead, --ttl ends it after that long, and
--keep (or --owner none) keeps it until cleared. clear without KEY clears the
default key; --all clears every entry of the workspace. list --all lists the
entries of every workspace.

run marks the entry busy and owned by this process (a killed CLI leaves no
spinner), runs CMD with the terminal's input and output, then shows success or
error with the exit code and duration for --badge-ttl, and exits with CMD's
status (128 + signal when a signal ended it).

wait blocks until the entry KEY holds --until, following the session's events
(no polling), and prints it. settled, the default, returns when the entry is
gone (cleared, its owner ended or its TTL passed) or shows success (exit 0),
or shows error (exit 1); cleared waits for the entry to go; state=<s> for that
state. A passed --timeout exits 124.
";

pub(super) const ROOM_HELP: &str = "\
USAGE
  cmux room list
  cmux room create --name <value> [--color <value>] [--icon <value>] [--theme <value>] [--index <n>]
  cmux room <room> update [--name <value>] [--color <value>|--clear-color]
    [--icon <value>|--clear-icon] [--theme <value>|--clear-theme]
    [--browser-profile <id>|--clear-browser-profile]
    [--default-session <id>|--clear-default-session]
  cmux room <room> delete [--move-to <room>]
  cmux room <room> move --index <n>
  cmux room <room> follow --sessions <session,...>
  cmux room <room> pin --workspace <selector>
  cmux room unpin --workspace <selector>

Rooms are personal views of this Mac's home session. A room shows the
workspaces pinned to it and the unpinned workspaces of the sessions it
follows; --sessions is the complete follow set (\"\" follows none). A
workspace is pinned to at most one room. A room is named by its id or exact
name.
";

pub(super) const CLOSED_HELP: &str = "\
USAGE
  cmux closed list [--window <install/window>] [--limit <n>]
  cmux closed reopen [--window <install/window>]
  cmux closed reopen --tab <tab> [--fallback-pane <pane>]
  cmux closed reopen --workspace <ws>
  cmux closed <closed> reopen [--window <install/window>] [--members <i,j,...>] [--fallback-pane <pane>]
  cmux closed <closed> delete [--members <i,j,...>]
  cmux closed clear [--since-ms <unix-ms>] [--before-ms <unix-ms>] [--keep-newest <n>]

The session keeps every close as one group: a bulk close (a tab group, the
tabs to the right) is one group. Reopen restores the whole group, each tab in
its pane at its old index, each screen in its workspace, each workspace as a
new workspace. Without an id, reopen takes the newest group of the window, else
the newest group of a closed window, never a group of another open window.
--members reopens only those members; the rest stay in the group.
--tab reopens the closed tab under its own id (a cmux://tab/ link to it keeps
working), from the newest group that holds it. A tab whose pane and workspace
are gone opens in --fallback-pane, else in the session's focused pane.
delete and clear remove groups permanently (and their terminal archives; the
journals keep what they recorded); clear --since-ms removes only the groups
closed at or after that time, --before-ms only those closed before it, and
--keep-newest every group but the newest n (retention by age and by count).
";

pub(super) const SPACE_HELP: &str = "\
USAGE
  cmux space list [--json]
  cmux space new <name> [--json]
  cmux space switch <name> [--json]
  cmux space rename <old-name> <new-name> [--json]
  cmux space move workspace <workspace> <space> [--json]
  cmux space move tab <tab> <space> [--json]
  cmux space close <name> [--json]
";

pub(super) const PROJECT_HELP: &str = "\
USAGE
  cmux project actions [PATH] [TARGET] [--no-global] [--json]

  The actions of the project a folder is in: <project>/.cmux/actions.json
  ({\"actions\": {NAME: ACTION}}, the shape of the global actions in
  cmux-next.json), then the global actions it does not replace by name.
  The project is the nearest folder up with .cmux/actions.json, up to the
  repository root, never the home folder. Listing never runs anything; the
  app runs an action in the project root when you pick it.

TARGET
  PATH or --path <path>  A file or folder in the project
  --workspace <selector> The working directory of the workspace's current terminal
  --screen <selector>    ... of the screen's current terminal
  --pane <selector>      ... of the pane's current terminal
  --tab <selector>       ... of the tab's terminal
  --terminal <selector>  ... of the terminal
  Without one, the current directory.

OPTIONS
  --no-global            Only the project's own actions
";

pub(super) const GIT_HELP: &str = "\
USAGE
  cmux git status [TARGET]
  cmux git diff [TARGET] [--scope <scope> | --scope commits --base <commit> --head <commit>]
    [--patch] [--max-patch-bytes <n>]
    [--max-files <n>] [--context-lines <n>] [--after-path <path>]
    [--patch-offset <n> [--patch-revision <revision>]] [<path>...]
  cmux git fingerprint [TARGET] [--scope uncommitted|unstaged|staged|branch]
  cmux git branches [TARGET] [--limit <n>]
  cmux git files [TARGET] [--limit <n>] <query>...
  cmux git list [TARGET] [--limit <n>]
  cmux git checkpoint create [TARGET] [--untracked eligible | <untracked-path>...]
    [--exclude <path,...>] [--reason manual|handoff|turn] [--max-bytes <n>]
    [--max-files <n>] [--expected-repository <id>] [--expected-worktree <id>]
  cmux git checkpoint get [TARGET] <checkpoint> | --key <idempotency-key>
  cmux git checkpoint list [TARGET] [--cursor <cursor>] [--limit <n>] [--candidates]
  cmux git checkpoint pin [TARGET] <checkpoint> --pin <pin-id> --reason <text>
  cmux git checkpoint unpin [TARGET] <checkpoint> --pin <pin-id>
  cmux git checkpoint diff [TARGET] <from> [<to>] [--only <path,...>] [--patch]
    [--max-patch-bytes <n>] [--max-files <n>] [--context-lines <n>]
    [--after-path <path>] [--patch-offset <n> [--patch-revision <revision>]]
  cmux git commit [TARGET] --message <text> [--all [--include-untracked]] [--amend]
    [--no-verify] [--expected-head <commit>] [<path>...]
  cmux git push [TARGET] [--remote <name>] [--branch <name>]
    [--set-upstream | --no-set-upstream] [--expected-head <commit>]
  cmux git worktree create [TARGET] [--name <name>] [--base <revision>]
  cmux git worktree apply [TARGET]
  cmux git worktree remove [TARGET] [--discard]
  cmux git worktree setup [TARGET] [--since <offset>]
  cmux git review start [TARGET] <pull-request-url>
  cmux git review comment [TARGET] --file <path> --line <n> [--start-line <n>]
    [--side new|old] --message <text>
  cmux git worktree setup run [TARGET] [--approve <fingerprint>]
  cmux git comments list [--root <path>]
  cmux git comments save [--root <path>] --comment <json-object>
  cmux git comments delete [--root <path>] <comment-id>... [--versions-json <json-object>]
  cmux git comments send [--root <path>] <comment-id>... --acp-session <id> --text <prompt> --versions-json <json-object>

TARGET
  --path <path>          A file or folder in the repository
  --workspace <selector> The working directory of the workspace's current terminal
  --screen <selector>    ... of the screen's current terminal
  --pane <selector>      ... of the pane's current terminal
  --tab <selector>       ... of the tab's terminal
  --terminal <selector>  ... of the terminal
  Without one, the current directory.

SCOPES
  uncommitted  The working tree against HEAD, with untracked files (default)
  unstaged     The working tree against the index, with untracked files
  staged       The index against HEAD
  committed    HEAD against its first parent
  branch       The working tree against the merge base with the base branch,
               with untracked files
  commits      --head against its merge base with --base (a pull request's
               change), both full commit ids already in the repository;
               nothing is fetched

status prints the branch, upstream, how far it is ahead and behind, the base
branch (the one a worktree create recorded for the branch, else origin's
default branch, else main or master), and in a linked worktree its main
checkout. diff prints each changed file's status and line counts; --patch
adds each file's patch from its first @@ line, cut at --max-patch-bytes
(262144 by default). At most --max-files files (500) are listed; the rest are
counted, and --after-path with the reply's next_path lists the next page.
With --patch and one file path, --patch-offset reads that file's whole patch
in pages from a byte offset (start at 0); pass the first page's revision as
--patch-revision to read the later pages. Paths are relative to the repository
root and taken literally.

fingerprint prints 64 hex digits that stay equal while the diff of --scope
(uncommitted by default) stays equal. It makes no patch: it lists the changed
and untracked files and hashes only those whose stat entry moved.

branches lists local branches, then remote-tracking ones, newest commit first:
each one's ref and commit, and for a local branch its upstream and how far it
is ahead and behind. At most --limit (200, up to 1000) are printed. It also
suggests the bases a branch diff may compare with: the base a worktree create
recorded for the branch, origin's default branch (else main or master), then
the upstream of HEAD's branch.

files lists the files under the target folder whose path contains the query's
characters in order (case-insensitive, spaces ignored), best first: tracked
files and untracked files that are not ignored. At most --limit (50, up to
200) are printed, relative to the folder searched.

list (or ls) lists the immediate children of the target folder, as a file explorer
shows them: folders first, then files, by name. A child is listed when git
knows a file at or under it (tracked, or untracked and not ignored); a
submodule is a folder. At most --limit (2000, up to 5000) are printed.

checkpoint create stores the index, the tracked worktree files and the named
untracked files (or every eligible one) under refs/cmux/checkpoints/ without
changing HEAD, the index or the worktree. Ignored, credential-like and
oversized files are skipped and reported. A reused --idempotency-key replays
the first result; get --key recovers it. Checkpoints expire after 7 days unless
pinned; pins beginning handoff: or restore: belong to cmux. checkpoint diff
lists what changed from one checkpoint to a later one, or to the working tree
now when <to> is left out, in the shape of diff.

commit and push run git as in your terminal, with your hooks, identity and
credentials, but never prompt and stop after 120 s. commit commits the named
paths, every tracked change with --all (and untracked files with
--include-untracked), or else the index as it is. push pushes the branch's
commit to the branch of the same name, never forced, and sets its upstream
when it has none. --expected-head refuses when HEAD moved since you read it.

worktree create makes a worktree for a chat at ~/.cmux/worktrees/<project>/<name>
on a new branch cmux/<name> from --base (the current branch by default), and
records the base as branch.cmux/<name>.cmuxBase. A taken name gets the next free
suffix (-2, -3, ...); without --name it is chat-<random>. Your checkout is left
as it is.

worktree apply, run in such a worktree, brings everything it changed since its
recorded base (commits, edits and new files; not submodules) to the main checkout
as uncommitted changes. HEAD and the index stay; it is refused when the main
checkout has changes of its own (or untracked files) at those paths, or when the
work does not apply cleanly there.

worktree remove, run in such a worktree, removes it (with its ignored files) and
the cmux/<name> branch worktree create made. It is refused while the worktree has
uncommitted changes or commits on no other branch or remote, unless --discard.
The main checkout is never removed. Before it goes, the project's teardown runs.

worktree setup shows the project's worktree recipe (.worktreeinclude,
.cmux/worktree.toml and the saved one) and, in a worktree worktree create made,
its setup: state, port and output (from byte --since). A setup or teardown
command from the repository's own files waits (awaiting_approval) until you
approve the recipe you read: worktree setup run --approve with its
recipe.approval.fingerprint. worktree setup run also runs a failed, timed-out
or interrupted setup again; it never starts one while one runs.

review start checks a GitHub pull request out into a worktree of its own
(review-<number>, as worktree create makes one) at its head, with gh pr view and
git fetch from the remote of TARGET's repository that is the pull request's.
Its base is the merge-base with the pull request's base branch, so the diff
viewer's branch scope shows the pull request's change. It prints the folder and
the diff command. Run it again on the same head to get the same worktree back.

review comment, run in such a worktree, leaves one draft review comment on the
named lines, which the diff viewer shows at once: on the pull request's version
(--side new, the default) or the base's (--side old, for a removed line). Only
lines the pull request's diff shows take a draft; the refusal lists the ones that
do. The person edits or drops the drafts in the diff viewer and posts them to
GitHub as one review from there; nothing here posts.

comments are the diff page's review comments, kept by the session host for a
worktree root (--root, the current directory by default; give the worktree's
top folder, as the diff page does). list prints them. save adds the comment
object (filePath, side, startLine, endLine, message, ...), or replaces the
saved one whose id it names; the session host sets createdAt and updatedAt.
delete removes the named comments; --versions-json maps an id to the updatedAt
you read, so a comment edited since then is kept.
";

/// Levenshtein distance, for "did you mean" scope suggestions.
pub(super) fn edit_distance(left: &str, right: &str) -> usize {
    let right = right.chars().collect::<Vec<_>>();
    let mut previous = (0..=right.len()).collect::<Vec<_>>();
    for (row, left) in left.chars().enumerate() {
        let mut current = vec![row + 1];
        for (column, right) in right.iter().enumerate() {
            current.push(
                (current[column] + 1)
                    .min(previous[column + 1] + 1)
                    .min(previous[column] + usize::from(left != *right)),
            );
        }
        previous = current;
    }
    previous[right.len()]
}

pub(super) const CONVERSATION_HELP: &str = "\
USAGE
  cmux conversation list
  cmux conversation <conv_id> get [--tail <0..500>]
  cmux conversation <conv_id> history --before-seq <n> --limit <1..500>
  cmux conversation search <words>... [--limit <1..100>]
  cmux conversation <conv_id> send --text <text> | --parts-json <json>
    [--reply-to <msg_id> [--reply-part <n>]]
  cmux conversation <conv_id> events [--tail <0..500>] [--cursor-rev <rev>]

The conversations of this session that you take part in (Home and the Chief).
send writes as you; Home shows it at once. events streams the conversation:
a snapshot, then each commit, typing and the Chief's live reply drafts, one
JSON line each with --jsonl. `cmux chief` is the chat on top of these.
";

pub(super) fn unknown_scope(scope: &str, surface: Surface) -> UsageError {
    // A scope the root help lists whose own dispatcher did not take these
    // words (`cmux identify zzz`, `cmux device zzz`): the scope is real, the
    // words are not; name its help (docs/cli-conventions.md in cmuxterm-hq).
    if surface == Surface::Cmux
        && listed_scope(crate::localization::catalog().local_server.cmux_root_help, scope)
    {
        return UsageError::new(format!(
            "unknown or incomplete {scope} command; run `cmux {scope} --help` for its commands"
        ));
    }
    // The resource parser owns only part of the public CLI. Its typo hints
    // should include the same visible scopes as root help (and completion),
    // including scopes handled by earlier dispatchers. Keep this advisory:
    // adding a suggestion does not change the command's execution path.
    let root_scopes = if surface == Surface::Cmux {
        completion::rows(crate::localization::catalog().local_server.cmux_root_help)
    } else {
        Vec::new()
    };
    let candidates: Vec<&str> = if root_scopes.is_empty() {
        surface.scopes().to_vec()
    } else {
        root_scopes.iter().map(String::as_str).collect()
    };
    let suggestion =
        internal::classic_verbs::resource_command(scope).or_else(|| suggestion(scope, &candidates));
    UsageError::new(crate::localization::catalog().local_server.unknown_scope(scope, suggestion))
}

#[cfg(test)]
mod scope_suggestion_tests {
    use super::*;

    #[test]
    fn unknown_scope_suggests_public_scopes_owned_by_early_dispatchers() {
        for (typo, expected) in [
            ("comptuer-use", "computer-use"),
            ("customzie", "customize"),
            ("workfow", "workflow"),
            ("wrkspace", "workspace"),
        ] {
            let error = unknown_scope(typo, Surface::Cmux);
            assert!(error.0.contains(&format!("`{expected}`")), "{error}");
        }
        let error = unknown_scope("projecton", Surface::Cmux);
        assert!(!error.0.contains("`projection`"), "{error}");
        let error = unknown_scope("projecton", Surface::CmuxTui);
        assert!(error.0.contains("`projection`"), "{error}");
    }
}

/// Select the same existing resource help topic for prefix help and --help.
/// This only chooses text; it never dispatches the requested command.
pub(super) fn resource_topic(command_args: &[String], surface: Surface) -> Option<String> {
    let words = command_args
        .iter()
        .take_while(|value| value.as_str() != "--")
        .filter(|value| !value.starts_with('-'))
        .map(String::as_str)
        .collect::<Vec<_>>();
    match words.as_slice() {
        ["server", action, ..]
            if matches!(
                *action,
                "start" | "ensure" | "status" | "stats" | "stop" | "restart" | "reload-config"
            ) =>
        {
            Some(format!("server {action}"))
        }
        [scope @ ("workspace" | "screen" | "pane" | "tab"), .., "rename"] => {
            Some(format!("{scope} rename"))
        }
        ["machine", "ls" | "list"] => Some("machine ls".to_owned()),
        // `cmux machine reconnect --help`: an app verb the grammar does not run gets its own
        // help, not the scope's (the Cloud and remote command matrix).
        [scope, verb @ ..]
            if !verb.is_empty()
                && app_action_help::has_section(scope)
                && app_action_help::verb_help(scope, &verb.join(" ")).is_some()
                && !grammar_runs(command_args, surface) =>
        {
            Some(format!("{scope} {}{APP_ACTION_TOPIC}", verb.join(" ")))
        }
        [scope, ..] if surface.accepts(scope) || app_action_help::has_section(scope) => {
            Some((*scope).to_string())
        }
        _ => None,
    }
}

/// Exact nested action help requested with a trailing help flag. Chat's prompt
/// parser would otherwise consume the words. Only the catalog's own offered
/// command names qualify; forwarded arguments and prompt text stay untouched.
#[cfg(unix)]
fn nested_action_help(scope: &str, rest: &[String]) -> Option<String> {
    let (last, verb) = rest.split_last()?;
    if !matches!(last.as_str(), "-h" | "--help")
        || verb.len() < 2
        || verb.iter().any(|word| word.starts_with('-'))
    {
        return None;
    }
    app_action_help::verb_help(scope, &verb.join(" "))
}

#[cfg(unix)]
pub(super) fn print_nested_action_help(scope: &str, rest: &[String]) -> Option<i32> {
    let help = nested_action_help(scope, rest)?;
    print!("{help}");
    Some(0)
}

#[cfg(unix)]
pub(super) fn print_chat_scope_help() -> i32 {
    use super::chat_start::USAGE;
    let usage = app_action_help::append("chat", USAGE);
    print!("{}", usage.as_deref().unwrap_or(USAGE));
    0
}

#[cfg(test)]
mod help_topic_parity_tests {
    use super::*;
    use crate::cli::{ParsedCommand, parse};

    #[cfg(unix)]
    #[test]
    fn nested_action_help_accepts_only_an_exact_help_request() {
        let words = |args: &[&str]| args.iter().map(|word| (*word).to_owned()).collect::<Vec<_>>();
        assert!(nested_action_help("chat", &words(&["channel", "create", "--help"])).is_some());
        assert!(nested_action_help("chat", &words(&["channel", "create", "-h"])).is_some());
        for args in [
            &["channel", "create"][..],
            &["channel", "create", "--", "--help"][..],
            &["channel create", "--help"][..],
            &["channel", "unknown", "--help"][..],
        ] {
            assert!(nested_action_help("chat", &words(args)).is_none(), "{args:?}");
        }
    }

    #[test]
    fn prefix_help_matches_suffix_help_for_resource_verbs() {
        for (words, expected) in [
            (&["daemon", "stats"][..], "server stats"),
            (&["workspace", "rename"][..], "workspace rename"),
            (&["tab", "current", "rename"][..], "tab rename"),
            (&["machine", "list"][..], "machine ls"),
            (&["machine", "reconnect"][..], "machine reconnect app-action"),
            (&["chat", "channel", "create"][..], "chat channel create app-action"),
        ] {
            let prefix = std::iter::once("help")
                .chain(words.iter().copied())
                .map(str::to_owned)
                .collect::<Vec<_>>();
            let suffix = words
                .iter()
                .copied()
                .chain(std::iter::once("--help"))
                .map(str::to_owned)
                .collect::<Vec<_>>();
            for args in [prefix, suffix] {
                let Ok(ParsedCommand::Help(Some(topic))) = parse(&args, Surface::Cmux) else {
                    panic!("expected help for {args:?}");
                };
                assert_eq!(topic, expected, "{args:?}");
            }
        }
    }
}
