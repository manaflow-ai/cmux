//! A route's bytes through this machine's `cmux link` to a paired machine's own loopback
//! cmux-tui remote daemon (`cmux remote exec|cp|connect --via-machine M`): no inbound port, no
//! ssh, no tailnet.
//!
//! Each dial opens one overlay stream to M's link naming [`Service::RemoteDaemon`] and the
//! route's port ([`RemoteDaemonRequest`]). M's link bridges it to the loopback address its
//! `owner_session.remote_daemon` names, only for M's owner (the user and team of this
//! machine's pairing record there), and answers one [`OwnerServiceAnswer`] line first. After
//! it the WebSocket upgrade and the cmux Noise handshake run above the stream as over TCP: the
//! route still names the daemon (`ws://127.0.0.1:PORT/...` on M), and only a device M's daemon
//! enrolled gets in.

use std::path::PathBuf;

use async_trait::async_trait;
use cmux_link::dial::{DialError, RemoteDaemonRequest, SERVICE_UNREACHABLE, Service, line};

use super::dial::{DialedStream, Dialer};
use super::overlay::{OverlayDialError, OwnerServiceError, dial_owner_service};
use crate::link::{LinkError, Refusal};

/// Dials a loopback route on paired machine `machine` (its install id) through the link whose
/// local socket is `link_socket`.
#[derive(Debug, Clone)]
pub struct LinkMachineDialer {
    link_socket: PathBuf,
    machine: String,
}

impl LinkMachineDialer {
    pub fn new(link_socket: PathBuf, machine: String) -> Self {
        Self { link_socket, machine }
    }
}

/// Whether `host` names this machine's loopback, the only place the far link bridges to.
fn loopback_host(host: &str) -> bool {
    let bare = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(host);
    bare.eq_ignore_ascii_case("localhost")
        || bare.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

fn refused(reason: &str, message: String) -> LinkError {
    LinkError::Refused(Refusal { reason: reason.to_owned(), message })
}

/// A failed owner service dial as a link error: a refusal no redial cures ends the dial; a
/// path that may come back (the far machine unreachable, its daemon restarting) is redialed.
pub(crate) fn link_error(machine: &str, error: OwnerServiceError) -> LinkError {
    match error {
        OwnerServiceError::Dial(OverlayDialError::LinkUnavailable(why)) => refused(
            "link.off",
            format!(
                "this machine's cmux link is not running ({why}); `cmux link ensure` starts it"
            ),
        ),
        OwnerServiceError::Dial(OverlayDialError::Refused {
            error: Some(DialError::UnknownHost),
            ..
        }) => refused(
            "machine.unknown",
            format!("this machine's running cmux link pairs no machine {machine}"),
        ),
        OwnerServiceError::Dial(OverlayDialError::Refused {
            error: Some(DialError::NotAuthorized | DialError::BadRequest),
            ..
        }) => refused(
            "service.unknown",
            "this machine's cmux link does not dial that service (an older link)".to_owned(),
        ),
        OwnerServiceError::Dial(error) => LinkError::Transport(error.to_string()),
        OwnerServiceError::Refused { reason, error } if reason == SERVICE_UNREACHABLE => {
            LinkError::Transport(format!("{error} ({reason})"))
        }
        OwnerServiceError::Refused { reason, error } => refused(&reason, error),
        closed @ OwnerServiceError::Closed => refused("service.unknown", closed.to_string()),
    }
}

#[async_trait]
impl Dialer for LinkMachineDialer {
    fn name(&self) -> &'static str {
        "link"
    }

    async fn dial(&self, host: &str, port: u16) -> Result<DialedStream, LinkError> {
        if !loopback_host(host) {
            // Not redialed: no redial makes this route reachable this way.
            return Err(LinkError::Protocol(format!(
                "a route through another machine names that machine's loopback daemon \
                 (ws://127.0.0.1:PORT), not {host}"
            )));
        }
        let request = line(&RemoteDaemonRequest { port });
        crate::phase_timing::mark("link-asked");
        let stream = dial_owner_service(
            &self.link_socket,
            &self.machine,
            Service::RemoteDaemon,
            Some(&request),
        )
        .await
        .map_err(|error| link_error(&self.machine, error))?;
        crate::phase_timing::mark("link-open");
        Ok(Box::new(stream))
    }
}
