//! Durable Object placement (RFD 0127 cut 5, RFD 0049, RFD 0163 pick 6).
//!
//! A Durable Object is created near the first request that reaches it, and stays there. Two
//! objects sit on a dial's path:
//!
//! - The slot. Its first request could be a client's Connect, from wherever the dialer is, and
//!   Cloudflare ignores a location hint on an object that already exists, so a slot object named
//!   by the slot alone could sit far from its daemon for good, with every circuit and inline frame
//!   crossing it, many times the network's own round trip. So the slot's first object (its name
//!   alone) only records the slot's home ([`Home`], [`HOME_PATH`]): the region of the edge its
//!   daemon reached ([`hint`]). Every daemon and client socket of a
//!   homed slot goes to the object named for that region ([`slot_object_name`]), created there
//!   with the region as its hint, so it sits near the daemon whoever arrives first. A daemon whose
//!   edge flaps between two regions keeps the first ([`next_home`]); one that moved re-homes the
//!   slot once its old home has gone unconfirmed for [`HOME_STALE_MS`].
//! - A circuit the slot allocates when no Standby is free (`slot.rs` `allocate`). Its first request
//!   used to be whichever side's Join came first, usually the dialer's, and the object's wake was
//!   paid on that Join. The slot now sends it one internal request ([`PLACE_PATH`]) as soon as both
//!   sides have their tickets, so it is created near the slot (and so near the daemon) and is awake
//!   before either Join arrives. A Join that still comes first places it as before.
//!
//! With `CMUX_RELAY_VIEWER_CIRCUITS` set to "1" (off by default), a far viewer's circuit is placed
//! near the viewer instead: the router hands the slot each caller's region in [`REGION_HEADER`],
//! the slot signs the viewer's into both join tickets as the `region` claim and creates the circuit
//! with that hint, and the router uses the same hint on a Join that comes first.

/// The internal path the slot sends a new circuit to create it. The Worker never routes it (it
/// routes only `/v1/circuits/{id}` WebSocket upgrades), so only the slot can send it.
pub(crate) const PLACE_PATH: &str = "/internal/v1/place";

/// Set by the router on a slot request from the caller's `request.cf`; what the caller sent under
/// it is dropped.
pub(crate) const REGION_HEADER: &str = "x-cmux-region";

/// Internal, to a slot's first object: answer the slot's home, recording `?daemon=REGION` (the
/// region of a daemon socket's edge) as [`next_home`] decides. The Worker never routes it.
pub(crate) const HOME_PATH: &str = "/internal/v1/home";

/// Set by the router on a slot request: the home of the object serving it, which that object
/// signs into its Join tickets (`RelayTicketClaims::home`). What the caller sent is dropped.
pub(crate) const HOME_HEADER: &str = "x-cmux-home";

/// How often a daemon socket from the slot's home refreshes its confirmation.
pub(crate) const HOME_CONFIRM_MS: u64 = 60_000;

/// How long a home goes unconfirmed by its daemon before a daemon from another region moves it.
pub(crate) const HOME_STALE_MS: u64 = 60 * 60_000;

/// Where a slot lives: the region its daemon registered from, and when a daemon socket from
/// there last confirmed it.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct Home {
    pub region: String,
    pub confirmed_ms: u64,
}

/// The name of the slot object serving `slot` homed in `home`: the slot alone when it has no
/// home (a slot no daemon has reached through this relay yet, or a hint this relay does not hand
/// out), so a slot's first object keeps serving it until its daemon homes it.
pub(crate) fn slot_object_name(slot: &str, home: Option<&str>) -> String {
    match home.and_then(region) {
        Some(home) => format!("{slot}@{home}"),
        None => slot.to_owned(),
    }
}

/// The home a socket of the slot goes to, given the `stored` home and, for a daemon socket, the
/// region of its edge, and the home to store, if any. A client never moves the home. A daemon
/// homes an unhomed slot, refreshes its home's confirmation at most every [`HOME_CONFIRM_MS`],
/// and moves the home only once it has gone unconfirmed for [`HOME_STALE_MS`]; until then it
/// joins the slot where it is, so one daemon never splits its slot between two objects.
pub(crate) fn next_home(
    stored: Option<&Home>,
    daemon: Option<&str>,
    now_ms: u64,
) -> (Option<&'static str>, Option<Home>) {
    let current = stored.and_then(|home| region(&home.region));
    let Some(daemon) = daemon.and_then(region) else {
        return (current, None);
    };
    let fresh = |home: &Home, within: u64| now_ms.saturating_sub(home.confirmed_ms) < within;
    let record = || Some(Home { region: daemon.to_owned(), confirmed_ms: now_ms });
    match (stored, current) {
        (Some(home), Some(current)) if current == daemon => {
            (Some(daemon), if fresh(home, HOME_CONFIRM_MS) { None } else { record() })
        }
        (Some(home), Some(current)) if fresh(home, HOME_STALE_MS) => (Some(current), None),
        _ => (Some(daemon), record()),
    }
}

/// Cloudflare's Durable Object location hints.
const REGIONS: [&str; 9] = ["wnam", "enam", "sam", "weur", "eeur", "apac", "oc", "afr", "me"];

/// Middle East countries, which Cloudflare places under `me` rather than Asia or Africa.
const MIDDLE_EAST: &[&str] = &[
    "AE", "BH", "EG", "IL", "IQ", "IR", "JO", "KW", "LB", "OM", "PS", "QA", "SA", "SY", "TR", "YE",
];

/// Whether `region` is one of the hints this relay hands out. Anything else in a ticket or a
/// socket tag is ignored.
pub(crate) fn is_region(region: &str) -> bool {
    REGIONS.contains(&region)
}

/// `region` as one of this relay's hints, `None` when it is not one.
pub(crate) fn region(region: &str) -> Option<&'static str> {
    REGIONS.iter().copied().find(|known| *known == region)
}

/// The Durable Object location hint for a request from `continent` (Cloudflare's two-letter
/// code), `country` (ISO 3166-1 alpha-2) and `longitude`; `None` when none fits (Antarctica, a
/// missing continent), which leaves the placement to Cloudflare.
pub(crate) fn hint(
    continent: Option<&str>,
    country: Option<&str>,
    longitude: Option<f32>,
) -> Option<&'static str> {
    if country.is_some_and(|country| MIDDLE_EAST.contains(&country)) {
        return Some("me");
    }
    let longitude = longitude.filter(|lon| lon.is_finite());
    match continent? {
        // West of the Rockies' line is western North America.
        "NA" => Some(if longitude.is_some_and(|lon| lon < -100.0) { "wnam" } else { "enam" }),
        "SA" => Some("sam"),
        // East of Vienna's meridian is eastern Europe.
        "EU" => Some(if longitude.is_some_and(|lon| lon >= 16.0) { "eeur" } else { "weur" }),
        "AS" => Some("apac"),
        "OC" => Some("oc"),
        "AF" => Some("afr"),
        _ => None,
    }
}

/// What a slot object's answer to [`HOME_PATH`] says of the slot's home: `Some(home)` when it
/// said (`Some(None)`: no home recorded yet), `None` when it could not say, and the router asks
/// the caller to retry. A deploy rolls out gradually, so for minutes some slot objects still run
/// the build from before homes, which answers every plain request 426 (upgrade required): such
/// an object has never recorded a home, so the slot stays on the object it always had (the
/// placement from before homes) instead of every Register and Connect to it being turned away
/// until the rollout ends.
pub(crate) fn home_from_lookup(status: u16, body: &str) -> Option<Option<&'static str>> {
    match status {
        200 => Some(region(body.trim())),
        426 => Some(None),
        _ => None,
    }
}

/// [`hint`] for the edge `request` reached; `None` off Cloudflare (no `cf`).
pub(crate) fn hint_of(request: &worker::Request) -> Option<&'static str> {
    let cf = request.cf()?;
    let longitude = cf.coordinates().map(|(_, lon)| lon);
    hint(cf.continent().as_deref(), cf.country().as_deref(), longitude)
}

#[cfg(test)]
#[path = "placement_tests.rs"]
mod tests;
