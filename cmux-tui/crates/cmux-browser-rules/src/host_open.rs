//! What the app does with a web address a program on another computer asks it to open (Remote
//! Spaces scenario S10): a terminal's `BROWSER` on an SSH host or a Cloud machine sends
//! `url-open`, and the app opens the page at once, holds it behind a click on the sender's tab,
//! or refuses it. Op `browser_rules_linkroute_host_open` (`link_routes.rs`).
//!
//! The request never names a computer: the app opens the page for the sender's computer, so a
//! loopback address loads from that computer through its forward. The app reports the facts it
//! alone can trust (the person's own last action in the sender's terminal on this Mac, how many
//! pages that terminal opened lately, whether a loopback page reaches the sender's computer); the sender
//! can say nothing about them. Nothing opens while the person does not attend the sender.
//!
//! - Not http or https, or no host: refused.
//! - A loopback name (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, a v4-mapped loopback, an
//!   IP address in a form other than the plain one, `0.0.0.0/8` and the unspecified `::`, which a
//!   dev server prints for itself) that cannot reach
//!   the sender's computer (no loopback forward, or remote localhost off): refused with `update`,
//!   because the page must never load this Mac's own loopback.
//! - A terminal that opened [`OPEN_LIMIT`] pages in the app's window: held.
//! - Any other http(s) address: opens only while the person attends the sender's terminal (their
//!   last key there, or the click that started it, no more than [`ATTENDED_SECONDS`] ago); else
//!   held. A loopback page is not trusted more: a background program on the host can serve one.

use serde::{Deserialize, Serialize};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

/// How long after the person's last action in the sender's terminal a page opens at once: a
/// sign-in (`gh auth login`: a few questions, then Enter) opens its page within seconds.
pub const ATTENDED_SECONDS: f64 = 60.0;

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
    /// A loopback page of the sender's tab reaches the sender's computer: its daemon forwards loopback
    /// (`loopback-forward-v1`), the tab is Chromium and the person did not turn remote localhost off.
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
    /// A loopback page cannot reach the sender's computer: "update that machine" (or the app's
    /// own reason, such as remote localhost turned off).
    Update,
    /// The person clicked a held page's Open.
    Clicked,
}

/// The wire answer of the op: what the app does, and why.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Decision {
    pub action: Action,
    pub reason: Reason,
}

// The states of one request. Each transition consumes its state, so a request that was not
// classified cannot be judged, only an accepted one names its address to open, and a refused one
// has no way back to acceptance. The wire (the op, the daemon's events) carries the plain
// `Decision` enum; these types are the rule's own path.

/// A request as the app received it; nothing about it is checked yet.
pub struct Requested<'a> {
    scheme: Option<&'a str>,
    host: Option<&'a str>,
}

/// An http(s) address with a host: the only state that can be judged.
pub struct Classified {
    loopback: bool,
}

/// Open it now, beside the sender's terminal, for the sender's computer.
pub struct Accepted(Reason);

/// It waits for the person's click on its notice.
pub struct Held(Reason);

/// Final: nothing opens it.
pub struct Refused(Reason);

/// What judging a classified request gave.
pub enum Judged {
    Accepted(Accepted),
    Held(Held),
    Refused(Refused),
}

/// The facts the app holds about the sender ([`Request`]'s last three fields).
#[derive(Debug, Clone, Copy)]
pub struct Facts {
    pub attended_seconds_ago: Option<f64>,
    pub recent_opens: u32,
    pub forward: bool,
}

impl<'a> Requested<'a> {
    pub fn new(request: &'a Request) -> Self {
        Self { scheme: request.scheme.as_deref(), host: request.host.as_deref() }
    }

    /// Only http and https with a host go on.
    pub fn classify(self) -> Result<Classified, Refused> {
        let web = self.scheme.is_some_and(|scheme| {
            scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https")
        });
        if !web {
            return Err(Refused(Reason::Scheme));
        }
        let Some(host) = self.host.filter(|host| !host.is_empty()) else {
            return Err(Refused(Reason::NoHost));
        };
        Ok(Classified { loopback: is_loopback_host(host) })
    }
}

impl Classified {
    /// The rule of the module docs, in its order.
    pub fn judge(self, facts: Facts) -> Judged {
        if self.loopback && !facts.forward {
            return Judged::Refused(Refused(Reason::Update));
        }
        if facts.recent_opens >= OPEN_LIMIT {
            return Judged::Held(Held(Reason::Rate));
        }
        let attended = facts.attended_seconds_ago.is_some_and(|seconds| {
            seconds.is_finite() && (0.0..=ATTENDED_SECONDS).contains(&seconds)
        });
        if attended {
            Judged::Accepted(Accepted(Reason::Attended))
        } else {
            Judged::Held(Held(Reason::Unattended))
        }
    }
}

impl Held {
    /// The person's click is the attendance the request lacked.
    pub fn click(self) -> Accepted {
        Accepted(Reason::Clicked)
    }
}

impl From<Judged> for Decision {
    fn from(judged: Judged) -> Self {
        match judged {
            Judged::Accepted(Accepted(reason)) => Decision { action: Action::Open, reason },
            Judged::Held(Held(reason)) => Decision { action: Action::Hold, reason },
            Judged::Refused(Refused(reason)) => Decision { action: Action::Refuse, reason },
        }
    }
}

/// The decision for `request` (module docs): classify, then judge.
pub fn decide(request: &Request) -> Decision {
    let facts = Facts {
        attended_seconds_ago: request.attended_seconds_ago,
        recent_opens: request.recent_opens,
        forward: request.forward,
    };
    match Requested::new(request).classify() {
        Ok(classified) => classified.judge(facts).into(),
        Err(refused) => Judged::Refused(refused).into(),
    }
}

/// A loopback or unspecified host, from its literal text only (no DNS: a name's owner controls
/// what it resolves to). `127.0.0.1.nip.io` is not one. A host that a browser reads as an IP
/// address in a form other than the plain one (`127.1`, `2130706433`, `0x7f.0.0.1`, a zone id in
/// `[::1%lo0]`) counts as one: the browser may load it from this Mac's loopback.
pub fn is_loopback_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    if host == "localhost" || host.ends_with(".localhost") {
        return true;
    }
    if let Some(bare) = host.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')) {
        return bare.parse::<Ipv6Addr>().map_or(true, is_loopback_v6);
    }
    match host.parse::<IpAddr>() {
        Ok(IpAddr::V4(v4)) => is_loopback_v4(v4),
        Ok(IpAddr::V6(v6)) => is_loopback_v6(v6),
        Err(_) => ends_in_a_number(&host),
    }
}

/// `127.0.0.0/8`, and `0.0.0.0/8`, which reaches this Mac's own loopback.
fn is_loopback_v4(v4: Ipv4Addr) -> bool {
    v4.is_loopback() || v4.octets()[0] == 0
}

fn is_loopback_v6(v6: Ipv6Addr) -> bool {
    v6.is_loopback()
        || v6 == Ipv6Addr::UNSPECIFIED
        || v6.to_ipv4_mapped().is_some_and(is_loopback_v4)
}

/// The URL Standard's "ends in a number": its last label is decimal digits or `0x` hex, so a
/// browser parses the host as an IPv4 address (or refuses it), never as a name.
fn ends_in_a_number(host: &str) -> bool {
    let last = host.rsplit('.').next().unwrap_or(host);
    if !last.is_empty() && last.bytes().all(|byte| byte.is_ascii_digit()) {
        return true;
    }
    last.strip_prefix("0x").is_some_and(|hex| hex.bytes().all(|byte| byte.is_ascii_hexdigit()))
}
