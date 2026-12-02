//! `cmux ssh HOST` over this machine's link: no sshd, no keys, nothing installed on HOST.
//!
//! When HOST names a machine this machine's `cmux link` pairs (its install id, what `cmux link
//! peer list` prints), the TUI attaches to that machine's cmux session over the link's owner
//! session ([`cmux_link::dial::Service::OwnerSession`]): the paired machine's link checks that
//! this machine's pairing is its owner (user and team), that its `server.json` `owner_session`
//! names its session socket, and that the socket answers as a cmux-tui daemon, then splices the
//! stream into that socket. `cmux ssh HOST` attaches the TUI to it as `cmux attach --socket`
//! attaches to a local one.
//!
//! The link goes first, only for a bare machine name with no other option (`user@`, `:port` and
//! every option are ssh's). A name the link does not pair (any other ssh host), or no link here,
//! goes to system ssh as before, saying nothing. A paired machine that refuses (not the owner,
//! no owner session, unreachable) prints its one-line reason, then goes to ssh, unless
//! `--carrier` asked for the link only. `--ssh` skips the link.
//!
//! Cost: one read of the local pairing file before the attach; no extra stream, since the
//! attach's stream is the probe.

use std::sync::Arc;
use std::time::Duration;

use anyhow::anyhow;
use cmux_link::dial::{DialError, Service};
use cmux_remote::provider::overlay::{OverlayDialError, dial_link};

use crate::localization::catalog;
use crate::session::RemoteSession;

/// Which way `cmux ssh` goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Way {
    /// The carrier when HOST is a listed machine, else system ssh.
    Auto,
    /// `--carrier`: the carrier or the refusal.
    CarrierOnly,
    /// `--ssh`: system ssh, as before the carrier.
    SshOnly,
}

/// `--carrier` and `--ssh` taken out of `cmux ssh`'s arguments, and the rest in order. A word
/// after `--ssh-arg` is that option's value, never one of these.
pub(super) fn split_way(args: &[String]) -> anyhow::Result<(Way, Vec<String>)> {
    let (mut carrier, mut ssh) = (false, false);
    let mut rest = Vec::with_capacity(args.len());
    let mut previous: Option<&str> = None;
    for argument in args {
        let is_value = previous == Some("--ssh-arg");
        previous = Some(argument.as_str());
        match argument.as_str() {
            "--carrier" if !is_value => carrier = true,
            "--ssh" if !is_value => ssh = true,
            _ => rest.push(argument.clone()),
        }
    }
    let way = match (carrier, ssh) {
        (true, true) => return Err(anyhow!(catalog().remote_client.ssh_carrier_and_ssh)),
        (true, false) => Way::CarrierOnly,
        (false, true) => Way::SshOnly,
        (false, false) => Way::Auto,
    };
    Ok((way, rest))
}

/// The machine name the carrier may reach: the destination alone, a bare host name (no `user@`,
/// no `:port`), with no other option.
pub(super) fn carrier_host(rest: &[String]) -> Option<&str> {
    match rest {
        [host] if is_machine_name(host) => Some(host),
        _ => None,
    }
}

fn is_machine_name(host: &str) -> bool {
    !host.is_empty()
        && !host.starts_with(['-', '.'])
        && host.chars().all(|c| c.is_ascii_alphanumeric() || "-._".contains(c))
}

/// Why the link did not take this `cmux ssh`: a `reason` code and what happened.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Refusal {
    pub reason: String,
    pub error: String,
}

impl Refusal {
    fn new(reason: &str, error: impl Into<String>) -> Self {
        Self { reason: reason.to_owned(), error: error.into() }
    }

    /// The link does not apply here (no link, or a name it does not pair): ssh takes it as it
    /// always did, with nothing printed.
    pub(super) fn is_quiet(&self) -> bool {
        matches!(self.reason.as_str(), "machine.unlisted" | "link.off")
    }
}

/// `cmux ssh`'s carrier step: the attached session and its label, or None for ssh to take it.
/// With `--carrier` a refusal is the error; otherwise a listed machine's refusal is one stderr
/// line before ssh runs.
pub(super) fn reach(
    rest: &[String],
    way: Way,
) -> anyhow::Result<Option<(Arc<RemoteSession>, String)>> {
    let messages = &catalog().remote_client;
    let Some(host) = carrier_host(rest) else {
        if way == Way::CarrierOnly {
            return Err(anyhow!(messages.ssh_carrier_needs_machine));
        }
        return Ok(None);
    };
    match open(host) {
        Ok(remote) => Ok(Some((remote, host.to_owned()))),
        Err(refusal) => {
            let line = messages.ssh_carrier_refused(host, &refusal.reason, &refusal.error);
            if way == Way::CarrierOnly {
                return Err(anyhow!(line));
            }
            if !refusal.is_quiet() {
                eprintln!("{line}; {}", messages.ssh_carrier_falls_back);
            }
            Ok(None)
        }
    }
}

/// Attach to `host`'s cmux-tui session over this machine's link (its owner session).
fn open(host: &str) -> Result<Arc<RemoteSession>, Refusal> {
    let record = crate::link::machines::find(host).ok_or_else(|| {
        Refusal::new(
            "machine.unlisted",
            format!("this machine's cmux link pairs no machine named {host}"),
        )
    })?;
    let socket = crate::link::machines::link_socket();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| Refusal::new("link.off", format!("could not start Tokio: {e}")))?;
    let dialed = runtime.block_on(async {
        tokio::time::timeout(
            DIAL_BUDGET,
            dial_link(&socket, &record.install, Service::OwnerSession),
        )
        .await
    });
    let stream = match dialed {
        Ok(Ok(stream)) => stream.stream,
        Ok(Err(error)) => return Err(refusal_of(host, &error)),
        Err(_) => {
            return Err(Refusal::new(
                "machine.unreachable",
                format!("the link did not reach {host} in {}s", DIAL_BUDGET.as_secs()),
            ));
        }
    };
    let stream = stream
        .into_std()
        .and_then(|stream| stream.set_nonblocking(false).map(|()| stream))
        .map_err(|e| Refusal::new("machine.unreachable", format!("{e}")))?;
    drop(runtime);
    RemoteSession::connect_stream(Box::new(stream)).map_err(|error| {
        // The far link closes a refused owner session without a word (it logs why there).
        Refusal::new(
            "owner_session.refused",
            format!(
                "{host} closed the session ({error:#}); on {host}, `owner_session` in its server.json \
                 must name its cmux session socket, and this machine's pairing must be its owner \
                 (the same user and team)"
            ),
        )
    })
}

/// How long the link may take to open the stream.
const DIAL_BUDGET: Duration = Duration::from_secs(15);

/// A failed link dial as the carrier's refusal.
fn refusal_of(host: &str, error: &OverlayDialError) -> Refusal {
    match error {
        OverlayDialError::LinkUnavailable(_) | OverlayDialError::Protocol => Refusal::new(
            "link.unavailable",
            format!(
                "this machine's cmux link is not running ({error}); `cmux link ensure` starts it"
            ),
        ),
        OverlayDialError::Refused { error: Some(DialError::UnknownHost), .. } => Refusal::new(
            "link.stale",
            format!(
                "the running cmux link does not pair {host} yet (`cmux link peer add` reloads it)"
            ),
        ),
        OverlayDialError::Refused { error: Some(DialError::NotAuthorized), .. } => {
            Refusal::new("owner_session.refused", format!("{error}"))
        }
        OverlayDialError::Refused { .. } => Refusal::new("machine.unreachable", format!("{error}")),
    }
}

#[cfg(test)]
#[path = "ssh_carrier_tests.rs"]
mod tests;
