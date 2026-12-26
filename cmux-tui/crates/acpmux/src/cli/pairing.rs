//! `acpmux host ticket new|ls|revoke|full-access` (the minting machine) and
//! `printf '%s\n' TICKET | acpmux host join` (the new one); `cmux host
//! ticket|join` run the same. The ticket reaches `host join` on stdin, never
//! in argv, where other users of the machine read it (`ps`,
//! `/proc/PID/cmdline`); `host join TICKET` still works and warns. See `crate::pairing` for the model and `server/pairing.rs` for the
//! daemon's side. Every command prints one JSON object with `--json`; exit
//! codes are 0 ok, 1 failed, 2 usage (`errors.rs`).

use std::sync::Arc;

use anyhow::{Context, Result, anyhow};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message as Frame;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

use crate::cli::command::TicketCmd;
use crate::client::Client;
use crate::errors::AppError;
use crate::output::print_json;
use crate::pairing::{Role, Ticket};
use crate::rpc::{Message, method};
use cmux_json::JsonSet as _;

/// The sha256 of `web/public/tui/install-static.sh`, the install script the
/// new machine runs before it joins. cmux.com serves it unchanged forever at
/// [`install_url`]; `cmux-tui/scripts/install-static-pin.py --write` sets
/// this, and its check (tests/test_tui_install_pin.py) fails when it differs.
const INSTALL_STATIC_SHA256: &str =
    "62891caac9c2e52c0554e83368a7101c26c764cf6709b95659565a01cb96168c";

/// The immutable copy of the install script at [`INSTALL_STATIC_SHA256`].
/// `CMUX_INSTALL_URL` overrides it; the line still checks the pinned sha256.
fn install_url() -> String {
    format!("https://cmux.com/tui/install-static/{INSTALL_STATIC_SHA256}.sh")
}

/// What a daemon-role command shows where the new machine's address goes.
const ADVERTISE_PLACEHOLDER: &str = "<wss:// address of the new machine>";

/// How long a redeem may take end to end.
const REDEEM_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

pub(crate) async fn ticket(client: Arc<Client>, cmd: TicketCmd, json_out: bool) -> Result<()> {
    let v = match cmd {
        TicketCmd::New { role, ttl, url, label } => {
            let role = Role::parse(&role).ok_or_else(|| {
                AppError::usage(format!("--role must be daemon, client or read-only, not {role:?}"))
            })?;
            let ttl = parse_ttl(&ttl)?;
            let mut params = json!({"role": role.as_str(), "ttlSeconds": ttl});
            if let Some(url) = url {
                params.set("url", json!(url));
            }
            if let Some(label) = label {
                params.set("label", json!(label));
            }
            let mut v = client
                .request(method::MUX_PAIR_TICKET_NEW, params)
                .await
                .map_err(|e| explain_person_required(e, NEW_TICKET_IN_THE_APP))?;
            let ticket = v["ticket"].as_str().unwrap_or_default().to_owned();
            // A daemon-role join also names the address this machine dials
            // the new one at; the placeholder fails until it is filled in.
            let advertise = match role {
                Role::Daemon => format!(" --advertise '{ADVERTISE_PLACEHOLDER}'"),
                Role::Client | Role::ReadOnly | Role::Phone => String::new(),
            };
            v.set("install_command", json!(format!("{}{advertise}", install_command(&ticket))));
            v.set("join_command", json!(format!("{}{advertise}", join_line("cmux", "", &ticket))));
            if !json_out {
                print_minted(&v);
                return Ok(());
            }
            v
        }
        TicketCmd::Ls => {
            let v = client.request(method::MUX_PAIR_LIST, json!({})).await?;
            if !json_out {
                print_list(&v);
                return Ok(());
            }
            v
        }
        TicketCmd::FullAccess { id, state } => {
            let v = full_access(&client, &id, state == "on").await?;
            if !json_out {
                let name = v["device"]["name"].as_str().unwrap_or(&id);
                match v["allows"].as_str() {
                    Some(allows) => println!("Full access on: {allows}"),
                    None => println!(
                        "Full access off for {name}{}",
                        match v["held_again"].as_u64() {
                            Some(n) if n > 0 =>
                                format!("; {n} chat(s) back in their policy's mode"),
                            _ => String::new(),
                        }
                    ),
                }
                return Ok(());
            }
            v
        }
        TicketCmd::Revoke { id } => {
            let v = client.request(method::MUX_PAIR_REVOKE, json!({"id": id})).await?;
            if !json_out {
                let r = &v["revoked"];
                if let Some(device) = r["used_by"].as_str() {
                    println!(
                        "That ticket was already used; the machine it paired stays paired. Revoke it: cmux host ticket revoke {device}"
                    );
                }
                println!(
                    "revoked {} {}{}{}",
                    r["kind"].as_str().unwrap_or("-"),
                    r["name"].as_str().or(r["id"].as_str()).unwrap_or("-"),
                    if r["already"] == true { " (it already was)" } else { "" },
                    match v["closed_connections"].as_u64() {
                        Some(n) if n > 0 => format!("; closed {n} open connection(s)"),
                        _ => String::new(),
                    }
                );
                return Ok(());
            }
            v
        }
    };
    print_json(&v);
    Ok(())
}

/// `host ticket full-access ID on|off` (`_acpmux/pair_set`).
async fn full_access(client: &Client, id: &str, on: bool) -> Result<Value> {
    client.request(method::MUX_PAIR_SET, json!({"id": id, "fullAccess": on})).await.map_err(|e| {
        explain_person_required(
            e,
            "the CLI cannot turn Full access on for a machine: only the cmux app may (Settings > Devices). `cmux host ticket full-access ID off` still turns it off.",
        )
    })
}

/// Where the person makes a ticket when the daemon takes one only from the person: the title and the
/// button of `PairingTicketsStrings.swift`.
const NEW_TICKET_IN_THE_APP: &str = "only the person makes a ticket on this Mac. In the cmux app, open Settings > Devices, find Pairing Tickets and click Make Ticket and Copy Command. It copies one command for the other computer, which works once, for 15 minutes. `cmux host ticket ls` and `cmux host ticket revoke ID` still work here.";

/// A daemon-role join lets the other machine in here, so it needs the person in the same way; the app
/// has no button for this side.
const DAEMON_JOIN_NEEDS_A_PERSON: &str = "this Mac does not let another machine drive it from a pasted daemon ticket: only the person lets a machine in. Make the ticket on this Mac instead: in the cmux app, open Settings > Devices, find Pairing Tickets and click Make Ticket and Copy Command, then run that command on the other computer.";

/// The daemon's "only the person" refusal in words that say where the person does it; any other error as
/// it is.
fn explain_person_required(e: anyhow::Error, words: &str) -> anyhow::Error {
    let person = e.downcast_ref::<crate::client::DaemonError>().is_some_and(|d| {
        d.0.data.as_ref().and_then(|v| v.get("reason")).and_then(Value::as_str)
            == Some(crate::hub::person::REASON)
    });
    if person {
        AppError::new(crate::errors::Code::Runtime, "person_required", words).into()
    } else {
        e
    }
}

/// `900`, `900s`, `15m` or `2h` as seconds.
fn parse_ttl(text: &str) -> Result<u64> {
    let text = text.trim();
    let (digits, unit) = match text.char_indices().find(|(_, c)| !c.is_ascii_digit()) {
        Some((at, _)) => text.split_at(at),
        None => (text, "s"),
    };
    let n: u64 = digits
        .parse()
        .map_err(|_| AppError::usage(format!("--ttl {text:?}: use 900, 15m or 2h")))?;
    let scale = match unit {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        _ => return Err(AppError::usage(format!("--ttl {text:?}: use 900, 15m or 2h")).into()),
    };
    Ok(n.saturating_mul(scale))
}

fn install_command(ticket: &str) -> String {
    let url = std::env::var("CMUX_INSTALL_URL").unwrap_or_else(|_| install_url());
    install_line(&url, INSTALL_STATIC_SHA256, ticket)
}

/// Installs cmux, then joins with the CLI it installed (at the script's
/// default `~/.cmux/bin`). Never `curl | sh` of a moving URL (cmuxterm-hq
/// docs/design/linux-signed-packages.md, section 4): the script is saved in a
/// fresh `mktemp -d` directory (only this user opens it, so the file checked
/// is the file run), checked against `sha256` (`sha256sum`, or `shasum -a 256`
/// on a Mac), and run only when it matches; the join runs only after the
/// install succeeded. A Mac asks for the current cmux app's build
/// (`--nightly`): the script's default there is the classic build of `main`,
/// which has no `cmux host join`. The ticket goes to `cmux host join`, not to the script:
/// a script that does not join (cmux.com served one on 2026-10-22) would
/// install and stop, and a script that does join would spend the single-use
/// ticket before a second join.
fn install_line(url: &str, sha256: &str, ticket: &str) -> String {
    format!(
        "(d=\"$(mktemp -d)\" && curl -fsSL {url} -o \"$d/install.sh\" \\
         && echo \"{sha256}  $d/install.sh\" | $(command -v sha256sum || echo shasum -a 256) -c - \\
         && sh \"$d/install.sh\" $([ \"$(uname)\" = Darwin ] && echo --nightly); s=$?; rm -rf \"$d\"; exit \"$s\") && {}",
        join_line("\"$HOME/.cmux/bin/cmux\"", " --serve", ticket)
    )
}

/// `cmux host join` with the ticket on stdin. `printf` is a shell builtin,
/// so no process ever has the ticket in its argv.
fn join_line(cmux: &str, flags: &str, ticket: &str) -> String {
    format!("printf '%s\\n' '{ticket}' | {cmux} host join{flags}")
}

fn print_minted(v: &Value) {
    let s = |k: &str| v[k].as_str().unwrap_or("-").to_owned();
    println!("Ticket {} ({}), single use, expires {}.", s("id"), s("role"), s("expires_at"));
    if v["role"] == "daemon" {
        println!(
            "Replace {ADVERTISE_PLACEHOLDER} with the wss:// URL this machine reaches the new one at."
        );
    }
    if s("url").starts_with("ws://") {
        println!(
            "The new machine dials {} on itself: forward that port to this machine first (ssh -L), or mint with --url wss://… instead.",
            s("url")
        );
    }
    println!("On the new machine, run:\n\n  {}\n", s("install_command"));
    println!("Or, where cmux is installed already:\n\n  {}\n", s("join_command"));
    println!("Revoke it: cmux host ticket revoke {}", s("id"));
}

fn print_list(v: &Value) {
    let tickets = v["tickets"].as_array().cloned().unwrap_or_default();
    let devices = v["devices"].as_array().cloned().unwrap_or_default();
    if tickets.is_empty() && devices.is_empty() {
        println!(
            "No tickets and no paired machines. Mint one: cmux host ticket new --role client (on a Mac with the cmux app: Settings > Devices > Pairing Tickets)"
        );
        return;
    }
    for t in &tickets {
        println!(
            "ticket {:<16} {:<9} {:<8} expires {}{}",
            t["id"].as_str().unwrap_or("-"),
            t["role"].as_str().unwrap_or("-"),
            t["state"].as_str().unwrap_or("-"),
            t["expires_at"].as_str().unwrap_or("-"),
            t["label"].as_str().map(|l| format!("  {l}")).unwrap_or_default(),
        );
    }
    for d in &devices {
        println!(
            "device {:<16} {:<16} {:<9} {}",
            d["id"].as_str().unwrap_or("-"),
            d["name"].as_str().unwrap_or("-"),
            d["role"].as_str().unwrap_or("-"),
            if d["revoked_at"].is_string() {
                "revoked".to_owned()
            } else {
                format!(
                    "{} open connection(s){}",
                    d["connections"].as_u64().unwrap_or(0),
                    if d["full_access"] == true { ", Full access on" } else { "" }
                )
            },
        );
    }
}

/// What `host join TICKET` prints, once, before it joins: never the ticket.
pub(crate) const ARGV_TICKET_WARNING: &str = "acpmux host join: a ticket on the command line is readable by other users of this machine (ps); pass it on stdin instead: printf '%s\\n' TICKET | cmux host join";

/// Decode and validate text already read by the shared host-join stdin reader.
pub(crate) fn join_ticket_text(text: &str) -> Result<Ticket> {
    let ticket = Ticket::decode(text).map_err(AppError::usage)?;
    if !crate::pairing::transport_ok(&ticket.url) {
        return Err(anyhow!(
            "refusing to send the ticket to {}: only wss://, or ws:// to a loopback host, carries it",
            ticket.url
        ));
    }
    if ticket.expires_ms <= crate::store::now_ms() {
        return Err(anyhow!("this ticket expired; mint a new one on the other machine"));
    }
    Ok(ticket)
}

/// A ticket from stdin: one line, one trailing newline (`\n` or `\r\n`)
/// trimmed, nothing after it. No error quotes the input.
#[cfg(test)]
pub(crate) fn read_ticket(input: impl std::io::Read) -> Result<zeroize::Zeroizing<String>> {
    crate::join_input::read_line(input)
}

/// What `host join` was asked.
pub(crate) struct JoinArgs {
    pub ticket: Ticket,
    pub name: Option<String>,
    pub peer_name: Option<String>,
    pub advertise: Option<String>,
}

/// `host join`: redeem the ticket at the minting machine, then pair in its
/// role: add it as this daemon's peer (client, read-only), or let it add this
/// machine (daemon, at `--advertise`).
pub(crate) async fn join(client: Arc<Client>, args: JoinArgs, json_out: bool) -> Result<()> {
    let ticket = args.ticket;
    let name = args.name.unwrap_or_else(crate::pairing::machine_name);
    let peer_name = args.peer_name.unwrap_or_else(|| ticket.minter.clone());
    crate::session_name::validate(&peer_name)
        .map_err(|e| AppError::usage(format!("--peer-name: {e}")))?;
    let mut params = json!({"name": name});
    // The credential a daemon-role join issued on this daemon, revoked again
    // when the redeem fails so no unused credential stays live.
    let mut issued_here = None;
    match ticket.role {
        Role::Daemon => {
            let url = args.advertise.ok_or_else(|| {
                AppError::usage("this is a daemon ticket: pass --advertise with the wss:// URL (or ws:// to a loopback host) the other machine reaches this daemon at")
            })?;
            if !crate::pairing::transport_ok(&url) {
                return Err(AppError::usage(
                    "--advertise must be wss://, or ws:// to a loopback host",
                )
                .into());
            }
            // The other machine drives this one: give it a client credential here.
            let issued = client
                .request(method::MUX_PAIR_ISSUE, json!({"name": peer_name, "role": "client"}))
                .await
                .map_err(|e| explain_person_required(e, DAEMON_JOIN_NEEDS_A_PERSON))?;
            params.set("advertiseUrl", json!(url));
            params.set("advertiseToken", issued["token"].clone());
            issued_here = issued["deviceId"].as_str().map(str::to_owned);
        }
        Role::Client | Role::ReadOnly | Role::Phone => {
            let peers = client.request("_acpmux/peers", json!({})).await?;
            let taken = peers["peers"].as_array().is_some_and(|ps| {
                ps.iter().any(|p| p["name"].as_str() == Some(peer_name.as_str()))
            });
            if taken {
                return Err(AppError::usage(format!(
                    "this machine already has a peer named {peer_name:?}; pass --peer-name"
                ))
                .into());
            }
        }
    }
    let reply = match tokio::time::timeout(REDEEM_TIMEOUT, redeem(&ticket, params)).await {
        Ok(Ok(reply)) => reply,
        failed => {
            let e = match failed {
                Ok(Err(e)) => e,
                _ => anyhow!(
                    "the other machine did not answer within 30 s ({}). If it paired anyway, run `cmux host ticket revoke {name}` there before joining again",
                    ticket.url
                ),
            };
            if let Some(id) = issued_here {
                let _ = client.request(method::MUX_PAIR_REVOKE, json!({"id": id})).await;
            }
            return Err(e);
        }
    };
    let role = reply["role"].as_str().and_then(Role::parse).unwrap_or(ticket.role);
    let mut out = json!({
        "joined": true,
        "role": role.as_str(),
        "device_id": reply["deviceId"],
        "name": reply["name"],
        "minter": reply["minter"],
        "url": ticket.url,
    });
    if role == Role::Daemon {
        out.set("peer", reply["peer"].clone());
    } else {
        let token = reply["token"]
            .as_str()
            .ok_or_else(|| anyhow!("the other machine sent no credential"))?;
        client
            .request(
                "_acpmux/peer_add",
                json!({"name": peer_name, "url": ticket.url, "token": token, "wait": true}),
            )
            .await
            .with_context(|| {
                format!(
                    "paired, but adding the peer here failed; revoke {} on the other machine and join again",
                    reply["deviceId"].as_str().unwrap_or("the device")
                )
            })?;
        out.set("peer", json!({"name": peer_name, "url": ticket.url}));
    }
    if json_out {
        print_json(&out);
    } else if role == Role::Daemon {
        println!("Joined as a daemon: {} now drives this machine's sessions.", ticket.minter);
    } else {
        println!(
            "Joined as {}: {}'s sessions show here as {peer_name}/<session> (acpmux ls).",
            role.as_str(),
            ticket.minter
        );
    }
    Ok(())
}

/// One `_acpmux/pair_redeem` over a WebSocket that carries the ticket in
/// its upgrade header; the minter answers and closes.
async fn redeem(ticket: &Ticket, params: Value) -> Result<Value> {
    let mut req = ticket.url.as_str().into_client_request().context("the ticket's URL")?;
    req.headers_mut().insert(
        crate::pairing::TICKET_HEADER,
        ticket.secret.parse().map_err(|_| anyhow!("the ticket's secret is damaged"))?,
    );
    // Bounded here: nothing else bounds the dial, and a ticket has no deadline of its own.
    let (mut ws, _) = tokio::time::timeout(
        std::time::Duration::from_secs(30),
        crate::happy_dial::connect_ws(req),
    )
    .await
    .map_err(|_| anyhow!("could not reach {}: no answer in 30 s", ticket.url))?
    .map_err(|e| anyhow!("could not reach {}: {e}", ticket.url))?;
    let request = Message::request(1, method::MUX_PAIR_REDEEM, params);
    ws.send(Frame::Text(request.to_value().to_string().into())).await?;
    while let Some(frame) = ws.next().await {
        let Frame::Text(text) = frame? else { continue };
        return match Message::parse(&text) {
            Ok(Message::Response { error: Some(e), .. }) => {
                Err(crate::client::DaemonError(e).into())
            }
            Ok(Message::Response { result, .. }) => Ok(result.unwrap_or(Value::Null)),
            _ => Err(anyhow!("the other machine answered something else")),
        };
    }
    Err(anyhow!(
        "the other machine closed the connection: the ticket is unknown, expired, revoked or used"
    ))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "pairing_tests.rs"]
mod tests;
