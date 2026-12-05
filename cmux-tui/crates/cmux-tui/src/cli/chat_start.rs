//! `cmux chat [--on TARGET] [flags] [PROMPT]`: start an agent chat, here by default, or on a
//! device, a Cloud VM or in cmux Cloud (Leo, 2026-11-07: "the goal is like... cmux chat is normal,
//! and cmux chat with the flag/arguments can separate if you want it on a different
//! device/vm/cloud/whatevret"; the one-flag shape, Leo, 2026-11-07: "i think this will be good").
//!
//! One flag, `--on`, whose value decides the kind of target, so it is learned once for every verb
//! that runs something somewhere:
//!
//! - no `--on` (and no `CMUX_ON` and no `chat.on` setting), or `--on auto`: Auto
//!   (`auto_place`): right here when acpmux's placement says this machine has room, else a new
//!   Cloud VM when signed in with Cloud on, else here all the same;
//! - `--on here`: right here, as `cmux agents chat new` starts it (a chat tab in the app, in
//!   this machine's acpmux);
//! - `--on vm`: my Cloud VM: my one VM (or the one running of several), a new one when I have
//!   none (`my_vm`);
//! - `--on cloud`: cmux Cloud decides where it runs (Leo, 2026-11-07: "in the future, the cloud
//!   kind of namespace will be a bit reserved"), and never asks which VM: today always a new one
//!   (`cloud_vm`); the answer's `placement` (`vm:ID`) names
//!   what it chose, so nothing depends on `cloud` meaning a VM;
//! - `--on vm:new`: a new Cloud VM; `--on vm:ID|NAME`: the app's existing Cloud VM with that id,
//!   or the one VM with that title, never one made for it. Both are the run `cmux cloud
//!   start-chat` does (cloud_start_chat.rs), which stays as that run's old name;
//! - `--on DEVICE`: a device of the daemon's machine catalog by its id, or the one device with
//!   that name. It goes through the SDK's [`cmux::resolve_chat_target`] first, with the catalog
//!   and the app's cloud sign-in read now, so a device the person may not use, one that does not
//!   run agent chats or one not running is refused before anything starts. This Mac and a Cloud
//!   VM have their routes; for any other name the catalog does not route (none of its devices,
//!   or one with no route of its own) the chat starts on the acpmux peer with exactly that name,
//!   as New Agent Chat's Environment picker starts one (`agents chat new --peer`, read from the
//!   same acpmux's `_acpmux/peers` now), else on a joined machine of that name (below). Nothing
//!   here keeps a device list of its own.
//! - `--on MACHINE` or `--on joined:ID`: a machine joined to the account (`cmux machine add`)
//!   that only the mesh hub reaches, by its name or account id. acpmux starts the chat there and
//!   picks the carrier (joined.rs); a device name in the catalog is matched first. A machine
//!   acpmux reaches itself (`acpmux machine add HOST`, an ssh or direct peer) is one too, by its
//!   acpmux name: every machine `cmux acp machine ls` lists is a target.
//!
//! `CMUX_ON` names the target when `--on` is absent, as `DOCKER_CONTEXT` does, and the app's
//! `chat.on` setting (`cmux config set on cloud`) when both are: `--on` > `CMUX_ON` > `chat.on` >
//! here ([`pick_target`]). The setting is read from the app (`settings.get`) only then. No app (CI,
//! a headless VM) is here at once; a live app that is only slow is waited for, since its answer
//! decides where the chat runs ([`read_setting`]). A refusal says what to run next. `cloud`,
//! `here`, `vm` and `vm:…` are selectors, never device names: a device called "cloud" is reached
//! by its id.

use std::os::unix::net::UnixStream;
use std::time::Duration;

use cmux::{CallKind, ChatTarget, ChatTargetRefusal};
use cmux_json::JsonGet as _;
use serde_json::{Value, json};

use super::agents::turn::{self, Begin};
use super::cloud_start_chat::{self, Machine};
use super::{GlobalArgs, OutputMode, UsageError};
use cloud_vm::{cloud_vm, my_vm};
use cmux_cloud_start_core::machine_repo::Repo;

mod brief;
pub(crate) mod cloud_token;
mod cloud_vm;
mod fallback;
mod local_repo;
pub(super) mod topic;

/// This command's flags that take the next word as their value.
const TAKES_VALUE: &[&str] = &[
    "--on",
    "--prompt",
    "-p",
    "--agent",
    "--harness",
    "--model",
    "--effort",
    "--mode",
    "--cwd",
    "--from-folder",
    "--repo",
    "--name",
    "--timeout",
    "--attach",
    "--environment",
    "--brief",
    "--done-merged",
    "--done-in-nightly",
    "--done-readback",
    "--account",
    "--topic",
    "--size",
    "--snapshot",
    "--team",
];

/// `--wait` and `--no-wait` take no value in `cmux chat …` and `cloud start-chat` (unlike
/// `terminal send --wait none`), so the global scan reads the word after them as its own:
/// `cmux chat send S --wait -- --json` keeps `--` and sends "--json". (`vm start-chat` is
/// refused for `cmux chat --on vm:…`, vm.rs.)
pub(super) fn own_switch(command: &[String], flag: &str) -> bool {
    let ours = match command {
        [scope, ..] if scope == "chat" => true,
        [scope, verb, ..] => scope == "cloud" && verb == "start-chat",
        _ => false,
    };
    ours && matches!(flag, "--wait" | "--no-wait")
}

/// The `chat` verbs other modules own (chief/chat_scope.rs, chat_cd.rs, chat_move.rs,
/// chat_pause.rs and the app's `chat …` actions).
pub(super) const OTHER_VERBS: &[&str] = &[
    "send", "cd", "move", "pause", "resume", "read", "wait", "list", "create", "replies", "colors",
];

/// A lone word after `chat` that is a CLI verb, not a prompt (ask-cbd4994acf): `cmux chat ls`
/// and `acpmux chat stop` started a chat whose prompt was "ls" or "stop". Each one is refused
/// with the command it meant; a one-word prompt still runs as `chat new WORD`.
pub(super) const VERB_NOT_PROMPT: &[(&str, &str)] = &[
    ("ls", "cmux chats ls"),
    ("show", "cmux info CHAT"),
    ("info", "cmux info CHAT"),
    ("status", "cmux info CHAT"),
    ("state", "cmux agents chat state CHAT"),
    ("last", "cmux last CHAT"),
    ("tail", "cmux last CHAT"),
    ("log", "cmux last CHAT"),
    ("logs", "cmux last CHAT"),
    ("history", "cmux history CHAT"),
    ("search", "cmux search QUERY"),
    ("stop", "cmux stop CHAT"),
    ("close", "cmux stop CHAT"),
    ("kill", "cmux stop CHAT"),
    ("rm", "cmux stop CHAT"),
    ("delete", "cmux stop CHAT"),
    ("open", "cmux chats open CHAT"),
    ("attach", "cmux chats open CHAT"),
    ("roots", "cmux chats roots"),
];

/// The list spellings acpmux answers, typed to cmux (ask-cbd4994acf), rewritten in place before
/// dispatch; true when one was. `chat ls …` is `chats ls …` (it started a chat whose prompt was
/// "ls"); `agents ls|list …` is `agent ls …`, the engine's session list (`acpmux ls`).
/// `session ls` stays the mux daemon's, and `sessions …` is the agent session ledger
/// (sessions_cli.rs, docs/program-resume.md).
pub(crate) fn list_spellings(raw_args: &mut Vec<String>) -> bool {
    let at = raw_args.iter().take_while(|word| word.starts_with("--") && *word != "--").count();
    let word = |i: usize| raw_args.get(i).map(String::as_str);
    let (head, next) = (word(at), word(at + 1));
    let listed = matches!(next, Some("ls" | "list"));
    match head {
        Some("chat") if next == Some("ls") => put(raw_args, at, "chats"),
        Some("agents") if listed => {
            put(raw_args, at, "agent");
            put(raw_args, at + 1, "ls");
        }
        _ => return false,
    }
    true
}

/// Writes `word` over `args[at]`, a word [`list_spellings`] just read there.
fn put(args: &mut [String], at: usize, word: &str) {
    if let Some(slot) = args.get_mut(at) {
        word.clone_into(slot);
    }
}

/// The refusal for `chat VERB` when VERB is a CLI verb on its own ([`VERB_NOT_PROMPT`]).
pub(super) fn verb_not_prompt(words: &[String]) -> Option<UsageError> {
    let [word] = words else { return None };
    let (_, meant) = VERB_NOT_PROMPT.iter().find(|(verb, _)| verb == word)?;
    Some(UsageError::new(format!(
        "`chat {word}` is no chat verb, and no chat was started: run `{meant}`; a one-word prompt is `cmux chat new {word}`"
    )))
}

/// The environment variable that names the target when `--on` is absent.
pub(super) const TARGET_ENV: &str = "CMUX_ON";

/// The app setting that names the target when `--on` and `CMUX_ON` are both absent
/// (`cmux config set on TARGET` writes it; settings.rs reads `on` as this key).
pub(super) const TARGET_SETTING: &str = "chat.on";

/// How long a live app is waited for in all while it answers the `chat.on` read with a passing
/// refusal (`busy`, its own request deadline): the app bounds each request itself, so this counts
/// only asks it refused. A loaded host (load 136 on 15 cores, 2026-11-04) passed the app's 2 s
/// request deadline with both healthy.
const SETTING_WAIT: Duration = Duration::from_secs(30);

/// How long the catalog read may take.
// timeout: a daemon that never answers the catalog read fails the start with an error.
const CATALOG_TIMEOUT: Duration = Duration::from_secs(10);

/// What a refusal says to run next.
const LIST_DEVICES: &str = "run `cmux machine list` for your devices and their ids";
const LIST_VMS: &str = "run `cmux vm ls` for your VMs, or use --on vm:new";

/// `--account` and `--make-room` refused for a chat that does not start a Cloud machine.
const CLOUD_START_ONLY: &str = "--account, --make-room, --size, --snapshot and --team pick, size and make room for a Cloud machine: \
     use them with --on cloud, vm, vm:new, vm:new:NAME or vm:ID|NAME";

/// `cmux chat --help` (chat_start/usage.txt).
pub(super) const USAGE: &str = include_str!("chat_start/usage.txt");

/// A parsed `cmux chat …` start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Start {
    /// `--on`'s value, else `CMUX_ON`'s, else the `chat.on` setting's; None is here.
    pub on: Option<String>,
    pub agent: Option<String>,
    pub model: Option<String>,
    /// `--effort`: the agent's thinking effort (the composer's effort picker), here and in Cloud.
    pub effort: Option<String>,
    /// `--mode`: the harness permission mode the chat starts in, here and in Cloud.
    pub mode: Option<String>,
    /// `--no-folder`: a Cloud chat in a fresh folder of its own on the VM, said outright (the
    /// composer's No folder); refused with any folder, and for a chat that is not in Cloud.
    pub no_folder: bool,
    pub cwd: Option<String>,
    /// `--from-folder DIR`: a Cloud chat in a copy of this Mac's DIR (`cloud start-chat
    /// --from-folder`); a chat here refuses it.
    pub from_folder: Option<String>,
    /// `--repo`: the repository a chat here starts in a clone of (local_repo.rs).
    pub repo: Option<Repo>,
    pub name: Option<String>,
    pub prompt: Option<String>,
    /// `--attach` files for the first prompt (a chat here; a Cloud chat refuses them).
    pub attach: Vec<String>,
    /// `--environment ENV`: the Cloud environment a new machine boots in (`cloud start-chat
    /// --environment`); None is Auto, as the composer's Environment chip defaults to.
    pub environment: Option<String>,
    pub wait: bool,
    pub timeout: Option<String>,
    /// `--allow-large`: a Cloud chat's `--from-folder` copied even past the copy's limits.
    pub allow_large: bool,
    /// `--force`: a Cloud chat's `--name` another chat on its machine holds takes the first free
    /// `NAME-2` to `NAME-9` (`cloud start-chat --force`) instead of refusing the start.
    pub force: bool,
    /// `--timings`: a Cloud chat's `stages` as a table on stderr (`cloud start-chat --timings`).
    pub timings: bool,
    /// `--dry-run`: the plan printed, nothing started (dry_run.rs).
    pub dry_run: bool,
    /// `--brief FILE`: the first prompt, read from FILE when the chat starts (brief.rs).
    pub brief: Option<String>,
    /// `--done-merged|--done-in-nightly|--done-readback`: the typed done-when the first prompt
    /// ends with (brief.rs).
    pub done: brief::DoneWhen,
    /// `--no-focus`: a Cloud chat's tab opens without taking focus (`cloud start-chat
    /// --no-focus`); a chat here never takes focus.
    pub no_focus: bool,
    /// `--account user:ID|team:ID`: a Cloud chat starts only in that account (`cloud start-chat
    /// --account`).
    pub account: Option<String>,
    /// `--make-room`: a Cloud chat at the machine limit pauses an idle machine of yours first
    /// (`cloud start-chat --make-room`).
    pub make_room: bool,
    /// `--topic T`: the role address `topic:T` the chat claims, on every route (topic.rs).
    pub topic: Option<String>,
    /// `--size sm|md|lg|xl|2xl`: a Cloud chat's new machine at that ladder size (`cloud start-chat --size`).
    pub size: Option<String>,
    /// `--snapshot ID`: a Cloud chat on a new machine restored from that snapshot (`cloud start-chat --snapshot`).
    pub snapshot: Option<String>,
    /// `--team ID`: a Cloud chat starts only while the app's active team is that team (`cloud start-chat --team`).
    pub team: Option<String>,
}

// Parsed once per `cmux chat` run and matched at once: the size of `Run` costs nothing, and a
// box would only add an allocation.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Parsed {
    Help,
    Run(Start),
}

/// Where a resolved target runs the chat.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Route {
    /// This machine's acpmux and app (`agents chat new`).
    Here,
    /// A Cloud VM (`cloud start-chat`'s run).
    Cloud(Machine),
    /// A peer of the app's acpmux, by name (`agents chat new --peer`).
    Peer(String),
    /// A machine joined to the account, which acpmux reaches through the mesh hub (joined.rs).
    Joined(joined::JoinedMachine),
}

/// `Some(exit code)` when `args` is a chat start: `cmux chat` with no words, `cmux chat new …`,
/// or `cmux chat` followed by a flag or the prompt. Every other `chat` verb runs where it did.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = super::parse_globals(args).ok()?;
    let (scope, rest) = command.split_first()?;
    if scope != "chat" {
        return None;
    }
    if let Some(error) = verb_not_prompt(rest) {
        return Some(usage_failure(&error, global.output));
    }
    let rest = start_words(rest)?;
    // `--cloud-token-file` / `--cloud-token-stdin`: read first in `run_main` (cloud_token.rs).
    let rest = match cloud_token::strip(rest) {
        Ok(rest) => rest,
        Err(error) => return Some(usage_failure(&error, global.output)),
    };
    let words = cloud_start_chat::lift_output_of(&rest, &mut global.output, TAKES_VALUE);
    // `--fallback` / `--place-timeout`: each target tried in a child, bounded (fallback.rs).
    let (words, ladder) = match fallback::take(&words, TAKES_VALUE) {
        Ok(taken) => taken,
        Err(error) => return Some(usage_failure(&error, global.output)),
    };
    if let Some(ladder) = ladder {
        // Checked here first, so a bad flag is one usage error, not one per attempt.
        match parse_with(&words, None, || None) {
            Ok(Parsed::Run(_)) => return Some(run_ladder(&global, &words, &ladder)),
            Err(error) => return Some(usage_failure(&error, global.output)),
            Ok(Parsed::Help) => {}
        }
    }
    let env = std::env::var(TARGET_ENV).ok();
    let mut unanswered = None;
    let parsed = parse_with(&words, env, || {
        setting_target(&global).unwrap_or_else(|error| {
            unanswered = Some(error);
            None
        })
    });
    // A live app that never said where chats run: no start, so none runs where it was not meant to.
    if let Some(error) = unanswered {
        return Some(super::wire::print_local_error(&error, global.output, 3));
    }
    let start = match parsed {
        Ok(Parsed::Help) => {
            // The cmux app's `chat …` verbs too (cli/app_action_help.rs).
            let usage = super::app_action_help::append("chat", USAGE);
            print!("{}", usage.as_deref().unwrap_or(USAGE));
            return Some(0);
        }
        Ok(Parsed::Run(start)) => start,
        Err(error) => return Some(usage_failure(&error, global.output)),
    };
    Some(run(&global, start))
}

/// A start with `--fallback` or `--place-timeout`: its own target, then each fallback, each in a
/// child of this binary, until one places the chat or the deadline passes (fallback.rs).
fn run_ladder(global: &GlobalArgs, words: &[String], ladder: &fallback::Ladder) -> i32 {
    let words = match fallback::with_stdin_prompt(words, TAKES_VALUE, read_stdin) {
        Ok(words) => words,
        Err(error) => return usage_failure(&error, global.output),
    };
    let (words, on) = fallback::split_on(&words, TAKES_VALUE);
    let mut steps = LadderSteps(cloud_start_chat::self_runner(global));
    let output = global.output;
    let mut say = |line: &str| match output {
        OutputMode::Human => eprintln!("Placement: {line}"),
        OutputMode::Quiet => {}
        _ => eprintln!("{}", json!({"progress": format!("placement: {line}")})),
    };
    match fallback::climb(&words, on.as_deref(), ladder, &mut steps, &mut say) {
        fallback::Placed::Done(answer) => {
            match output {
                OutputMode::Human => println!("{}", fallback::placed_line(&answer)),
                OutputMode::Quiet => {}
                _ => println!("{answer}"),
            }
            0
        }
        fallback::Placed::Failed { error, exit } => {
            super::wire::print_local_error(&error, output, exit)
        }
    }
}

/// The ladder's attempts as this binary's children, each ended at the deadline.
struct LadderSteps<R>(R);

impl<R: cloud_start_chat::Runner> fallback::Steps for LadderSteps<R> {
    fn run(&mut self, args: &[String], until: std::time::Instant) -> cloud_start_chat::Ran {
        self.0.cmux_by(args, until)
    }
    fn now(&mut self) -> std::time::Instant {
        self.0.now()
    }
    fn pause(&mut self, duration: Duration) {
        self.0.pause(duration);
    }
}

/// The start's words after `chat`, or `None` for another chat verb. Anything but a verb (a flag,
/// or the prompt itself: `cmux chat 'fix the tests'`) is a start.
fn start_words(rest: &[String]) -> Option<&[String]> {
    match rest.split_first() {
        Some((first, after)) if first == "new" => Some(after),
        Some((first, _)) if OTHER_VERBS.contains(&first.as_str()) => None,
        _ => Some(rest),
    }
}

/// The words after `chat` (or `chat new`); `env_target` is `CMUX_ON`, read when `--on` is
/// absent (an empty one is unset). No setting is read: [`parse_with`] reads one. Tests only: the
/// CLI runs [`parse_with`].
#[cfg(test)]
pub(super) fn parse(words: &[String], env_target: Option<String>) -> Result<Parsed, UsageError> {
    parse_with(words, env_target, || None)
}

/// [`parse`], with `setting` the `chat.on` read, called only when neither `--on` nor `CMUX_ON`
/// names a target (and never for `--help`).
pub(super) fn parse_with(
    words: &[String],
    env_target: Option<String>,
    setting: impl FnOnce() -> Option<String>,
) -> Result<Parsed, UsageError> {
    let mut start = Start {
        on: None,
        agent: None,
        model: None,
        effort: None,
        mode: None,
        no_folder: false,
        cwd: None,
        from_folder: None,
        repo: None,
        name: None,
        prompt: None,
        attach: Vec::new(),
        environment: None,
        wait: false,
        timeout: None,
        allow_large: false,
        force: false,
        timings: false,
        dry_run: false,
        brief: None,
        done: brief::DoneWhen::default(),
        no_focus: false,
        account: None,
        make_room: false,
        size: None,
        snapshot: None,
        team: None,
        topic: None,
    };
    let mut index = 0;
    while let Some(word) = words.get(index).map(String::as_str) {
        if word == "--" {
            match words.get(index + 1..).unwrap_or_default() {
                [] => {}
                [text] => set_prompt(&mut start.prompt, text.clone())?,
                _ => return Err(UsageError::new("give the prompt as one quoted argument")),
            }
            break;
        }
        if !word.starts_with('-') || word == "-" {
            if index + 1 != words.len() {
                return Err(UsageError::new(format!("unexpected argument {word:?}")));
            }
            set_prompt(&mut start.prompt, word.to_owned())?;
            break;
        }
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word, None),
        };
        let mut value = || -> Result<String, UsageError> {
            if let Some(value) = inline.clone() {
                return Ok(value);
            }
            index += 1;
            words
                .get(index)
                .cloned()
                .ok_or_else(|| UsageError::new(format!("{flag} needs a value")))
        };
        match flag {
            "-h" | "--help" => return Ok(Parsed::Help),
            "--on" => {
                if start.on.is_some() {
                    return Err(UsageError::new("give --on once"));
                }
                let on = value()?.trim().to_owned();
                if on.is_empty() {
                    return Err(UsageError::new(
                        "--on needs a target: here, cloud, vm, vm:new, vm:ID|NAME, a device or a joined machine",
                    ));
                }
                start.on = Some(on);
            }
            "--prompt" | "-p" => {
                let text = value()?;
                set_prompt(&mut start.prompt, text)?;
            }
            "--agent" | "--harness" => start.agent = Some(value()?),
            "--model" => start.model = Some(value()?),
            "--effort" => {
                start.effort = Some(cloud_start_chat::setting_word("--effort", &value()?)?);
            }
            "--mode" => start.mode = Some(cloud_start_chat::setting_word("--mode", &value()?)?),
            "--no-folder" => start.no_folder = true,
            "--force" => start.force = true,
            "--cwd" => start.cwd = Some(value()?),
            "--from-folder" => {
                if start.from_folder.is_some() {
                    return Err(UsageError::new("give --from-folder once"));
                }
                start.from_folder = Some(value()?);
            }
            "--repo" => {
                if start.repo.is_some() {
                    return Err(UsageError::new("give --repo once"));
                }
                start.repo = Some(local_repo::parse(value()?.trim()).map_err(UsageError::new)?);
            }
            "--name" => start.name = Some(value()?),
            "--attach" => start.attach.push(value()?),
            "--environment" => {
                let environment = value()?.trim().to_owned();
                if environment.is_empty() {
                    return Err(UsageError::new("--environment needs an environment's id or name"));
                }
                start.environment = Some(environment);
            }
            "--timeout" => start.timeout = Some(value()?),
            "--wait" | "-w" => start.wait = true,
            "--no-wait" => start.wait = false,
            "--allow-large" => start.allow_large = true,
            "--timings" => start.timings = true,
            "--dry-run" => start.dry_run = true,
            "--no-focus" => start.no_focus = true,
            "--make-room" => start.make_room = true,
            "--topic" => start.topic = Some(topic::address(&value()?)?),
            "--size" => start.size = Some(cloud_start_chat::size_word(&value()?)?),
            "--snapshot" => {
                start.snapshot = Some(cloud_start_chat::option_id("--snapshot", &value()?)?);
            }
            "--team" => start.team = Some(cloud_start_chat::option_id("--team", &value()?)?),
            "--account" => {
                let account = value()?.trim().to_owned();
                if account.is_empty() {
                    return Err(UsageError::new("--account needs user:ID or team:ID"));
                }
                start.account = Some(account);
            }
            "--brief" => {
                if start.brief.is_some() {
                    return Err(UsageError::new("give --brief once"));
                }
                start.brief = Some(value()?);
            }
            "--done-merged" | "--done-in-nightly" | "--done-readback" => {
                let text = brief::clause(&value()?)
                    .ok_or_else(|| UsageError::new(format!("{flag} needs a value")))?;
                if let Some(slot) = start.done.slot(flag) {
                    *slot = Some(text);
                }
            }
            _ => return Err(UsageError::new(format!("unexpected argument {word:?}"))),
        }
        index += 1;
    }
    if start.no_folder
        && (start.cwd.is_some() || start.from_folder.is_some() || start.repo.is_some())
    {
        return Err(UsageError::new(NO_FOLDER_WITH_FOLDER));
    }
    start.on = pick_target(start.on.take(), env_target, setting);
    if start.on.as_deref() == Some("vm:") {
        return Err(UsageError::new("--on vm: needs new, or a VM's id or name"));
    }
    Ok(Parsed::Run(start))
}

/// The chat's target: `--on` (`flag`), else `CMUX_ON` (`env`), else the `chat.on` setting, else
/// None (here). A blank value is unset. `setting` is called only when the first two are unset, so
/// the app is asked only then.
pub(super) fn pick_target(
    flag: Option<String>,
    env: Option<String>,
    setting: impl FnOnce() -> Option<String>,
) -> Option<String> {
    let given = |value: Option<String>| {
        value.map(|target| target.trim().to_owned()).filter(|target| !target.is_empty())
    };
    given(flag).or_else(|| given(env)).or_else(|| given(setting()))
}

/// The app's `chat.on` value (`settings.get`, as `cmux settings get chat.on` reads it), or None:
/// no app, an app that stopped answering, an unset key or a value that is not a string. The
/// value decides where the chat runs (a Cloud VM, or here), so a live app that is only slow is
/// waited for ([`read_setting`]); it used to have 1.5 s, and a busy app's Cloud setting started
/// the chat here.
fn setting_target(global: &GlobalArgs) -> Result<Option<String>, Value> {
    let Some(mut stream) = setting_stream(
        || super::app::connect_command(global),
        || super::app::socket_path(global).and_then(|path| super::app::connect(&path)),
    ) else {
        return Ok(None);
    };
    read_setting(&mut stream, super::app::READ_TIMEOUT, SETTING_WAIT)
}

/// Reads `chat.on` from the app at `stream`. Each ask waits while the app answers its liveness
/// ping (`window` is how often it is asked), the way every app request does
/// ([`super::app::request`]), but never past `total` in all; an app that stops answering it, or
/// closes, is no setting. An ask the app refuses before it ran (`busy`, `timeout`,
/// `unavailable`) is asked again while less than `total` has passed; past it, or a pending ask
/// past it, the answer is `app.setting_unanswered`, retryable.
pub(super) fn read_setting(
    stream: &mut UnixStream,
    window: Duration,
    total: Duration,
) -> Result<Option<String>, Value> {
    let began = std::time::Instant::now();
    // The whole wait, a pending ask included: an app that answers pings but never this ask
    // would otherwise hold the read forever.
    let deadline = began + total;
    loop {
        let answer = super::app::request_by(
            stream,
            "settings.get",
            json!({ "path": TARGET_SETTING }),
            window,
            Some(deadline),
        );
        let refusal = match answer {
            Ok(Ok(answer)) => {
                return Ok(answer.get("value").and_then(Value::as_str).map(str::to_owned));
            }
            Ok(Err(refusal)) => refusal,
            Err(_) => return Ok(None),
        };
        let passing = matches!(
            refusal.get("code").and_then(Value::as_str),
            Some("busy" | "timeout" | "unavailable")
        );
        if !passing {
            return Ok(None);
        }
        if began.elapsed() >= total {
            return Err(json!({
                "code": "app.setting_unanswered",
                "message": format!(
                    "the cmux app is running but did not say where chats start (the chat.on \
                     setting) in {} s, so nothing started; run it again, or pass --on",
                    total.as_secs()
                ),
                "details": {"setting": TARGET_SETTING, "refusal": refusal},
                "retryable": true,
            }));
        }
        std::thread::sleep(window.min(Duration::from_millis(250)));
    }
}

/// The app to read `chat.on` from: the one `--app-socket`, `--socket` or the environment names
/// (`named`, [`super::app::connect_command`]), or, when `--socket` names a daemon
/// (`socket.wrong_kind`), the app that owns it (`owner`, [`super::app::socket_path`]), which is
/// the app the chat itself reaches. Any other failure reads nothing.
fn setting_stream(
    named: impl FnOnce() -> Result<UnixStream, Value>,
    owner: impl FnOnce() -> Result<UnixStream, String>,
) -> Option<UnixStream> {
    match named() {
        Ok(stream) => Some(stream),
        Err(error) if error.get("code").and_then(Value::as_str) == Some("socket.wrong_kind") => {
            owner().ok()
        }
        Err(_) => None,
    }
}

fn set_prompt(slot: &mut Option<String>, text: String) -> Result<(), UsageError> {
    if slot.is_some() {
        return Err(UsageError::new("give the prompt once"));
    }
    *slot = Some(text);
    Ok(())
}

/// What `route` reads, each only when the target needs it.
pub(super) struct Reads<C, S, L, P> {
    /// The daemon's machine catalog (`machine.list`, `catalog: true`).
    pub catalog: C,
    /// The app's cloud sign-in now.
    pub signed_in: S,
    /// The app's `cloud list-machines` answer.
    pub cloud_machines: L,
    /// The `_acpmux/peers` answer of the acpmux a chat here starts in.
    pub peers: P,
}

/// Where target `on` runs a chat (module docs). A device is checked by the SDK's
/// [`cmux::resolve_chat_target`] against the catalog read now; a name that names exactly one
/// device is read as its id, and the id is what the check sees.
pub(super) fn route<C, S, L, P>(on: Option<&str>, reads: Reads<C, S, L, P>) -> Result<Route, Value>
where
    C: FnOnce() -> Result<Value, Value>,
    S: FnOnce() -> bool,
    L: FnOnce() -> Result<Value, Value>,
    P: FnOnce() -> Result<Value, String>,
{
    let Some(on) = on else { return Ok(Route::Here) };
    if on == "here" {
        return Ok(Route::Here);
    }
    // `cloud` is cmux Cloud's choice of place, never a question (module docs); `vm` is my VM.
    if on == "cloud" || on == "vm" {
        if let Err(refusal) = cmux::resolve_chat_target("cloud", &Value::Null, (reads.signed_in)())
        {
            return Err(refused(&refusal));
        }
        let listed = (reads.cloud_machines)()?;
        let auto_cloud = acpmux::placement::auto_cloud_on();
        return if on == "cloud" { cloud_vm(&listed, auto_cloud) } else { my_vm(&listed) }
            .map(Route::Cloud);
    }
    if let Some(vm) = on.strip_prefix("vm:") {
        if vm == "new" {
            return Ok(Route::Cloud(Machine::New));
        }
        // `vm:new:NAME`: the VM with that name, made when none has it (`cloud start-chat --name`).
        if let Some(name) = vm.strip_prefix("new:") {
            let name = name.trim();
            if name.is_empty() {
                return Err(refusal(
                    "chat_target.unknown_vm",
                    "--on vm:new: needs a name".to_owned(),
                    "use --on vm:new, or --on vm:new:NAME",
                    json!({}),
                ));
            }
            return Ok(Route::Cloud(Machine::Named(name.to_owned())));
        }
        let vm = super::vm_words::bare_id(vm);
        let listed = (reads.cloud_machines)()?;
        // Signed out, the app lists no VMs: say to sign in, not that the VM is unknown.
        if listed.pointer("/account/signed_in") == Some(&Value::Bool(false)) {
            return Err(refused(&ChatTargetRefusal::SignedOut));
        }
        // Not loaded yet, the app lists no VMs: say to retry, not that the VM is unknown.
        if let Some(error) = not_loaded(&listed) {
            return Err(error);
        }
        return existing_vm(vm, Some(vm), &listed).map(Route::Cloud).map_err(|found| {
            refusal(
                "chat_target.unknown_vm",
                format!("no one VM of yours has the id or name {vm}"),
                LIST_VMS,
                json!({"vm": vm, "matches": found}),
            )
        });
    }
    let catalog = (reads.catalog)()?;
    match device_route(on, &catalog, reads.signed_in, reads.cloud_machines) {
        // The catalog has no route there: the acpmux peer of that name, if there is one.
        Err(refusal) if peer_may_answer(&refusal) => peer_route(on, (reads.peers)(), refusal),
        answer => answer,
    }
}

/// The catalog refusals a peer of the same name answers instead: no catalog device has that id or
/// name, or the one it names has no route of its own. A refusal of the device itself (not
/// permitted, not running, two of that name, signed out) stands: the selector named that device.
fn peer_may_answer(refusal: &Value) -> bool {
    matches!(
        refusal.get("code").and_then(Value::as_str),
        Some("chat_target.unknown_device" | "chat_target.no_route")
    )
}

/// Peer `on` of the `_acpmux/peers` answer `peers`, by its exact name, as the composer's
/// Environment picker lists it (`AgentChatPeer`): a connected one is the route, one not connected
/// is refused (retryable) with its state. A machine only the mesh hub reaches (`via: hub`) is no
/// peer a chat can start on. No such peer, or no answer, leaves `fallback`, the catalog's refusal.
fn peer_route(on: &str, peers: Result<Value, String>, mut fallback: Value) -> Result<Route, Value> {
    let listed = match peers {
        Ok(listed) => listed,
        Err(error) => {
            if let Some(details) = fallback.get_mut("details").and_then(Value::as_object_mut) {
                details.insert("peers_unread".to_owned(), json!(error));
            }
            return Err(fallback);
        }
    };
    let rows = listed.get("peers").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let Some(peer) = rows.iter().find(|row| on != "local" && row.get_str("name") == Some(on))
    else {
        return Err(fallback);
    };
    if peer.get_str("via") == Some("hub") {
        return Err(refusal(
            "chat_target.no_route",
            format!("{on} is reached only through the hub, and the CLI cannot start a chat there"),
            "open a workspace on it in the cmux app and start the chat there",
            json!({"device": on, "origin": "hub"}),
        ));
    }
    let state = peer.get_str("state").filter(|state| !state.is_empty());
    let ready = match state {
        Some(state) => state == "connected",
        None => peer.get("connected") != Some(&Value::Bool(false)),
    };
    if !ready {
        let status = state.unwrap_or("offline").to_owned();
        return Err(retryable(refused(&ChatTargetRefusal::Unavailable {
            id: on.to_owned(),
            status,
        })));
    }
    Ok(Route::Peer(on.to_owned()))
}

/// Where catalog device `on` runs a chat: this Mac, or a Cloud VM; refused otherwise.
fn device_route<S, L>(
    on: &str,
    catalog: &Value,
    signed_in: S,
    cloud_machines: L,
) -> Result<Route, Value>
where
    S: FnOnce() -> bool,
    L: FnOnce() -> Result<Value, Value>,
{
    let id = device_id(on, catalog)?;
    let record =
        machines(catalog).iter().find(|machine| machine.get_str("id") == Some(id.as_str()));
    let origin = record.and_then(|machine| machine.get_str("origin")).unwrap_or("local");
    let signed_in = origin == "cloud" && signed_in();
    match cmux::resolve_chat_target(&id, catalog, signed_in) {
        Err(refusal) => Err(refused(&refusal)),
        Ok(ChatTarget::Cloud) => Ok(Route::Cloud(Machine::New)),
        Ok(ChatTarget::Device { local: true, .. }) => Ok(Route::Here),
        Ok(ChatTarget::Device { id, local: false }) => match (origin, record) {
            ("cloud", Some(machine)) => {
                let listed = cloud_machines()?;
                // Not loaded yet, the app lists no VMs: say to retry, as `vm` and `vm:NAME` do.
                if let Some(error) = not_loaded(&listed) {
                    return Err(error);
                }
                existing_vm(&id, machine.get_str("name"), &listed).map(Route::Cloud).map_err(
                    |found| {
                        refusal(
                            "chat_target.unavailable",
                            format!("device {id} is a Cloud VM the app does not list as one VM"),
                            LIST_VMS,
                            json!({"device": id, "matches": found}),
                        )
                    },
                )
            }
            _ => Err(refusal(
                "chat_target.no_route",
                format!(
                    "device {id} ({origin}) runs agent chats, but the CLI starts them only here, \
                     on a Cloud VM or on a machine New Agent Chat lists, and none of those is {on}"
                ),
                "open a workspace on it in the cmux app and start the chat there",
                json!({"device": id, "origin": origin}),
            )),
        },
    }
}

/// A retryable refusal when the app has not loaded its VM list yet (`loaded: false`).
fn not_loaded(listed: &Value) -> Option<Value> {
    // A list with the app's `last_error` is as unread as an unloaded one (cloud_machines::Lookup).
    super::cloud_machines::unread_why(listed).map(|why| {
        retryable(refusal(
            "chat_target.unavailable",
            format!("can't read your Cloud VMs yet: {why}"),
            "run this command again in a moment",
            json!({}),
        ))
    })
}

/// `error`, marked retryable.
fn retryable(mut error: Value) -> Value {
    if let Some(map) = error.as_object_mut() {
        map.insert("retryable".to_owned(), json!(true));
    }
    error
}

/// The app's existing Cloud VM with machine id `id`, else the one VM titled `name`, from its
/// `cloud list-machines` answer. Err: the ids that matched (none, or several).
pub(super) fn existing_vm(
    id: &str,
    name: Option<&str>,
    listed: &Value,
) -> Result<Machine, Vec<String>> {
    let rows = listed.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    if rows.iter().any(|row| row.get_str("machine_id") == Some(id)) {
        return Ok(Machine::Target(id.to_owned()));
    }
    let titled: Vec<String> = rows
        .iter()
        .filter(|row| name.is_some() && row.get_str("title") == name)
        .filter_map(|row| row.get_str("machine_id").map(str::to_owned))
        .collect();
    match titled.as_slice() {
        [machine] => Ok(Machine::Target(machine.clone())),
        _ => Err(titled),
    }
}

/// The id `selector` names: a catalog machine with that id, else the one machine with that name.
fn device_id(selector: &str, catalog: &Value) -> Result<String, Value> {
    let machines = machines(catalog);
    if machines.iter().any(|machine| machine.get_str("id") == Some(selector)) {
        return Ok(selector.to_owned());
    }
    let named: Vec<&str> = machines
        .iter()
        .filter(|machine| machine.get_str("name") == Some(selector))
        .filter_map(|machine| machine.get_str("id"))
        .collect();
    match named.as_slice() {
        [id] => Ok((*id).to_owned()),
        [] => Err(refused(&ChatTargetRefusal::UnknownDevice { id: selector.to_owned() })),
        ids => Err(refusal(
            "chat_target.ambiguous_device",
            format!("{} devices are named {selector}", ids.len()),
            &format!("give one id: {}", ids.join(", ")),
            json!({"name": selector, "ids": ids}),
        )),
    }
}

/// The SDK's refusal, with what to run next.
fn refused(refusal: &ChatTargetRefusal) -> Value {
    let next = match refusal {
        ChatTargetRefusal::SignedOut => "run `cmux login`, then this command again",
        _ => LIST_DEVICES,
    };
    self::refusal(refusal.code(), refusal.to_string(), next, json!({}))
}

/// A refusal whose message and `details.next` say what to run next.
fn refusal(code: &str, message: String, next: &str, mut details: Value) -> Value {
    if let Some(map) = details.as_object_mut() {
        map.insert("next".to_owned(), json!(next));
    }
    json!({"code": code, "message": format!("{message}; {next}"), "details": details,
           "retryable": false})
}

fn machines(catalog: &Value) -> &[Value] {
    cmux::catalog_machines(catalog)
}

/// `first` (the catalog's route, [`route_start`]), then a joined machine (joined.rs) when the
/// catalog knows no device by that name or has no CLI route to it. `joined:ID` names only a
/// joined machine and reads no catalog.
pub(super) fn route_or_joined<F, H, R>(
    on: Option<&str>,
    first: F,
    sources: joined::Sources<H, R>,
) -> Result<Route, Value>
where
    F: FnOnce() -> Result<Route, Value>,
    H: FnOnce() -> Vec<Value>,
    R: FnOnce() -> Result<Vec<Value>, String>,
{
    if let Some(selector) = on.filter(|on| on.starts_with(joined::PREFIX)) {
        return joined::resolve(selector, sources)
            .unwrap_or_else(|| {
                Err(refused(&ChatTargetRefusal::UnknownDevice { id: selector.to_owned() }))
            })
            .map(Route::Joined);
    }
    let first = first();
    let (Some(selector), Err(error)) = (on, &first) else { return first };
    // No cmux session to read a catalog from (`daemon.unreachable`) is no answer about the
    // name: a machine `cmux device add` joined is still found through acpmux and the account,
    // which need no app (the line device add prints: `cmux chat --on NAME --prompt …`).
    let fallback = matches!(
        error.get("code").and_then(Value::as_str),
        Some("chat_target.unknown_device" | "chat_target.no_route" | "daemon.unreachable")
    );
    if !fallback {
        return first;
    }
    match joined::resolve(selector, sources) {
        Some(found) => found.map(Route::Joined),
        None => first.map_err(|error| cloud_word_hint(selector, error)),
    }
}

/// An unknown device named like a Cloud start (`--on new`, `--on new-vm`) says the selector that
/// starts one (cmux#74706: a Chief tried `--on new` and read only `unknown_device`). Any other
/// refusal is unchanged.
pub(super) fn cloud_word_hint(selector: &str, mut error: Value) -> Value {
    let word = selector.trim().to_ascii_lowercase();
    let cloudy = matches!(word.as_str(), "new" | "new-vm" | "newvm" | "vm-new" | "cloud:new");
    if !cloudy || error.get_str("code") != Some("chat_target.unknown_device") {
        return error;
    }
    let next =
        "a Cloud chat is --on cloud, --on vm:new for a new VM, or --on vm:ID|NAME for one you have";
    if let Some(map) = error.as_object_mut() {
        map.insert("message".to_owned(), json!(format!("no device is named {selector}; {next}")));
        if let Some(details) = map.get_mut("details").and_then(Value::as_object_mut) {
            details.insert("next".to_owned(), json!(next));
        }
    }
    error
}

fn run(global: &GlobalArgs, mut start: Start) -> i32 {
    if let Err(error) = brief::settle(&mut start, brief::read_file, read_stdin) {
        return usage_failure(&error, global.output);
    }
    // `--on auto` asks by name for what a start naming no target gets (auto_place.rs).
    if start.on.as_deref().is_some_and(|on| on.trim().eq_ignore_ascii_case(auto_place::AUTO)) {
        start.on = None;
    }
    let reads = Reads {
        catalog: || read_catalog(global),
        signed_in: || cloud_start_chat::app_signed_in(global),
        cloud_machines: || cloud_start_chat::app_machines(global),
        peers: || super::agents::chat::chat_peers(global),
    };
    // Refused before any target is read, so a signed-out or ambiguous Cloud target says this.
    if start.on.as_deref().is_some_and(names_cloud)
        && let Some(error) = start.repo.as_ref().and_then(cloud_repo_refused)
    {
        return usage_failure(&error, global.output);
    }
    let sources = joined::Sources { hub: joined::hub_peers, rows: || joined::account_rows(global) };
    let route = match route_or_joined(start.on.as_deref(), || route_start(&start, reads), sources) {
        Ok(route) => route,
        Err(error) => return super::wire::print_local_error(&error, global.output, 1),
    };
    let route = match in_environment(&start, route) {
        Ok(route) => route,
        Err(error) => return usage_failure(&error, global.output),
    };
    // A machine Auto placed the chat on (not one the person named) yields it to its owner
    // (`--placed-by autoCloud`, acpmux `hub/owner_return.rs`).
    let (route, auto_placed) = match route {
        Route::Here => {
            let route = auto_place::route(global, &start);
            let placed = matches!(route, Route::Peer(_));
            (route, placed)
        }
        route => (route, false),
    };
    if route == Route::Here && start.from_folder.is_some() {
        return usage_failure(&UsageError::new(FROM_FOLDER_CLOUD_ONLY), global.output);
    }
    if start.no_folder && !matches!(route, Route::Cloud(_)) {
        return usage_failure(&UsageError::new(NO_FOLDER_CLOUD_ONLY), global.output);
    }
    if (start.account.is_some()
        || start.make_room
        || start.size.is_some()
        || start.snapshot.is_some()
        || start.team.is_some())
        && !matches!(route, Route::Cloud(_))
    {
        return usage_failure(&UsageError::new(CLOUD_START_ONLY), global.output);
    }
    if matches!(route, Route::Cloud(_))
        && start.from_folder.is_none()
        && start.cwd.is_none()
        && !start.no_folder
        && global.output == OutputMode::Human
    {
        eprintln!("{EMPTY_CLOUD_FOLDER}");
    }
    let start = match route {
        // A dry run clones nothing; it reports where the clone would go (dry_run.rs).
        Route::Here if start.dry_run => start,
        // Every other argument is checked before anything is cloned.
        // So are the files `--attach` names: the start below refuses the same ones.
        Route::Here
            if start.repo.is_some()
                && (here_preflight(&start).is_err()
                    || super::agents::chat_control::checked_attachments(&start.attach)
                        .is_err()) =>
        {
            start
        }
        Route::Here => match in_repo(start, global.output) {
            Ok(start) => start,
            Err(Failure::Usage(error)) => return usage_failure(&error, global.output),
            Err(Failure::Repo(error)) => {
                return super::wire::print_local_error(&error, global.output, 1);
            }
        },
        Route::Cloud(_) => match start.repo.as_ref().and_then(cloud_repo_refused) {
            Some(error) => return usage_failure(&error, global.output),
            None => start,
        },
        Route::Peer(_) => start,
        // A joined machine runs the chat in its own folders: no clone or copy from here.
        Route::Joined(_)
            if start.repo.is_some() || start.from_folder.is_some() || !start.attach.is_empty() =>
        {
            return usage_failure(&UsageError::new(JOINED_OWN_FOLDERS), global.output);
        }
        Route::Joined(_) => start,
    };
    if start.dry_run {
        return dry_run::run(global, &start, &route);
    }
    match route {
        Route::Here => match here_wait(&start) {
            // `--wait`: start, wait for the turn and print the reply (agents/turn.rs).
            Ok(Some(timeout)) => match new_args(&start) {
                Ok(args) => turn::run(global, &Begin::New(args), timeout),
                Err(error) => usage_failure(&error, global.output),
            },
            Ok(None) => match here_words(&global_words(global), &start) {
                Ok(words) => super::agents::run_if_requested(&words).unwrap_or(2),
                Err(error) => usage_failure(&error, global.output),
            },
            Err(error) => usage_failure(&error, global.output),
        },
        // Leo, 2026-11-23: "start them all in parallel, in tandem": here at once, then Cloud.
        Route::Cloud(machine) => match hybrid_start::start(global, &start, &machine) {
            Some(code) => code,
            None => cloud_start(global, &start, &machine),
        },
        // As a chat here starts, with the peer named; its tab shows here.
        Route::Peer(peer) => match peer_words(&global_words(global), &start, &peer) {
            Ok(mut words) => {
                if auto_placed {
                    placed_by_autocloud(&mut words);
                }
                super::agents::run_if_requested(&words).unwrap_or(2)
            }
            Err(error) => usage_failure(&error, global.output),
        },
        Route::Joined(machine) => joined::run(global, &start, &machine),
    }
}

/// The Cloud start, as `cloud start-chat` runs it.
fn cloud_start(global: &GlobalArgs, start: &Start, machine: &Machine) -> i32 {
    match cloud_words(start, machine) {
        Ok(words) => match cloud_start_chat::parse(&words, read_stdin) {
            Ok(cloud_start_chat::Parsed::Run(request)) => cloud_start_chat::start(global, &request),
            Ok(cloud_start_chat::Parsed::Help) => {
                print!("{USAGE}");
                0
            }
            Err(error) => usage_failure(&error, global.output),
        },
        Err(error) => usage_failure(&error, global.output),
    }
}

/// Whether target `on` is a Cloud selector (`cloud`, `vm`, `vm:…`), never a chat here.
pub(super) fn names_cloud(on: &str) -> bool {
    on == "cloud" || on == "vm" || on.starts_with("vm:")
}

/// Why [`in_repo`] started nothing.
enum Failure {
    Usage(UsageError),
    Repo(Value),
}

const NO_FOLDER_WITH_FOLDER: &str = "--no-folder starts a Cloud chat in a fresh folder of its own; \
     not with --cwd, --from-folder or --repo";

const NO_FOLDER_CLOUD_ONLY: &str = "--no-folder is a Cloud chat's: a fresh folder of its own on \
     the VM; a chat here or on another machine runs in a folder there (--cwd DIR), so add --on \
     cloud";

const FROM_FOLDER_CLOUD_ONLY: &str = "--from-folder copies a folder to a Cloud chat's VM; a chat \
     here runs in its own folder: give --cwd DIR, or add --on vm:new";

/// Said (human output only) when a Cloud chat starts with neither `--from-folder` nor `--cwd`:
/// nothing on this Mac goes with it, and a person in a project folder would otherwise not know.
const EMPTY_CLOUD_FOLDER: &str = "cmux: the Cloud chat starts in a new empty folder on the VM; \
     add --from-folder . to take this folder with it";

const JOINED_OWN_FOLDERS: &str = "--repo, --from-folder and --attach carry this Mac's files to a \
     chat here or in Cloud; a chat on a joined machine starts in that machine's folders \
     (--cwd DIR there)";

/// Why a Cloud chat can't start in a clone of `repo`: the machine clones from GitHub with the access
/// it has (chat_cd.rs), so a repository elsewhere is refused.
fn cloud_repo_refused(repo: &Repo) -> Option<UsageError> {
    if !repo.is_github() {
        return Some(UsageError::new(format!(
            "--repo {}: a Cloud chat clones from GitHub (OWNER/NAME); start this one here, \
             without --on",
            repo.spec()
        )));
    }
    None
}

/// `start` with `--repo`'s clone made (or found) and its folder as the chat's `--cwd`; without
/// `--repo`, `start` as it is. `--cwd` with `--repo` names where the clone goes.
fn in_repo(mut start: Start, output: OutputMode) -> Result<Start, Failure> {
    let Some(repo) = start.repo.clone() else { return Ok(start) };
    let dir = repo_dir(&start, &repo).map_err(Failure::Usage)?;
    if output == OutputMode::Human {
        eprintln!("cmux: {} in {}", repo.display(), dir.display());
    }
    local_repo::ensure(&repo.url(), repo.r#ref.as_deref(), &dir).map_err(Failure::Repo)?;
    start.cwd = Some(dir.to_string_lossy().into_owned());
    Ok(start)
}

/// The folder `repo`'s clone goes in: `--cwd` (absolute), else ~/cmux/repos/HOST/OWNER/NAME.
fn repo_dir(start: &Start, repo: &Repo) -> Result<std::path::PathBuf, UsageError> {
    match &start.cwd {
        Some(cwd) if std::path::Path::new(cwd).is_absolute() => Ok(std::path::PathBuf::from(cwd)),
        Some(cwd) => Err(UsageError::new(format!(
            "--cwd {cwd}: give the clone's folder as an absolute path"
        ))),
        None => {
            let Some(home) = std::env::var_os("HOME").filter(|home| !home.is_empty()) else {
                return Err(UsageError::new(
                    "--repo clones into ~/cmux/repos, but HOME is not set; give --cwd DIR",
                ));
            };
            Ok(local_repo::default_dir(std::path::Path::new(&home), repo))
        }
    }
}

/// Where `start` runs. An environment makes the chat's machine, so `--on cloud --environment`
/// (cmux Cloud's choice of place) is a new machine in it, decided before any VM of yours is
/// looked at: the VMs `--on cloud` would otherwise pick from (or refuse as several) are not its
/// choice then. Only the sign-in is checked first. Anything else is [`route`]'s.
pub(super) fn route_start<C, S, L, P>(
    start: &Start,
    reads: Reads<C, S, L, P>,
) -> Result<Route, Value>
where
    C: FnOnce() -> Result<Value, Value>,
    S: FnOnce() -> bool,
    L: FnOnce() -> Result<Value, Value>,
    P: FnOnce() -> Result<Value, String>,
{
    if start.environment.is_some() && start.on.as_deref() == Some("cloud") {
        if let Err(refusal) = cmux::resolve_chat_target("cloud", &Value::Null, (reads.signed_in)())
        {
            return Err(refused(&refusal));
        }
        return Ok(Route::Cloud(Machine::New));
    }
    route(start.on.as_deref(), reads)
}

/// The route once `--environment` is read: `--on cloud` and `--on vm:new` make the chat's machine
/// in it ([`route_start`]). A chat here or on a machine that exists has no environment to pick:
/// refused, never dropped. Without `--environment` the route is unchanged.
pub(super) fn in_environment(start: &Start, route: Route) -> Result<Route, UsageError> {
    if start.environment.is_none() {
        return Ok(route);
    }
    match route {
        Route::Cloud(Machine::New) => Ok(Route::Cloud(Machine::New)),
        Route::Cloud(_) => Err(UsageError::new(
            "--environment makes a new machine; with --on cloud or --on vm:new, not a VM that \
             already has its environment",
        )),
        Route::Here | Route::Peer(_) | Route::Joined(_) => {
            Err(UsageError::new("--environment picks a Cloud chat's environment; add --on cloud"))
        }
    }
}

/// The daemon's machine catalog, read now through the SDK (`machine.list`, `catalog: true`).
fn read_catalog(global: &GlobalArgs) -> Result<Value, Value> {
    let (socket, _) = super::wire::resolve_socket_with_origin(global).map_err(|error| {
        json!({"code": "daemon.unreachable",
               "message": super::wire::resolve_failure_message(&error),
               "details": {}, "retryable": true})
    })?;
    let unreachable = |error: cmux::Error| {
        json!({"code": "daemon.unreachable", "message": error.to_string(), "details": {},
               "retryable": true})
    };
    let client =
        cmux::Client::connect(cmux::Config::from_socket_path(socket).with_timeout(CATALOG_TIMEOUT))
            .map_err(unreachable)?;
    client.call("machine.list", CallKind::Read, json!({"catalog": true})).map_err(unreachable)
}

/// The global options `global` holds, as words: the chat here runs with them wherever they were
/// typed (`cmux chat --prompt hi --json`, `cmux --socket S chat hi`).
pub(super) fn global_words(global: &GlobalArgs) -> Vec<String> {
    let mut words = Vec::new();
    let paths = [("--socket", &global.socket), ("--app-socket", &global.app_socket)];
    for (flag, value) in paths {
        if let Some(value) = value {
            words.extend([flag.to_owned(), value.to_string_lossy().into_owned()]);
        }
    }
    let texts = [
        ("--session", &global.session),
        ("--machine", &global.machine),
        ("--idempotency-key", &global.idempotency_key),
    ];
    for (flag, value) in texts {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    if global.all_sessions {
        words.push("--all-sessions".to_owned());
    }
    match global.output {
        OutputMode::Human => {}
        OutputMode::Json => words.push("--json".to_owned()),
        OutputMode::JsonLines => words.push("--jsonl".to_owned()),
        OutputMode::Quiet => words.push("--quiet".to_owned()),
    }
    words
}

/// How long a chat here waits for its turn: None without `--wait`. `--timeout` is seconds, as
/// a Cloud chat takes it (default 900, at most 4 h), and goes only with `--wait`.
pub(super) fn here_wait(start: &Start) -> Result<Option<Duration>, UsageError> {
    if !start.wait {
        return match start.timeout {
            Some(_) => Err(UsageError::new("--timeout says how long --wait waits; add --wait")),
            None => Ok(None),
        };
    }
    let Some(text) = &start.timeout else { return Ok(Some(turn::DEFAULT_TIMEOUT)) };
    Ok(Some(super::chat_send::timeout_value(text)?.min(turn::MAX_TIMEOUT)))
}

/// Every check a chat here makes of its arguments before it starts, run before `--repo` clones
/// anything: the wait's, and `agents chat new`'s own (`parse_new`). The prompt is not read from
/// stdin for it; the start reads it once.
pub(super) fn here_preflight(start: &Start) -> Result<(), UsageError> {
    here_wait(start)?;
    let mut checked = start.clone();
    if checked.cwd.is_none() && checked.repo.is_some() {
        // The clone's folder, which is absolute: `--repo`'s own.
        checked.cwd = Some("/".to_owned());
    }
    let words = new_words(&checked, checked.prompt.clone())?;
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    super::agents::chat_control::parse_new(&words).map(drop)
}

/// `agents chat new --peer PEER …` for a chat on peer `peer`, after the same globals. What a chat
/// there cannot take is refused, never dropped: `--wait` (it follows a chat of this session's
/// workspaces, and a peer's chat carries no workspace: `chat_control::session_meta`), `--repo`
/// (it clones on this Mac) and `--from-folder` (it copies to a Cloud VM).
pub(super) fn peer_words(
    prefix: &[String],
    start: &Start,
    peer: &str,
) -> Result<Vec<String>, UsageError> {
    if start.wait || start.timeout.is_some() {
        return Err(UsageError::new(format!(
            "a chat on {peer} shows here but runs there, so --wait cannot follow it; start it \
             without --wait and read it in the cmux app"
        )));
    }
    if start.repo.is_some() {
        return Err(UsageError::new(format!(
            "--repo clones on this Mac; a chat on {peer} takes --cwd DIR, a folder there"
        )));
    }
    if start.from_folder.is_some() {
        return Err(UsageError::new(FROM_FOLDER_CLOUD_ONLY));
    }
    let mut words = prefix.to_vec();
    words.extend(["agents", "chat", "new", "--peer"].map(str::to_owned));
    words.push(peer.to_owned());
    words.extend(new_args(start)?);
    let checked: Vec<&str> = words.iter().skip(prefix.len() + 3).map(String::as_str).collect();
    super::agents::chat_control::parse_new(&checked)?;
    Ok(words)
}

/// `--placed-by autoCloud` among `agents chat new`'s flags (before a `--` prompt): the chat's
/// meta says AutoCloud placed it (acpmux `autocloud_enroll::PLACED_BY_AUTOCLOUD`).
fn placed_by_autocloud(words: &mut Vec<String>) {
    let at = words.iter().position(|w| w == "--peer").map_or(words.len(), |i| i + 2);
    let at = at.min(words.len());
    words.splice(at..at, ["--placed-by", "autoCloud"].map(str::to_owned));
}

/// `agents chat new …` with this start's settings, after the same globals.
pub(super) fn here_words(prefix: &[String], start: &Start) -> Result<Vec<String>, UsageError> {
    let mut words = prefix.to_vec();
    words.extend(["agents", "chat", "new"].map(str::to_owned));
    words.extend(new_args(start)?);
    Ok(words)
}

/// The words after `agents chat new` for this start (`-` read from stdin now).
pub(super) fn new_args(start: &Start) -> Result<Vec<String>, UsageError> {
    let prompt = match &start.prompt {
        Some(prompt) if prompt == "-" => Some(read_stdin().map_err(UsageError::new)?),
        prompt => prompt.clone(),
    };
    new_words(start, prompt)
}

/// [`new_args`] with `prompt` as the prompt's text.
fn new_words(start: &Start, prompt: Option<String>) -> Result<Vec<String>, UsageError> {
    if start.force {
        return Err(UsageError::new(
            "--force is a Cloud chat's: a name another chat on its VM holds takes NAME-2 to NAME-9 \
             there; a chat here is started with --name as it is",
        ));
    }
    let mut words = Vec::new();
    for (flag, value) in [
        ("--harness", &start.agent),
        ("--model", &start.model),
        ("--effort", &start.effort),
        ("--mode", &start.mode),
        ("--cwd", &start.cwd),
        ("--name", &start.name),
    ] {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    // Inline, so a path that starts with `-` stays a path.
    words.extend(start.attach.iter().map(|file| format!("--attach={file}")));
    topic::role_words(&mut words, start.topic.as_deref());
    if let Some(prompt) = prompt {
        words.extend(["--".to_owned(), prompt]);
    }
    Ok(words)
}

/// The `cloud start-chat` words for this start on `machine`.
pub(super) fn cloud_words(start: &Start, machine: &Machine) -> Result<Vec<String>, UsageError> {
    if start.force && start.name.is_none() {
        return Err(UsageError::new(
            "--force takes a chat name another chat holds: give --name NAME",
        ));
    }
    // Refused, never dropped: a Cloud chat's first prompt is text only (`cloud start-chat`).
    if !start.attach.is_empty() {
        return Err(UsageError::new(
            "--attach sends files with a chat here; a Cloud chat's first prompt is text only, so \
             nothing was started (put the files in the VM's folder, or start the chat here)",
        ));
    }
    let Some(prompt) = &start.prompt else {
        return Err(UsageError::new("a Cloud chat needs a first prompt: --prompt TEXT"));
    };
    let mut words = vec!["--prompt".to_owned(), prompt.clone()];
    match machine {
        Machine::Named(name) => words.extend(["--name".to_owned(), name.clone()]),
        Machine::Target(id) => words.extend(["--target".to_owned(), format!("machine:{id}")]),
        Machine::New => {}
    }
    for (flag, value) in [
        ("--agent", &start.agent),
        // The machine's agent starts on it (`cloud start-session --model`).
        ("--model", &start.model),
        ("--effort", &start.effort),
        ("--mode", &start.mode),
        ("--cwd", &start.cwd),
        ("--from-folder", &start.from_folder),
        ("--environment", &start.environment),
        ("--timeout", &start.timeout),
        ("--account", &start.account),
        ("--topic", &start.topic),
        ("--size", &start.size),
        ("--snapshot", &start.snapshot),
        ("--team", &start.team),
    ] {
        words.extend(value.iter().flat_map(|value| [flag.to_owned(), value.clone()]));
    }
    for (on, flag) in [
        (start.no_focus, "--no-focus"),
        (start.make_room, "--make-room"),
        (start.wait, "--wait"),
        (start.allow_large, "--allow-large"),
        (start.timings, "--timings"),
        (start.no_folder, "--no-folder"),
    ] {
        if on {
            words.push(flag.to_owned());
        }
    }
    // The clone on the machine before the first prompt (`cloud start-chat --repo`).
    if let Some(repo) = &start.repo {
        if let Some(error) = cloud_repo_refused(repo) {
            return Err(error);
        }
        words.extend(["--repo".to_owned(), repo.display()]);
        if let Some(reference) = &repo.r#ref {
            words.extend(["--ref".to_owned(), reference.clone()]);
        }
    }
    // The chat's name, apart from the machine's (`--on vm:NAME` is `--name` there).
    if let Some(name) = start.name.as_deref().and_then(session_name_of) {
        words.extend(["--chat-name".to_owned(), name]);
    }
    if start.force {
        words.push("--force".to_owned());
    }
    Ok(words)
}

/// A Cloud chat's session name for `name` (`cloud start-chat --chat-name`, which takes only
/// acpmux's session names): `name` itself when it is one, else its words joined by `-`
/// (`#123: fix the build` is `123-fix-the-build`), at most 80 characters. A chat here takes any
/// name (`agents chat new --name`), so `agents chat new --on cloud --name "#123: short words"`
/// was refused before anything started (cmux#74706). None when nothing of it is left.
pub(super) fn session_name_of(name: &str) -> Option<String> {
    if acpmux::session_name::validate(name).is_ok() {
        return Some(name.to_owned());
    }
    let mut slug = String::new();
    for character in name.chars() {
        if character.is_ascii_alphanumeric() || matches!(character, '_' | '.') {
            slug.push(character);
        } else if !slug.is_empty() && !slug.ends_with('-') {
            slug.push('-');
        }
    }
    let slug = slug.trim_start_matches(['.', '-']);
    let slug: String = slug.chars().take(80).collect();
    let slug = slug.trim_end_matches('-');
    acpmux::session_name::validate(slug).is_ok().then(|| slug.to_owned())
}

pub(super) fn read_stdin() -> Result<String, String> {
    use std::io::Read as _;
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text).map(|_| text).map_err(|error| error.to_string())
}

fn usage_failure(error: &UsageError, output: OutputMode) -> i32 {
    if let Some(code) = cloud_start_chat::folder_refused(error, output) {
        return code;
    }
    super::app::failure("usage.invalid", &format!("cmux: {}\n{USAGE}", error.0), output, 2)
}

mod auto_place;
mod dry_run;
pub(super) mod hybrid_start;
pub(super) mod joined;

#[cfg(test)]
mod tests;

#[cfg(test)]
#[path = "chat_start/agent_cloud_tests.rs"]
mod agent_cloud_tests;
