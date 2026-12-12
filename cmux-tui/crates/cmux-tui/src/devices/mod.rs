//! `cmux device …` (plans/cmux-next/add-device-DESIGN.md): one list, one
//! remove and one audit over every store that lets another device in
//! (acpmux peers and pairings, remote hosting), with the overlay network
//! behind one seam (`network.rs`). `cmux device add` with no `--yes` is the
//! app's Add Device card (the app action `device.add`); with `--yes` it is
//! the direct ssh enroll, and with `--yes --hub` the one-command hub join
//! over ssh (acpmux `cli/ssh_join.rs`).

use cmux_json::JsonSet as _;

#[cfg(test)]
mod credential_env_tests;
#[cfg(all(test, unix))]
mod invite_tests;
mod model;
mod network;
pub(crate) mod reach;
#[cfg(test)]
mod reach_tests;
mod removal;
pub(crate) mod removed;
pub(crate) mod setup;
#[cfg(test)]
mod tests;
mod this_mac;

use std::io::{BufRead as _, IsTerminal as _, Write as _};
use std::path::PathBuf;
use std::process::{Command, Stdio};

use anyhow::{Context as _, anyhow, bail};
use serde_json::{Value, json};

use crate::remote_host::{audit, config as host_config, self_exe};
use model::{Listing, Role, Sources, State, Via};
use network::{Choice, TailscaleNetwork, WeftNetwork};

const USAGE: &str = "usage: (every verb takes --json, --jsonl or --quiet)
       cmux device list [--json [--probe]] [--no-probe] [--network auto|tailscale|weft] [--platform URL] [--cloud-token-file PATH | --cloud-token-stdin]
       cmux device add HOST --yes [--name NAME] [--hub] [--json]
       cmux device invite [--ttl 10m] [--label TEXT] [--channel feat-cmux-next] [--platform URL]
         [--cloud-token-file PATH | --cloud-token-stdin] [--json]   (signed-in app by default)
       cmux device remove ID|NAME|ADDRESS [--yes] [--json]
       cmux device audit [--limit N] [--json]
       cmux device network [--json]
       cmux device traffic [--json]            (this Mac's bytes in and out per service through its
                                               iPhone and machine link host, last 10 s and 60 s)
       cmux device setup DEVICE|--all [--json] [--dry-run] [--allow-agents]   (install, keep running and start cmux NIGHTLY on a Mac of yours)
       cmux device start DEVICE [--json]                       (start cmux NIGHTLY on a Mac of yours)
       cmux device SELECTOR show [--json]      (one device of `cmux device list`, by id, name or
                                               address; else the machine catalog, `cmux machine ls`)
       cmux device SELECTOR show --catalog     (the machine catalog only)
       cmux device revoke|rotate ID|NAME       (a machine that joined with a pasted line)
       cmux device doctor [MACHINE] [--fix]    (check an SSH machine and fix what it can; no MACHINE: this one, on a Mac with its iPhone path too; cmux phone doctor: the iPhone path only)

  cmux device add HOST (no --yes) opens Add Device in the cmux app. With --yes it adds HOST as a
  direct ssh peer, which copies this cmux. With --yes --hub, signed in to cmux, it joins HOST
  through the hub over key-only ssh instead (macOS or Linux, any arch, from any computer).
  `cmux machine` is the old name of `cmux device`; `cmux machine add` still prints a join line.
  Cloud VMs (new, run, pause, resume, rm) are `cmux vm`: `cmux vm --help`.";

/// The verbs this module runs; `add` only with `--yes`.
const VERBS: &[&str] = &[
    "list", "ls", "remove", "rm", "audit", "network", "invite", "setup", "start", "help", "-h",
    "--help",
];

/// The output flags a device verb takes anywhere: before `device`, before the verb or after.
fn output_flag(word: &str) -> bool {
    matches!(word, "--json" | "--jsonl" | "--quiet" | "-q")
}

/// The words after `device` for [`run`], with output flags written before `device`
/// (`cmux --json device list`) kept; `None` when `cmux <raw_args>` is not a device verb run
/// here.
pub(crate) fn device_args(raw_args: &[String]) -> Option<Vec<String>> {
    let lead = raw_args.iter().take_while(|w| output_flag(w)).count();
    if raw_args.get(lead).map(String::as_str) != Some("device") {
        return None;
    }
    let (leading, after_lead) = raw_args.split_at_checked(lead)?;
    let rest = after_lead.get(1..).unwrap_or_default();
    let verb = rest.iter().position(|w| !output_flag(w));
    let handled = match verb.and_then(|i| rest.get(i..)) {
        Some([verb, ..]) if VERBS.contains(&verb.as_str()) => true,
        Some([verb, after @ ..]) if verb == "add" => {
            after.iter().any(|a| a == "--yes" || a == "-y")
        }
        // `device SELECTOR show` reads the device list first (hq#11835 row 13); `--catalog` and
        // any other flag keep the machine catalog's `machine SELECTOR show`.
        Some([selector, show, after @ ..]) if show == "show" && !selector.starts_with('-') => {
            if !after.iter().all(|a| output_flag(a)) {
                return None;
            }
            let mut words: Vec<String> = leading.to_vec();
            words.push("show".to_owned());
            words.push(selector.clone());
            words.extend(rest.iter().filter(|w| output_flag(w)).cloned());
            return Some(words);
        }
        None => true,
        _ => false,
    };
    handled.then(|| leading.iter().chain(rest).cloned().collect())
}

/// Runs `cmux device <rest>`; returns the exit code (0 ok, 1 failed, 2 usage).
pub(crate) fn run(rest: &[String]) -> i32 {
    // Output flags may come before the verb too (`cmux device --quiet list`).
    let (rest, quiet) = output_flags(rest);
    let (verb, args) = verb_and_args(&rest);
    let verb = verb.as_str();
    if quiet && matches!(verb, "remove" | "rm") && !args.iter().any(|a| a == "--yes" || a == "-y") {
        eprintln!("cmux device {verb}: --quiet cannot ask; pass --yes\n{USAGE}");
        return 2;
    }
    // Quiet prints nothing on success: stdout goes nowhere for the verb; stderr (errors,
    // the reason for a failure) stays.
    let _silenced = if quiet { Silenced::stdout() } else { None };
    let args = args.as_slice();
    if verb == "show" {
        return show(args);
    }
    let result = match verb {
        "list" | "ls" => list(args),
        "add" => add(args),
        "invite" => invite(args),
        "remove" | "rm" => remove(args),
        "audit" => show_audit(args),
        "network" => show_network(args),
        "setup" => setup::verb(args, setup::Mode::Setup),
        "start" => setup::verb(args, setup::Mode::Start),
        _ => {
            // Asked-for help also lists the cmux app's `device …` verbs (cli/app_action_help.rs).
            match crate::cli::app_action_help::append("device", USAGE) {
                Some(text) if matches!(verb, "help" | "-h" | "--help") => println!("{text}"),
                _ => println!("{USAGE}"),
            }
            return if matches!(verb, "help" | "-h" | "--help") { 0 } else { 2 };
        }
    };
    match result {
        Ok(()) => 0,
        Err(e) if e.downcast_ref::<Usage>().is_some() => {
            eprintln!("cmux device {verb}: {e}\n{USAGE}");
            2
        }
        Err(e) => {
            eprintln!("cmux device {verb}: {e:#}");
            1
        }
    }
}

/// `args` with `--jsonl` read as `--json` (each verb prints one JSON line) and `--quiet`
/// (`-q`) taken out; whether it was there. Words after `--` stay as they are.
fn output_flags(args: &[String]) -> (Vec<String>, bool) {
    let mut quiet = false;
    let mut kept = Vec::with_capacity(args.len());
    let mut words = args.iter();
    for word in words.by_ref() {
        match word.as_str() {
            "--" => {
                kept.push(word.clone());
                break;
            }
            "--quiet" | "-q" => quiet = true,
            "--jsonl" => kept.push("--json".into()),
            _ => kept.push(word.clone()),
        }
    }
    kept.extend(words.cloned());
    (kept, quiet)
}

/// The verb (`help` when none) and its arguments, with a `--json` written before the verb
/// handed to it like one written after.
fn verb_and_args(words: &[String]) -> (String, Vec<String>) {
    let lead = words.iter().take_while(|w| *w == "--json").count();
    let Some(verb) = words.get(lead) else {
        return ("help".to_owned(), words.to_vec());
    };
    let before = words.get(..lead).unwrap_or_default();
    let after = words.get(lead + 1..).unwrap_or_default();
    (verb.clone(), before.iter().chain(after).cloned().collect())
}

/// Stdout pointed at the null device until this is dropped.
struct Silenced {
    #[cfg(unix)]
    saved: libc::c_int,
}

impl Silenced {
    #[cfg(unix)]
    fn stdout() -> Option<Self> {
        use std::os::fd::AsRawFd as _;
        let null = std::fs::OpenOptions::new().write(true).open("/dev/null").ok()?;
        let _ = std::io::stdout().flush();
        // SAFETY: dup and dup2 on this process's own descriptors; `saved` is restored on drop.
        let saved = unsafe { libc::dup(1) };
        if saved < 0 || unsafe { libc::dup2(null.as_raw_fd(), 1) } < 0 {
            return None;
        }
        Some(Self { saved })
    }

    #[cfg(not(unix))]
    fn stdout() -> Option<Self> {
        None
    }
}

impl Drop for Silenced {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            let _ = std::io::stdout().flush();
            // SAFETY: puts back the descriptor `stdout()` saved, then closes the copy.
            unsafe {
                libc::dup2(self.saved, 1);
                libc::close(self.saved);
            }
        }
    }
}

#[derive(Debug)]
struct Usage(String);

impl std::fmt::Display for Usage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Usage {}

fn usage(text: impl Into<String>) -> anyhow::Error {
    anyhow!(Usage(text.into()))
}

/// The flags of one verb: booleans and `--name value` pairs, then positionals.
struct Flags {
    values: Vec<(String, Option<String>)>,
    positional: Vec<String>,
}

impl Flags {
    fn parse(args: &[String], with_value: &[&str], booleans: &[&str]) -> anyhow::Result<Self> {
        let mut values = Vec::new();
        let mut positional = Vec::new();
        let mut it = args.iter();
        while let Some(arg) = it.next() {
            let name = match arg.as_str() {
                "-y" => "yes",
                a => match a.strip_prefix("--") {
                    Some(n) => n,
                    None => {
                        positional.push(arg.clone());
                        continue;
                    }
                },
            };
            let (name, inline) = match name.split_once('=') {
                Some((n, v)) => (n, Some(v.to_owned())),
                None => (name, None),
            };
            if with_value.contains(&name) {
                let value = match inline {
                    Some(v) => v,
                    None => it
                        .next()
                        .cloned()
                        .ok_or_else(|| usage(format!("--{name} needs a value")))?,
                };
                values.push((name.to_owned(), Some(value)));
            } else if booleans.contains(&name) && inline.is_none() {
                values.push((name.to_owned(), None));
            } else {
                return Err(usage(format!("unknown flag --{name}")));
            }
        }
        Ok(Self { values, positional })
    }

    fn has(&self, name: &str) -> bool {
        self.values.iter().any(|(n, _)| n == name)
    }

    fn value(&self, name: &str) -> Option<&str> {
        self.values.iter().find(|(n, _)| n == name).and_then(|(_, v)| v.as_deref())
    }
}

/// The credentials no `cmux` child this process starts may inherit, each with why. A child that needs one gets it another way (a revoke step on its
/// stdin); an acpmux daemon a child auto-starts would otherwise keep it for its lifetime. Every
/// spawn of `cmux` (devices here, `cmux acp` in chat_start/joined.rs) removes these. Neither
/// `cmux acp` (acpmux's CLI and the daemon it may start) nor the agents that daemon runs read
/// any of them. Kept on purpose, so not listed: `CMUX_CLAUDE_AUTH` (no secret: the `own` or
/// `team` Claude login the daemon picks, acpmux claude_cloud_auth.rs) and
/// `ACPMUX_SESSION_TOKEN` with `ACPMUX_SESSION_TOKEN_SOCKET` (an agent's proof of its own
/// session, which `cmux acp send` shows only to the daemon that issued it; that daemon never
/// passes it on, acpmux client.rs). `credential_env_tests.rs` holds every other name.
pub(crate) const CREDENTIAL_ENV: &[&str] = &[
    // A join token (`cmux machine add`): one machine's enrollment.
    "CMUX_JOIN",
    // The account's bearer token.
    "CMUX_CLOUD_ACCESS_TOKEN",
    // Names a person's shell may export for the account's token (`cmux auth token`).
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    // `cmux vm`'s API key: the VM commands read it, not acpmux.
    "CMUX_VM_API_KEY",
    // The machine provider's token: the app's own transport reads it and drops it at start.
    "CMUX_MACHINE_PROVIDER_TOKEN",
    // The debug sign-in's credentials file: the app's sign-in reads it, never a child.
    "CMUX_AUTH_CREDENTIALS_FILE",
    // The relay Worker's ticket key: a Worker secret, never a process's.
    "CMUX_RELAY_TICKET_KEY",
    // A workflow run's token: acpmux mints it for its runner, which needs no inherited one.
    "CMUX_WORKFLOW_RUNNER_TOKEN",
    // The machine provider's workspace grant, dropped with its token (config/ghostty_helper.rs).
    "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
    // Other programs' secrets (the relay, a pane provider, weft): no cmux child reads them.
    "CMUX_RELAY_HMAC_SECRET",
    "CMUX_PANE_APP_CREDENTIAL",
    "WEFT_ADMIN_TOKEN",
    "WEFT_TICKET_SEED",
    // Cloud VM providers' credentials (the private pool tool's): `cmux vm` reads them in
    // its own process; no child this module starts makes a VM.
    "CLOUDSDK_AUTH_ACCESS_TOKEN",
    "GOOGLE_OAUTH_ACCESS_TOKEN",
    "FREESTYLE_API_KEY",
    // This machine's hub credential: acpmux reads it from its own store, never from the environment
    // (joined_model_plane.rs), so an inherited copy is only a leak.
    "CMUX_MACHINE_CREDENTIAL",
    // Automation secrets' example names (cli/automation_secret.rs): a value under them is a secret.
    "CMUX_PRO_KEY",
    "MODELS_CATALOG_TOKEN",
];

/// This program as `cmux` (argv[0]), so the `host` verbs, which exist only on the `cmux`
/// surface, run too when this is `cmux-tui` (the app runs its bundled `cmux-tui device …`).
fn cmux() -> anyhow::Result<Command> {
    let mut command = Command::new(self_exe()?);
    // The credential was read once (`JoinAuth`) and a revoke step gets it on its stdin.
    for name in CREDENTIAL_ENV {
        command.env_remove(name);
    }
    #[cfg(unix)]
    std::os::unix::process::CommandExt::arg0(&mut command, "cmux");
    Ok(command)
}

/// `cmux <args> --json` as JSON; a failed or silent run is `Err` with its stderr.
fn run_json(args: &[&str]) -> anyhow::Result<Value> {
    let out = cmux()?
        .args(args)
        .stdin(Stdio::null())
        .output()
        .with_context(|| format!("cannot run cmux {}", args.join(" ")))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        bail!("cmux {} failed: {err}", args.join(" "));
    }
    serde_json::from_slice(&out.stdout)
        .with_context(|| format!("cmux {} printed no JSON", args.join(" ")))
}

/// Reads every store. A store that does not answer (no acpmux daemon, no
/// remote-hosting file) adds nothing and a note, never a failure.
fn read_sources(auth: &JoinAuth, notes: &mut Vec<String>) -> Sources {
    let mut read = |args: &[&str], what: &str| match run_json(args) {
        Ok(v) => v,
        Err(e) => {
            notes.push(format!("{what}: {e:#}"));
            Value::Null
        }
    };
    let peers = read(&["acp", "host", "ls", "--json"], "agent peers");
    let pairing = read(&["acp", "host", "ticket", "ls", "--json"], "paired devices");
    let remote = match host_config::exists() {
        Ok(true) => match host_config::load() {
            Ok(c) => serde_json::to_value(&c).unwrap_or(Value::Null),
            Err(e) => {
                notes.push(format!("remote hosting: {e:#}"));
                Value::Null
            }
        },
        _ => Value::Null,
    };
    // The team's joined machines, when a cmux credential is set (cmux machine add).
    #[cfg(unix)]
    let joined =
        match crate::cli::joined_machine_rows(auth.platform.as_deref(), auth.credential.clone()) {
            Some(Ok(rows)) => Value::Array(rows),
            Some(Err(e)) => {
                notes.push(format!("joined machines: {e}"));
                Value::Null
            }
            None => Value::Null,
        };
    #[cfg(not(unix))]
    let joined = {
        let _ = auth;
        Value::Null
    };
    Sources {
        peers,
        pairing,
        remote,
        ssh_hosts: crate::machine_runtime::ssh_config_targets(),
        joined,
    }
}

fn choice(flags: &Flags) -> anyhow::Result<Choice> {
    let text = flags
        .value("network")
        .map(str::to_owned)
        .or_else(|| std::env::var("CMUX_DEVICES_NETWORK").ok())
        .unwrap_or_default();
    Choice::parse(&text)
        .ok_or_else(|| usage(format!("--network must be auto, tailscale or weft, not {text:?}")))
}

/// How `device list|remove` sign in to the cmux platform for joined machines.
#[derive(Default)]
struct JoinAuth {
    platform: Option<String>,
    credential: Option<String>,
}

/// The flags that name the platform and the cmux credential.
const JOIN_VALUES: [&str; 2] = ["platform", "cloud-token-file"];

impl JoinAuth {
    /// `--platform`, and the credential from `--cloud-token-stdin`, `--cloud-token-file` or
    /// `CMUX_CLOUD_ACCESS_TOKEN`. An unreadable one is a usage error that names neither.
    #[cfg(unix)]
    fn read(flags: &Flags) -> anyhow::Result<Self> {
        let credential = crate::cli::joined_machine_credential(
            flags.value("cloud-token-file").map(PathBuf::from),
            flags.has("cloud-token-stdin"),
        )
        .map_err(usage)?;
        Ok(Self { platform: flags.value("platform").map(str::to_owned), credential })
    }

    #[cfg(not(unix))]
    fn read(_flags: &Flags) -> anyhow::Result<Self> {
        Ok(Self::default())
    }
}

fn current(flags: &Flags, auth: &JoinAuth, notes: &mut Vec<String>) -> anyhow::Result<Listing> {
    let net =
        network::pick(choice(flags)?, Box::new(WeftNetwork), || Box::new(TailscaleNetwork::read()));
    let sources = read_sources(auth, notes);
    Ok(model::merge(&sources, net.status(), &net.nodes()))
}

fn list(args: &[String]) -> anyhow::Result<()> {
    let flags = Flags::parse(
        args,
        &["network", JOIN_VALUES[0], JOIN_VALUES[1]],
        &["json", "cloud-token-stdin", "probe", "no-probe"],
    )?;
    let auth = JoinAuth::read(&flags)?;
    let mut notes = Vec::new();
    let mut listing = current(&flags, &auth, &mut notes)?;
    // The human list probes so it never suggests an add that waits out ssh's timeout; `--json`
    // (the app's refresh after every change) probes only when asked, so it pays nothing.
    let json_out = flags.has("json");
    let probe = !flags.has("no-probe") && (!json_out || flags.has("probe"));
    let probe_ms = probe.then(|| probe_available(&mut listing.available, &reach::tcp_probe()));
    if json_out {
        let mut v = serde_json::to_value(&listing)?;
        v.set("notes", json!(notes));
        if let Some(ms) = probe_ms {
            v.set("sshProbe", json!({"ms": ms, "budgetMs": reach::BUDGET.as_millis()}));
        }
        println!("{v}");
        return Ok(());
    }
    print_listing(&listing, &notes);
    Ok(())
}

/// `cmux device SELECTOR show`: the row of `cmux device list` that `SELECTOR` names (id, name or
/// network address), so a device the list shows is always one `show` finds. A selector the list
/// does not name is the machine catalog's (`cmux machine SELECTOR show`: Cloud VMs, this Mac),
/// run as it ran before. Returns the exit code.
fn show(args: &[String]) -> i32 {
    let json_out = args.iter().any(|a| a == "--json");
    let Some(selector) = args.iter().find(|a| !a.starts_with('-')) else {
        eprintln!("cmux device show: needs a device: its id, name or address\n{USAGE}");
        return 2;
    };
    let mut notes = Vec::new();
    let listing = Flags::parse(&[], &[], &[])
        .and_then(|flags| current(&flags, &JoinAuth::default(), &mut notes));
    if let Ok(listing) = &listing
        && let Some(device) = model::find(listing, selector)
    {
        if json_out {
            let mut v = serde_json::to_value(device).unwrap_or(Value::Null);
            v.set("source", json!("device-list"));
            println!("{v}");
        } else {
            print_device(device);
        }
        return 0;
    }
    let mut command = match cmux() {
        Ok(command) => command,
        Err(e) => {
            eprintln!("cmux device show: {e:#}");
            return 1;
        }
    };
    if json_out {
        command.arg("--json");
    }
    command.args(["machine", selector, "show"]);
    match command.status() {
        Ok(status) => status.code().unwrap_or(1),
        Err(e) => {
            eprintln!("cmux device show: cannot run cmux machine {selector} show: {e}");
            1
        }
    }
}

fn print_device(d: &model::Device) {
    let roles: Vec<&str> = d.roles.iter().copied().map(role_words).collect();
    println!("{:<10} {}", "name", d.name);
    println!("{:<10} {}", "id", d.id);
    println!("{:<10} {}", "state", state_words(d.state));
    println!("{:<10} {}", "roles", roles.join(", "));
    if let Some(os) = &d.os {
        println!("{:<10} {os}", "os");
    }
    if let Some(reach) = &d.reach {
        println!("{:<10} {} ({})", "address", reach.address, reach.network);
    }
    if let Some(added) = &d.added_at {
        println!("{:<10} {added}", "added");
    }
    if let Some(detail) = &d.detail {
        println!("{:<10} {detail}", "detail");
    }
}

fn role_words(role: Role) -> &'static str {
    match role {
        Role::RunsAgents => "runs your agents",
        Role::UsesThis => "can use this computer",
        Role::WatchOnly => "can watch only",
    }
}

fn state_words(state: State) -> &'static str {
    match state {
        State::Connected => "connected",
        State::Offline => "offline",
        State::Pending => "waiting for approval",
        State::Error => "not working",
    }
}

/// A device row's detail as the CLI prints it: the plain detail every surface shows, and for a
/// parked peer the command that removes it, which only a terminal can run.
fn cli_detail(d: &model::Device) -> Option<String> {
    let detail = d.detail.clone()?;
    if !d.parked {
        return Some(detail);
    }
    Some(format!("{detail} If it is gone for good: cmux device remove {}", shell_word(&d.name)))
}

fn print_listing(listing: &Listing, notes: &[String]) {
    let net = &listing.network;
    match (&net.this, net.up) {
        (Some(this), true) => println!("Network: {} (this computer is {this})", net.kind.name()),
        _ => println!(
            "Network: none{}",
            net.detail.as_deref().map(|d| format!(" ({d})")).unwrap_or_default()
        ),
    }
    if listing.devices.is_empty() {
        println!("\nNo devices yet. Add one: cmux device add HOST, or Add Device in the cmux app.");
    } else {
        println!("\nDevices:");
        for d in &listing.devices {
            let roles: Vec<&str> = d.roles.iter().copied().map(role_words).collect();
            println!("  {:<28} {:<22} {}", d.name, state_words(d.state), roles.join(", "));
            if let Some(detail) = cli_detail(d) {
                println!("  {:<28} {detail}", "");
            }
        }
    }
    if !listing.invites.is_empty() {
        println!("\nOpen invites:");
        for i in &listing.invites {
            println!(
                "  {} ({}) until {}",
                i.label.as_deref().unwrap_or(&i.id),
                i.role,
                i.expires_at
            );
        }
    }
    if !listing.available.is_empty() {
        println!("\nNot added yet (your network and ~/.ssh/config):");
        for line in available_lines(&listing.available) {
            println!("{line}");
        }
    }
    for pool in &listing.pools {
        println!(
            "\n{} short-lived {}-* machines on your network are not listed (an autoscaled pool).",
            pool.count, pool.stem
        );
    }
    for note in notes {
        println!("\nNote: {note}");
    }
}

/// Probes ssh on every available computer at once ([`reach::probe_all`], one [`reach::BUDGET`]
/// whatever their count) and records each answer in its row. Returns the pass's milliseconds.
fn probe_available(available: &mut [model::Available], probe: &reach::Probe) -> u128 {
    let started = std::time::Instant::now();
    let hosts: Vec<String> = available.iter().map(|a| a.address.clone()).collect();
    for (a, reach) in available.iter_mut().zip(reach::probe_all(&hosts, reach::BUDGET, probe)) {
        a.ssh = Some(reach);
    }
    started.elapsed().as_millis()
}

/// Names a folded line spells out before "and N more".
const UNREACHABLE_NAMES: usize = 12;

/// The "Not added yet" rows: an add command for each computer ssh may reach, then one group for
/// the ones whose ssh did not answer (their add would only wait out ssh's timeout), with the
/// tailnet ACL hint once when any of them is a network computer.
fn available_lines(available: &[model::Available]) -> Vec<String> {
    let (silent, offered): (Vec<_>, Vec<_>) =
        available.iter().partition(|a| a.ssh == Some(reach::SshReach::NoAnswer));
    let mut lines: Vec<String> = offered
        .iter()
        .map(|a| {
            format!(
                "  {:<28} {:<10} cmux device add {} --yes",
                a.name,
                a.os,
                shell_word(&a.address)
            )
        })
        .collect();
    if silent.is_empty() {
        return lines;
    }
    let mut names: Vec<&str> =
        silent.iter().take(UNREACHABLE_NAMES).map(|a| a.name.as_str()).collect();
    let more = silent.len().saturating_sub(UNREACHABLE_NAMES);
    let more_text = format!("and {more} more");
    if more > 0 {
        names.push(&more_text);
    }
    lines.push(format!("  ssh not reachable from here ({}): {}", silent.len(), names.join(", ")));
    if silent.iter().any(|a| a.found == model::Found::Network) {
        lines.push(
            "    If `tailscale ping HOST` works, the tailnet's ACL does not let this computer reach its port 22: add a rule like { \"src\": [\"autogroup:member\"], \"dst\": [\"HOST\"], \"ip\": [\"tcp:22\"] } or turn on Tailscale SSH there, then list again.".into(),
        );
    }
    lines
}

/// `text` as one shell word for a command a person copies: as is when it is
/// only letters, digits and `@%+=:,./-_`, else single-quoted (an ssh alias
/// may hold anything ssh's config grammar allows).
fn shell_word(text: &str) -> String {
    let plain = !text.is_empty()
        && text.chars().all(|c| c.is_ascii_alphanumeric() || "@%+=:,./-_".contains(c));
    if plain { text.to_owned() } else { format!("'{}'", text.replace('\'', "'\\''")) }
}

/// Who did it, for the audit: the login when known, else the OS user.
fn actor() -> String {
    std::env::var("USER")
        .or_else(|_| std::env::var("USERNAME"))
        .unwrap_or_else(|_| "unknown".into())
}

pub(crate) fn record(event: &str, fields: Value) {
    let mut entry = json!({"event": event, "by": actor(), "via": "cli"});
    if let (Some(map), Some(extra)) = (entry.as_object_mut(), fields.as_object()) {
        map.extend(extra.clone());
    }
    audit::append(&entry);
}

/// `cmux device add HOST --yes`: the direct ssh enroll that copies this binary, as before. With
/// `--hub`, the hub join over key-only ssh (`hub_join`: the join script downloads the far
/// machine's own build, so a Mac sets up a Linux box), which needs a cmux sign-in.
fn add(args: &[String]) -> anyhow::Result<()> {
    // The whole command's time, from before the sign-in token is read (the app may mint one).
    let started = std::time::Instant::now();
    let flags = Flags::parse(
        args,
        &["name", JOIN_VALUES[0], JOIN_VALUES[1]],
        &["json", "yes", "hub", "cloud-token-stdin"],
    )?;
    let [host] = flags.positional.as_slice() else {
        return Err(usage("needs exactly one HOST (a name, an address or user@host)"));
    };
    match AddRoute::of(flags.has("hub")) {
        AddRoute::Enroll => enroll(host, &flags),
        AddRoute::HubJoin => match access_token(&flags)? {
            Some(access) => hub_join(host, &flags, access, started),
            None => bail!(
                "not signed in to cmux here, so {host} cannot join through the hub\nnext: cmux login, then add it again, or drop --hub to add it as a direct ssh peer"
            ),
        },
    }
}

/// Which way `cmux device add HOST --yes` adds a machine. The direct ssh enroll is the default
/// (interim-coord, 2026-11-20: no default flip); the hub join only with `--hub`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AddRoute {
    /// `cmux acp host enroll`: this binary copied to HOST, a peer of this computer's daemon.
    Enroll,
    /// The hub join over key-only ssh (acpmux `cli/ssh_join.rs`); needs a cmux sign-in.
    HubJoin,
}

impl AddRoute {
    fn of(hub: bool) -> Self {
        if hub { Self::HubJoin } else { Self::Enroll }
    }
}

/// The person's cmux access token: `--cloud-token-file`, `--cloud-token-stdin` or
/// `CMUX_CLOUD_ACCESS_TOKEN`, else one the signed-in app mints; `None` when there is neither.
#[cfg(unix)]
fn access_token(flags: &Flags) -> anyhow::Result<Option<zeroize::Zeroizing<String>>> {
    let auth = JoinAuth::read(flags)?;
    let token = match auth.credential {
        Some(credential) => Some(credential),
        None => crate::cli::app_access_token().ok(),
    };
    Ok(token.map(zeroize::Zeroizing::new))
}

#[cfg(not(unix))]
fn access_token(_flags: &Flags) -> anyhow::Result<Option<zeroize::Zeroizing<String>>> {
    Ok(None)
}

/// The hub join (acpmux `cli/ssh_join.rs`, the same steps the app's `_acpmux/machine_join_ssh`
/// runs): each step as it goes, then the machine or the failure's next step.
fn hub_join(
    host: &str,
    flags: &Flags,
    access: zeroize::Zeroizing<String>,
    started: std::time::Instant,
) -> anyhow::Result<()> {
    use acpmux::cli::ssh_join;
    #[cfg(unix)]
    let hub = Some(
        crate::cli::platform_origin(flags.value("platform"), &|key: &str| std::env::var(key).ok())
            .map_err(usage)?,
    );
    #[cfg(not(unix))]
    let hub = flags.value("platform").map(str::to_owned);
    let request = ssh_join::Request {
        host: host.to_owned(),
        name: flags.value("name").map(str::to_owned),
        hub,
    };
    let json_out = flags.has("json");
    // `started`: the whole command's time: the join, then this Mac's own join and the wait for the
    // hub to list the machine (Door A timing run: "Added doora-vm-1 in 12 s" after 33.3 s).
    let mut emit = |p: ssh_join::Progress| {
        if json_out {
            let mut line = serde_json::to_value(&p).unwrap_or_default();
            line.set("event", json!("progress"));
            println!("{line}");
        } else if p.state == "running" && p.detail.is_empty() {
            println!("  {:<8} {:>3} s  {}", p.step.as_str(), p.seconds, p.step.doing());
        } else {
            println!("  {:<8} {:>3} s  {}", p.step.as_str(), p.seconds, p.detail);
        }
        let _ = std::io::stdout().flush();
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("cannot start the join")?;
    #[cfg(unix)]
    let mac_access = zeroize::Zeroizing::new(access.as_str().to_owned());
    let outcome = runtime.block_on(ssh_join::join_as(&request, access, &mut emit));
    let name = outcome.machine.as_ref().map_or(host, |m| m.name.as_str());
    // This Mac on the hub mesh too, as the same person: the far machine's join grants the
    // person's own machines, and a grant reaches only a machine on the mesh (this_mac.rs).
    #[cfg(unix)]
    let this_mac = match (&outcome.machine, request.hub.as_deref()) {
        (Some(machine), Some(origin)) => {
            let mut acp = |words: &[&str], stdin: Option<&str>| {
                crate::cli::acp_json(words, stdin, std::time::Duration::from_secs(60))
            };
            if json_out {
                println!(
                    "{}",
                    json!({"event": "progress", "step": "this_mac", "state": "running",
                           "seconds": started.elapsed().as_secs()})
                );
            } else {
                println!(
                    "  {:<8} {:>3} s  putting this Mac on the mesh",
                    "this-mac",
                    started.elapsed().as_secs()
                );
            }
            let _ = std::io::stdout().flush();
            // The hub lists it by its joined name, else by the host name an older acpmux on it
            // heartbeats with.
            Some(this_mac::run(
                origin,
                &mac_access,
                &machine.name,
                machine.hostname.as_deref(),
                this_mac::LISTED_WITHIN,
                &mut acp,
            ))
        }
        _ => None,
    };
    #[cfg(not(unix))]
    let this_mac: Option<this_mac::Done> = None;
    let seconds = started.elapsed().as_secs();
    record(
        if outcome.ok { "device.added" } else { "device.add_failed" },
        json!({
            "device": format!("joined:{name}"),
            "host": host,
            "method": "hub-join",
            "seconds": seconds,
            "joinSeconds": outcome.seconds,
            "failure": outcome.failure.as_ref().map(|f| f.kind),
        }),
    );
    if json_out {
        let mut line = outcome.to_value();
        line.set("event", json!("done"));
        line.set("seconds", json!(seconds));
        line.set("joinSeconds", json!(outcome.seconds));
        if let Some(done) = &this_mac {
            line.set("thisMac", done.to_value());
        }
        println!("{line}");
    }
    match (&outcome.machine, &outcome.failure) {
        (Some(machine), _) => {
            if !json_out {
                if outcome.already_joined {
                    // Door A re-add: the machine kept its record, and no join line was minted.
                    println!(
                        "{} was already joined to your account: kept its record {}",
                        machine.name, machine.machine_id
                    );
                }
                println!("{}", this_mac::added_line(&machine.name, seconds, this_mac.as_ref()));
            }
            Ok(())
        }
        (None, Some(failure)) => bail!("{}\nnext: {}", failure.message, failure.next),
        (None, None) => bail!("{host} was not added"),
    }
}

/// The direct ssh enroll (`cmux acp host enroll`): this binary copied to HOST, which then runs
/// as a peer of this computer's daemon.
fn enroll(host: &str, flags: &Flags) -> anyhow::Result<()> {
    let mut enroll =
        vec!["acp".to_owned(), "host".into(), "enroll".into(), host.to_owned(), "--json".into()];
    if let Some(name) = flags.value("name") {
        enroll.extend(["--name".into(), name.to_owned()]);
    }
    let mut child = cmux()?
        .args(&enroll)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .context("cannot start the enroll")?;
    let stdout = child.stdout.take().context("no enroll output")?;
    let mut report = Value::Null;
    for line in std::io::BufReader::new(stdout).lines() {
        let line = line?;
        let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
        if flags.has("json") {
            println!("{line}");
        } else if let Some(step) = v["step"].as_str() {
            let state = v["state"].as_str().unwrap_or_default();
            let detail = v["detail"].as_str().unwrap_or_default();
            println!("  {step:<10} {state:<6} {detail}");
            if let Some(fix) = v["fix"].as_str() {
                println!("  {:<10} fix: {fix}", "");
            }
        }
        if v.get("report").is_some() {
            report = v["report"].clone();
        }
    }
    let status = child.wait()?;
    let ok = status.success() && report["ok"].as_bool() == Some(true);
    let name = report["name"].as_str().unwrap_or(host);
    record(
        if ok { "device.added" } else { "device.add_failed" },
        json!({"device": format!("peer:{name}"), "host": host, "method": "enroll"}),
    );
    if !ok {
        bail!("{name} was not added; the step that failed says why");
    }
    if !flags.has("json") {
        println!("Added {name}. It runs your agents now.");
    }
    Ok(())
}

/// `cmux device invite`: mints a one-use join line on the cmux platform for a new computer to
/// join this account as a machine that runs agents. The caller's credential is
/// `--cloud-token-stdin`, `--cloud-token-file` or `CMUX_CLOUD_ACCESS_TOKEN`, else the signed-in
/// cmux app's (as `cmux auth token`), so a plain `cmux device invite` works wherever the app is
/// signed in.
#[cfg(unix)]
fn invite(args: &[String]) -> anyhow::Result<()> {
    let flags = Flags::parse(
        args,
        &["role", "ttl", "label", "channel", "platform", "cloud-token-file"],
        &["json", "cloud-token-stdin"],
    )?;
    // The platform's join token carries no role: the machine joins as a full member of the team.
    // A role it cannot enforce is refused before anything is minted, never echoed back.
    match flags.value("role") {
        None | Some("client") => {}
        Some("read-only") => {
            return Err(usage(
                "--role read-only cannot be enforced by a join line (the computer joins as a full \
                 member of your team); for a watch-only device run `cmux acp host ticket new --role \
                 read-only`",
            ));
        }
        Some(_) => return Err(usage("--role takes client (the default and only join-line role)")),
    }
    let channel = flags.value("channel").unwrap_or(crate::cli::DEFAULT_INVITE_CHANNEL);
    crate::cli::check_invite_channel(channel).map_err(|e| usage(e.0))?;
    let ttl = flags.value("ttl").map(crate::cli::parse_ttl).transpose().map_err(|e| usage(e.0))?;
    let auth = crate::cli::PlatformAuth {
        platform: flags.value("platform").map(str::to_owned),
        token_file: flags.value("cloud-token-file").map(PathBuf::from),
        token_stdin: flags.has("cloud-token-stdin"),
    };
    let env = |key: &str| std::env::var(key).ok();
    let origin = crate::cli::platform_origin(auth.platform.as_deref(), &env).map_err(usage)?;
    let given = crate::cli::read_platform_credential(&auth, &env, &mut std::io::stdin().lock())
        .map_err(usage)?;
    let credential = match given {
        Some(credential) => credential,
        None => crate::cli::app_access_token().map_err(|why| {
            anyhow!(
                "{why}. Next: sign in to the cmux app (or run `cmux login`), then run this again; \
                 or pass --cloud-token-file PATH (or set CMUX_CLOUD_ACCESS_TOKEN)"
            )
        })?,
    };
    let platform =
        crate::cli::Platform::new(origin, credential, std::time::Duration::from_secs(20))?;
    let invite = crate::cli::mint_invite(&platform, flags.value("label"), ttl, channel)?;
    let v = invite.json;
    record(
        "device.invited",
        json!({"invite": v["joinTokenId"], "label": v["name"], "expires_at": v["expiresAt"], "channel": channel}),
    );
    if flags.has("json") {
        println!("{v}");
    } else {
        println!("On the new computer, run:\n\n  {}\n", v["line"].as_str().unwrap_or_default());
        println!(
            "It installs acpmux from the {channel} channel (that channel's current build), joins \
             your team and works once; it {}.",
            invite.expiry
        );
    }
    Ok(())
}

#[cfg(not(unix))]
fn invite(_args: &[String]) -> anyhow::Result<()> {
    bail!("device invite is unavailable on this platform")
}

/// Runs one removal step; `stdin_line` (a credential) goes to its stdin, then it closes.
fn run_step(args: &[&str], stdin_line: Option<&str>) -> std::io::Result<std::process::Output> {
    let Some(line) = stdin_line else {
        return cmux().map_err(std::io::Error::other)?.args(args).stdin(Stdio::null()).output();
    };
    let mut child = cmux()
        .map_err(std::io::Error::other)?
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(line.as_bytes())?;
        stdin.write_all(b"\n")?;
    }
    child.wait_with_output()
}

fn confirm(question: &str) -> anyhow::Result<bool> {
    if !std::io::stdin().is_terminal() {
        return Ok(false);
    }
    print!("{question} [y/N] ");
    std::io::stdout().flush()?;
    let mut answer = String::new();
    std::io::stdin().read_line(&mut answer)?;
    Ok(matches!(answer.trim().to_ascii_lowercase().as_str(), "y" | "yes"))
}

fn remove(args: &[String]) -> anyhow::Result<()> {
    let flags = Flags::parse(
        args,
        &["network", JOIN_VALUES[0], JOIN_VALUES[1]],
        &["json", "yes", "cloud-token-stdin"],
    )?;
    let auth = JoinAuth::read(&flags)?;
    let [key] = flags.positional.as_slice() else {
        return Err(usage("needs exactly one device: its id, name or address (cmux device list)"));
    };
    let mut notes = Vec::new();
    let listing = current(&flags, &auth, &mut notes)?;
    // An open invite is removed by its ticket id.
    if let Some(invite) = listing.invites.iter().find(|i| i.id == *key) {
        let v = run_json(&["acp", "host", "ticket", "revoke", &invite.id, "--json"])?;
        record("device.invite_revoked", json!({"invite": invite.id}));
        if flags.has("json") {
            println!("{}", json!({"removed": {"invite": invite.id}, "result": v}));
        } else {
            println!("Cancelled the invite {}.", invite.id);
        }
        return Ok(());
    }
    let Some(device) = model::find(&listing, key).cloned() else {
        // A joined machine the list no longer offers (revoked, so it lets nothing in) still
        // shows in `machine list` as revoked: removing it only takes it off the lists. Only
        // the hub's own list says it is revoked; one already removed stays removed.
        if let Some(machine_id) = key.strip_prefix("joined:").filter(|id| !id.is_empty()) {
            if !removed::ids().contains(machine_id) {
                #[cfg(unix)]
                let rows = crate::cli::joined_machine_rows(
                    auth.platform.as_deref(),
                    auth.credential.clone(),
                );
                #[cfg(not(unix))]
                let rows = None;
                if !removed::listed_revoked(rows, machine_id)? {
                    bail!(
                        "{machine_id} is not a revoked machine of this team (cmux machine list shows them)"
                    );
                }
            }
            if !flags.has("yes") {
                println!("Removing {machine_id} will:\n  - leave the machine list");
                if !confirm("Remove it?")? {
                    bail!("not removed (pass --yes to remove without asking)");
                }
            }
            removed::add(machine_id)?;
            record("device.removed", json!({"device": key, "done": ["leave the machine list"]}));
            if flags.has("json") {
                println!(
                    "{}",
                    json!({"removed": {"joined": machine_id}, "done": ["leave the machine list"], "failed": []})
                );
            } else {
                println!("Removed {machine_id} from the machine list.");
            }
            return Ok(());
        }
        bail!("no device {key:?} here (cmux device list shows them)");
    };
    let steps = removal::plan(&device);
    if !flags.has("yes") {
        let what: Vec<&str> = steps.iter().map(|s| s.what.as_str()).collect();
        println!("Removing {} will:\n  - {}", device.name, what.join("\n  - "));
        if !confirm("Remove it?")? {
            bail!("not removed (pass --yes to remove without asking)");
        }
    }
    let mut done = Vec::new();
    let mut failed = Vec::new();
    for step in &steps {
        let mut args: Vec<&str> = step.args.iter().map(String::as_str).collect();
        // A joined machine's revoke signs in as this remove did: the credential on its
        // stdin, never in its argv or environment.
        let credential =
            if args.first() == Some(&"machine") { auth.credential.as_deref() } else { None };
        if args.first() == Some(&"machine")
            && let Some(platform) = auth.platform.as_deref()
        {
            args.extend(["--platform", platform]);
        }
        if credential.is_some() {
            args.push("--cloud-token-stdin");
        }
        let out = run_step(&args, credential);
        match out {
            Ok(o) if o.status.success() => done.push(step.what.clone()),
            Ok(o) => failed.push(
                json!({"step": step.what, "error": String::from_utf8_lossy(&o.stderr).trim()}),
            ),
            Err(e) => failed.push(json!({"step": step.what, "error": e.to_string()})),
        }
    }
    // A joined machine that is fully removed leaves every list (the platform keeps it, revoked).
    if failed.is_empty() {
        for via in &device.via {
            if let Via::Joined { machine_id } = via
                && let Err(e) = removed::add(machine_id)
            {
                failed.push(json!({"step": "leave the machine list", "error": format!("{e:#}")}));
            }
        }
    }
    record(
        if failed.is_empty() { "device.removed" } else { "device.remove_partial" },
        json!({"device": device.id, "name": device.name, "done": done, "failed": failed}),
    );
    if flags.has("json") {
        println!("{}", json!({"removed": device, "done": done, "failed": failed}));
    } else {
        for d in &done {
            println!("  done: {d}");
        }
        for f in &failed {
            println!(
                "  failed: {} ({})",
                f["step"].as_str().unwrap_or_default(),
                f["error"].as_str().unwrap_or_default()
            );
        }
    }
    if !failed.is_empty() {
        bail!(
            "{} is only partly removed; run this again after fixing the failed step",
            device.name
        );
    }
    if !flags.has("json") {
        println!("Removed {}.", device.name);
    }
    Ok(())
}

fn audit_path() -> anyhow::Result<PathBuf> {
    Ok(host_config::dir()?.join(audit::FILE))
}

fn show_audit(args: &[String]) -> anyhow::Result<()> {
    let flags = Flags::parse(args, &["limit"], &["json"])?;
    let limit: usize = match flags.value("limit") {
        Some(n) => n.parse().map_err(|_| usage("--limit must be a number"))?,
        None => 50,
    };
    let path = audit_path()?;
    let text = std::fs::read_to_string(&path).unwrap_or_default();
    let entries: Vec<Value> = text.lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
    let start = entries.len().saturating_sub(limit);
    let recent: Vec<Value> = entries[start..].iter().rev().cloned().collect();
    if flags.has("json") {
        println!("{}", json!({"path": path.display().to_string(), "entries": recent}));
        return Ok(());
    }
    if recent.is_empty() {
        println!("No device activity on this computer yet.");
    }
    for e in &recent {
        let what = e["event"].as_str().or(e["decision"].as_str()).unwrap_or("event");
        let who = e["name"]
            .as_str()
            .or(e["device"].as_str())
            .or(e["login"].as_str())
            .or(e["invite"].as_str())
            .unwrap_or("");
        println!("{}  {what:<22} {who}", e["ts"].as_str().unwrap_or_default());
    }
    Ok(())
}

fn show_network(args: &[String]) -> anyhow::Result<()> {
    let flags = Flags::parse(args, &["network"], &["json"])?;
    let net =
        network::pick(
            choice(&flags)?,
            Box::new(WeftNetwork),
            || Box::new(TailscaleNetwork::read()),
        );
    let status = net.status();
    if flags.has("json") {
        let nodes = net.nodes();
        println!(
            "{}",
            json!({"network": status, "nodes": nodes.len(), "online": nodes.iter().filter(|n| n.online).count()})
        );
    } else if status.up {
        println!(
            "{}: up, this computer is {}",
            status.kind.name(),
            status.this.unwrap_or_default()
        );
    } else {
        println!("{}: not up. {}", status.kind.name(), status.detail.unwrap_or_default());
    }
    Ok(())
}
