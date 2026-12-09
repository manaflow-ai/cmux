//! What the app does with a web address a program on another computer asks it to open (Remote
//! Spaces scenario S10): a terminal's `BROWSER` on an SSH host or a Cloud machine sends
//! `url-open`, and the app opens the page at once, holds it behind a click on the sender's tab,
//! or refuses it. Op `browser_rules_linkroute_host_open` (`link_routes.rs`).
//!
//! The request never names a computer: the app opens the page for the sender's computer, so a
//! loopback address loads from that computer through its forward. The app reports the facts it
//! alone can trust (the person's own last action in the sender's terminal on this Mac, how many
//! pages that terminal opened lately, whether the sender's daemon forwards loopback); the sender
//! can say nothing about them. Nothing opens while the person does not attend the sender.
//!
//! - Not http or https, or no host: refused.
//! - A loopback name (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, a v4-mapped loopback, and
//!   the unspecified `0.0.0.0` and `::`, which a dev server prints for itself) from a sender whose
//!   daemon has no loopback forward: refused with `update`, because the page must never load
//!   this Mac's own loopback.
//! - A terminal that opened [`OPEN_LIMIT`] pages in the app's window: held.
//! - Any other http(s) address: opens only while the person attends the sender's terminal (their
//!   last key there, or the click that started it, no more than [`ATTENDED_SECONDS`] ago); else
//!   held. A loopback page is not trusted more: a background program on the host can serve one.

use serde::{Deserialize, Serialize};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

/// How long after the person's last action in the sender's terminal a page opens at once: a
/// sign-in (`gh auth login`: a few questions, then Enter) opens its page within seconds.
pub const ATTENDED_SECONDS: f64 = 120.0;

/// Pages one terminal may open at once in the app's window (60 s); later ones wait for a click.
pub const OPEN_LIMIT: u32 = 3;

/// The facts the app reports.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Request {
    /// The address's scheme and host, as the app parsed them.
    pub scheme: Option<String>,
    pub host: Option<String>,
    /// Seconds since the person's last key in the sender's terminal on this Mac, or since the
    /// click that started it (Sign In); none: never.
    pub attended_seconds_ago: Option<f64>,
    /// Pages the sender's terminal opened at once in the app's window.
    pub recent_opens: u32,
    /// The sender's daemon forwards loopback (`loopback-forward-v1`).
    pub forward: bool,
}

/// What the app does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    /// Open now, beside the sender's terminal, for the sender's computer.
    Open,
    /// Show it on the sender's tab; it opens on the person's click.
    Hold,
    /// Never open it.
    Refuse,
}

/// Why, for the app's mark and log.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Reason {
    Scheme,
    NoHost,
    Attended,
    Unattended,
    Rate,
    /// The sender's daemon cannot forward loopback: "update that machine".
    Update,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Decision {
    pub action: Action,
    pub reason: Reason,
}

/// The decision for `request` (module docs).
pub fn decide(request: &Request) -> Decision {
    let decision = |action, reason| Decision { action, reason };
    let scheme = request.scheme.as_deref().map(str::to_ascii_lowercase);
    if !matches!(scheme.as_deref(), Some("http" | "https")) {
        return decision(Action::Refuse, Reason::Scheme);
    }
    let Some(host) = request.host.as_deref().filter(|host| !host.is_empty()) else {
        return decision(Action::Refuse, Reason::NoHost);
    };
    if is_loopback_host(host) && !request.forward {
        return decision(Action::Refuse, Reason::Update);
    }
    if request.recent_opens >= OPEN_LIMIT {
        return decision(Action::Hold, Reason::Rate);
    }
    let attended = request
        .attended_seconds_ago
        .is_some_and(|seconds| seconds.is_finite() && (0.0..=ATTENDED_SECONDS).contains(&seconds));
    if attended {
        decision(Action::Open, Reason::Attended)
    } else {
        decision(Action::Hold, Reason::Unattended)
    }
}

/// A loopback or unspecified host, from its literal text only (no DNS: a name's owner controls
/// what it resolves to). `127.0.0.1.nip.io` is not one.
pub fn is_loopback_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    if host == "localhost" || host.ends_with(".localhost") {
        return true;
    }
    let bare = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(&host);
    match bare.parse::<IpAddr>() {
        Ok(IpAddr::V4(v4)) => v4.is_loopback() || v4 == Ipv4Addr::UNSPECIFIED,
        Ok(IpAddr::V6(v6)) => {
            v6.is_loopback()
                || v6 == Ipv6Addr::UNSPECIFIED
                || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
        Err(_) => false,
    }
}
