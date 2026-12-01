//! The `hosted_chief` area: the decisions `ServerReachPlan` and the Computer tab's wiring made in Swift.
//!
//! - the link's `show` and peer replies: which socket, which installs, which peers file, where the
//!   registration file lives and which files to watch (`ServerReachPlan.linkPeers` and its parsers);
//! - where the link setup file is (`defaultLinkSetupFile`);
//! - the `team.hosts.list` page (`parseHosts`);
//! - which hosts a plan routes, in order (`ServerReachPlan.make`'s selection);
//! - the Cloud machine a card's computer target names (`HomeChiefSettingsView.attachedMachine`).
//!
//! Swift keeps the transport, `ServerReach` construction and every file read.

use crate::ops::{self, OpError};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashSet};

/// This area's op names.
pub const OPS: &[&str] = &[
    "linkShow",
    "peerList",
    "peersFile",
    "linkPeers",
    "registrationFile",
    "defaultLinkSetupFile",
    "hostsPage",
    "planHosts",
    "attachedMachine",
];

/// The default state directory under a home folder.
const DEFAULT_STATE: &str = "/Library/Application Support/cmux-tui/sessions";

fn json_object(text: &str) -> Option<serde_json::Map<String, Value>> {
    match serde_json::from_str::<Value>(text).ok()? {
        Value::Object(map) => Some(map),
        _ => None,
    }
}

fn non_empty(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned)
}

/// `parseLinkShow`: the socket of a running link.
pub fn link_show(text: &str) -> Option<String> {
    let object = json_object(text)?;
    if object.get("running").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let socket = object.get("socket")?.as_str()?;
    socket.starts_with('/').then(|| socket.to_owned())
}

/// `parsePeerList`: the installs of the listed peers.
pub fn peer_list(text: &str) -> BTreeSet<String> {
    let Some(object) = json_object(text) else { return BTreeSet::new() };
    object
        .get("peers")
        .and_then(Value::as_array)
        .map(|peers| {
            peers
                .iter()
                .filter_map(|peer| peer.get("install").and_then(Value::as_str).map(str::to_owned))
                .collect()
        })
        .unwrap_or_default()
}

/// `parseLinkPeersFile`: the absolute path of the peers file.
pub fn peers_file(text: &str) -> Option<String> {
    let object = json_object(text)?;
    let file = object.get("peers_file")?.as_str()?;
    file.starts_with('/').then(|| file.to_owned())
}

/// The parent of a path as `URL.deletingLastPathComponent` has it: the path without its last segment.
fn parent(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rsplit_once('/') {
        Some(("", _)) | None => "/".to_owned(),
        Some((head, _)) => head.to_owned(),
    }
}

/// `LinkPeers.registrationFile`: `link.json` beside the peers file's state directory.
pub fn registration_file(peers_file: &str) -> String {
    let grand = parent(&parent(peers_file));
    format!("{}/link.json", grand.trim_end_matches('/'))
}

/// `defaultLinkSetupFile`.
pub fn default_link_setup_file(state_dir: Option<&str>, home: &str) -> String {
    let state = match state_dir.filter(|s| !s.is_empty()) {
        Some(dir) => dir.to_owned(),
        None => format!("{home}{DEFAULT_STATE}"),
    };
    format!("{}/link/config.json", state.trim_end_matches('/'))
}

/// `ServerReachPlan.linkPeers`: `None` when `show` is not a JSON object.
pub fn link_peers(show: &str, peers: Option<&str>) -> Option<Value> {
    let object = json_object(show)?;
    let install = non_empty(object.get("install"));
    let file = peers_file(show);
    let registration = file.as_deref().map(registration_file);
    let watched: Vec<&String> = file.iter().chain(registration.iter()).collect();
    Some(json!({
        "socket": link_show(show),
        "installs": peers.map(peer_list).unwrap_or_default(),
        "peersFile": file,
        "install": install,
        "registrationFile": registration,
        "watchedFiles": watched,
    }))
}

/// `parseHosts`: the paired hosts of a page and its cursor; `None` when the page has no `hosts` list.
pub fn hosts_page(value: &Value) -> Option<Value> {
    let rows = value.as_object()?.get("hosts")?.as_array()?;
    let hosts: Vec<Value> = rows
        .iter()
        .filter_map(|row| {
            let id = row.get("id")?.as_str()?;
            let name = row.get("name")?.as_str()?;
            Some(json!({
                "host": id,
                "name": name,
                "kind": row.get("kind").and_then(Value::as_str),
            }))
        })
        .collect();
    let next = value.get("next_cursor").and_then(Value::as_str);
    Some(json!({ "hosts": hosts, "next": next }))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
/// A Chief as the plan reads it.
pub struct ChiefPlace {
    /// Where its brain runs.
    pub brain_place: Option<Place>,
}

/// A brain's host and install.
#[derive(Deserialize, Default)]
pub struct Place {
    /// The paired host's id.
    pub host: String,
    /// The install on it.
    pub install: String,
}

#[derive(Deserialize, Default)]
#[serde(default)]
/// A paired host.
pub struct Host {
    /// Its id.
    pub host: String,
    /// `device` for a phone or tablet.
    pub kind: Option<String>,
}

/// `ServerReachPlan.make`'s selection: each placed Chief's host once, in Chief order, skipping hosts
/// that are not paired and devices. Swift routes each and names those it cannot.
pub fn plan_hosts(chiefs: &[ChiefPlace], hosts: &[Host]) -> Vec<(String, String)> {
    let mut seen = HashSet::new();
    let mut picked = Vec::new();
    for chief in chiefs {
        let Some(place) = &chief.brain_place else { continue };
        // The first listed host of an id wins, as `Dictionary(uniquingKeysWith:)` kept it.
        let Some(host) = hosts.iter().find(|h| h.host == place.host) else { continue };
        if host.kind.as_deref() == Some("device") || !seen.insert(place.host.clone()) {
            continue;
        }
        picked.push((place.host.clone(), place.install.clone()));
    }
    picked
}

/// `HomeChiefSettingsView.attachedMachine`: the machine id of a `machine:ID` target.
pub fn attached_machine(computer: Option<&str>) -> Option<String> {
    computer?.strip_prefix("machine:").map(str::to_owned)
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct Text {
    text: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct LinkPeersRequest {
    show: String,
    peers: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct PeersFile {
    peers_file: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct SetupRequest {
    state_dir: Option<String>,
    home: String,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct PageRequest {
    value: Value,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct PlanRequest {
    chiefs: Vec<ChiefPlace>,
    hosts: Vec<Host>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct ComputerRequest {
    computer: Option<String>,
}

pub(crate) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    let owned;
    let request = if request.is_null() {
        owned = json!({});
        &owned
    } else {
        request
    };
    Ok(match name {
        "linkShow" => json!({ "socket": link_show(&ops::parse::<Text>(request)?.text) }),
        "peerList" => json!({ "installs": peer_list(&ops::parse::<Text>(request)?.text) }),
        "peersFile" => json!({ "peersFile": peers_file(&ops::parse::<Text>(request)?.text) }),
        "linkPeers" => {
            let r: LinkPeersRequest = ops::parse(request)?;
            json!({ "peers": link_peers(&r.show, r.peers.as_deref()) })
        }
        "registrationFile" => {
            json!({ "file": registration_file(&ops::parse::<PeersFile>(request)?.peers_file) })
        }
        "defaultLinkSetupFile" => {
            let r: SetupRequest = ops::parse(request)?;
            json!({ "file": default_link_setup_file(r.state_dir.as_deref(), &r.home) })
        }
        "hostsPage" => {
            let r: PageRequest = ops::parse(request)?;
            json!({ "page": hosts_page(&r.value) })
        }
        "planHosts" => {
            let r: PlanRequest = ops::parse(request)?;
            let picked: Vec<Value> = plan_hosts(&r.chiefs, &r.hosts)
                .into_iter()
                .map(|(host, install)| json!({ "host": host, "install": install }))
                .collect();
            json!({ "hosts": picked })
        }
        "attachedMachine" => {
            let r: ComputerRequest = ops::parse(request)?;
            json!({ "machine": attached_machine(r.computer.as_deref()) })
        }
        _ => return Err(OpError::Unknown),
    })
}
