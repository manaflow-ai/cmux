//! `acpmux hooks provider add|ls|rm|check`: the person's hook providers, which the daemon serves
//! to every chat it starts (`hook_providers.rs`; Leo, 2026-12-06: "why not put it into the
//! product? share the servers").

use std::collections::BTreeMap;
use std::time::Duration;

use serde_json::json;

use crate::hook_providers::{self, OnError, Provider};

pub const USAGE: &str = "\
usage: acpmux hooks provider add NAME --url URL --events EVENT[,EVENT...] [--matcher REGEX]
                                 [--timeout SECONDS] [--on-error allow|deny]
                                 [--header NAME=VALUE]... [--env VAR]... [--owns PATTERN]...
       acpmux hooks provider ls [--json]
       acpmux hooks provider rm NAME
       acpmux hooks provider check [NAME]

A provider answers Claude Code hook events for every chat this daemon starts, on the chat's own
control stream: its input JSON is POSTed to URL and a 2xx JSON answer is the hook's output, as for
a \"type\": \"http\" hook. ${VAR} in a header takes the chat's env value of a VAR named with --env.
--on-error deny blocks the call when the provider cannot answer; allow (the default) lets it go on.
--owns names hook entries of your Claude user settings the provider replaces (a URL prefix such as
http://127.0.0.1:PORT/ for http entries, else a glob over a command, * any run of characters):
Claude chats the daemon starts load the user settings without them.
A change reaches chats started after it.";

/// Runs `acpmux hooks ...` with `args` after `hooks`; the process exit code.
pub async fn run(args: &[String]) -> i32 {
    let home = crate::config::home();
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["provider", "add", name, rest @ ..] => match parse_add(name, rest) {
            Ok(provider) => match hook_providers::save(&home, &provider) {
                Ok(path) => {
                    println!("registered hook provider {} ({})", provider.name, path.display());
                    println!(
                        "chats started from now on use it; `acpmux hooks provider check {}` probes it",
                        provider.name
                    );
                    0
                }
                Err(why) => fail(&why),
            },
            Err(why) => fail(&why),
        },
        ["provider", "ls"] | ["provider", "list"] => {
            for p in hook_providers::load(&home) {
                println!(
                    "{}\t{}\t{}\ton-error={}\ttimeout={}s{}",
                    p.name,
                    p.url,
                    p.events.join(","),
                    match p.on_error {
                        OnError::Allow => "allow",
                        OnError::Deny => "deny",
                    },
                    p.timeout_s,
                    if p.owns.is_empty() {
                        String::new()
                    } else {
                        format!("\towns={}", p.owns.join(","))
                    },
                );
            }
            0
        }
        ["provider", "ls", "--json"] => {
            let list = hook_providers::load(&home);
            println!("{}", serde_json::to_string_pretty(&list).unwrap_or_else(|_| "[]".into()));
            0
        }
        ["provider", "rm", name] | ["provider", "remove", name] => {
            match hook_providers::remove(&home, name) {
                Ok(true) => {
                    println!(
                        "removed hook provider {name}; chats started from now on no longer use it"
                    );
                    0
                }
                Ok(false) => {
                    fail(&format!("no hook provider named {name} (`acpmux hooks provider ls`)"))
                }
                Err(why) => fail(&why),
            }
        }
        ["provider", "check", names @ ..] => check(&home, names).await,
        _ => {
            eprintln!("{USAGE}");
            2
        }
    }
}

fn fail(why: &str) -> i32 {
    eprintln!("acpmux hooks: {why}");
    1
}

fn parse_add(name: &str, rest: &[&str]) -> Result<Provider, String> {
    let mut p = Provider {
        name: name.to_owned(),
        url: String::new(),
        events: Vec::new(),
        matcher: None,
        timeout_s: hook_providers::DEFAULT_TIMEOUT_S,
        on_error: OnError::Allow,
        headers: BTreeMap::new(),
        env: Vec::new(),
        owns: Vec::new(),
    };
    let mut it = rest.iter();
    while let Some(flag) = it.next() {
        let (flag, inline) = match flag.split_once('=') {
            Some((f, v)) if f.starts_with("--") => (f, Some(v)),
            _ => (*flag, None),
        };
        let mut value = || -> Result<String, String> {
            inline
                .map(str::to_owned)
                .or_else(|| it.next().map(|v| (*v).to_owned()))
                .ok_or_else(|| format!("{flag} needs a value\n{USAGE}"))
        };
        match flag {
            "--url" => p.url = value()?,
            "--events" => p.events.extend(
                value()?.split(',').map(str::trim).filter(|e| !e.is_empty()).map(str::to_owned),
            ),
            "--matcher" => p.matcher = Some(value()?),
            "--timeout" => {
                let v = value()?;
                p.timeout_s = v.parse().map_err(|_| format!("--timeout {v:?}: whole seconds"))?;
            }
            "--on-error" => {
                p.on_error = match value()?.as_str() {
                    "allow" => OnError::Allow,
                    "deny" => OnError::Deny,
                    other => return Err(format!("--on-error {other:?}: allow or deny")),
                }
            }
            "--header" => {
                let v = value()?;
                let (k, val) =
                    v.split_once('=').ok_or_else(|| format!("--header {v:?}: NAME=VALUE"))?;
                p.headers.insert(k.trim().to_owned(), val.to_owned());
            }
            "--env" => p.env.push(value()?),
            "--owns" => p.owns.push(value()?),
            other => return Err(format!("unknown flag {other}\n{USAGE}")),
        }
    }
    match p.invalid() {
        Some(why) => Err(why),
        None => Ok(p),
    }
}

/// POSTs a probe to each provider (or those named): a `Notification` input no guard acts on.
async fn check(home: &std::path::Path, names: &[&str]) -> i32 {
    let list: Vec<Provider> = hook_providers::load(home)
        .into_iter()
        .filter(|p| names.is_empty() || names.contains(&p.name.as_str()))
        .collect();
    if list.is_empty() {
        return fail("no hook provider to check (`acpmux hooks provider ls`)");
    }
    let env: BTreeMap<String, String> = std::env::vars().collect();
    let probe = json!({
        "hook_event_name": "Notification",
        "session_id": "acpmux-hooks-check",
        "message": "acpmux hooks provider check",
    });
    let mut bad = 0;
    for p in &list {
        let started = std::time::Instant::now();
        let bound = Duration::from_secs(p.timeout_s.min(10));
        match hook_providers::post(p, &probe, &env, bound).await {
            hook_providers::Reply::Output(_) => {
                println!("{}: ok in {} ms", p.name, started.elapsed().as_millis())
            }
            hook_providers::Reply::Failed(why) => {
                bad += 1;
                println!(
                    "{}: {why} (chats {} its calls)",
                    p.name,
                    if p.on_error == OnError::Deny { "block" } else { "go on without" }
                );
            }
        }
    }
    i32::from(bad > 0)
}
