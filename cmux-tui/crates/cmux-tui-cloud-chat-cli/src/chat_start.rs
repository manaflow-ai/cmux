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

use crate::cloud_start_chat::{self, Machine};
use crate::host::TurnBegin as Begin;
use crate::host::{GlobalArgs, OutputMode, UsageError};
use cloud_vm::{cloud_vm, my_vm};
use cmux_cloud_start_core::machine_repo::Repo;

pub mod agent_vm;
mod brief;
pub mod cloud_token;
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
pub fn own_switch(command: &[String], flag: &str) -> bool {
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
pub fn list_spellings(raw_args: &mut [String]) -> bool {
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
pub(super) static USAGE: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("chat_start/usage.txt"));

/// A parsed `cmux chat …` start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Start {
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
pub enum Parsed {
    Help,
    Run(Start),
}

/// Where a resolved target runs the chat.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Route {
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
pub fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = crate::host::parse_globals(args).ok()?;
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
        return Some(crate::host::print_local_error(&error, global.output, 3));
    }
    let start = match parsed {
        Ok(Parsed::Help) => {
            // The cmux app's `chat …` verbs too (cli/app_action_help.rs).
            let usage = crate::host::app_action_help_append("chat", USAGE.get());
            print!("{}", usage.as_deref().unwrap_or(USAGE.get()));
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
            crate::host::print_local_error(&error, output, exit)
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
pub fn parse(words: &[String], env_target: Option<String>) -> Result<Parsed, UsageError> {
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
        || crate::host::app_connect_command(global),
        || {
            crate::host::app_socket_path(global)
                .and_then(|path| crate::host::app_connect_path(&path))
        },
    ) else {
        return Ok(None);
    };
    read_setting(&mut stream, crate::host::APP_READ_TIMEOUT, SETTING_WAIT)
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
        let answer = crate::host::app_request_stream_by(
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
/// (`socket.wrong_kind`), the app that owns it (`owner`, [`crate::host::app_socket_path`]), which is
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
    /// The app's cloud sign-in now, or why the app could not say.
    pub signed_in: S,
    /// The app's `cloud list-machines` answer.
    pub cloud_machines: L,
    /// The `_acpmux/peers` answer of the acpmux a chat here starts in.
    pub peers: P,
}

mod routing;
#[allow(unused_imports)]
pub(crate) use routing::*;

mod dry_run;
pub mod hybrid_start;
pub mod joined;

#[cfg(test)]
mod tests;
