//! The consent records the share host rewrites (moved from acpmux's `cli::consent_grant`, the
//! parts a consent change here needs): the person's own setting of each surface, the effective
//! value from pinned grantors' signed grants, the grant log, and the authority's lock. Signed
//! grants are written elsewhere; this module only reads them. The record shapes are kept whole,
//! so some of their fields are only parsed here.
#![allow(dead_code, reason = "record shapes kept whole; this module reads only part of them")]

use crate::machine_consent::Authority;
use crate::machine_record::{ConsentState, GrantedBy, HeldLock};
use anyhow::Result;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::path::Path;

/// The grant log keeps this many lines that are not refusals or asks, newest last.
pub const MAX_LOG_LINES: usize = 200;

/// ... and, apart from those, this many refusal and ask lines, so a flood of refused grants
/// never evicts a grant or a revoke.
pub const MAX_NOISY_LOG_LINES: usize = 50;

pub const MALFORMED: &str = "grant.malformed";

/// The `machineId` and `nodeKey` of an account-wide grant.
pub const ANY: &str = "*";

const GRANTORS: &str = "grantors.json";

const LOG: &str = "grants.jsonl";

const POLICY: &str = "account-policy.json";

const MACHINE_GRANTS: &str = "machine-grants.json";

/// What a grant does to one surface.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
    On,
    Off,
    Keep,
    /// Drops this machine's per-machine record of the surface: the account policy decides again.
    /// In an account grant (both surfaces), the sign-in's default On: it applies as On only on a
    /// machine that keeps no account policy for the account yet, so an automatic sign-in never
    /// undoes an Off the person set from another Mac.
    Default,
}

impl Change {
    pub fn word(self) -> &'static str {
        match self {
            Change::On => "on",
            Change::Off => "off",
            Change::Keep => "keep",
            Change::Default => "default",
        }
    }

    fn parse(word: &str) -> Option<Self> {
        match word {
            "on" => Some(Change::On),
            "off" => Some(Change::Off),
            "keep" => Some(Change::Keep),
            "default" => Some(Change::Default),
            _ => None,
        }
    }

    /// On or Off; None for keep and default.
    fn value(self) -> Option<bool> {
        match self {
            Change::On => Some(true),
            Change::Off => Some(false),
            Change::Keep | Change::Default => None,
        }
    }

    /// What a kept account policy says for a surface: a default (the sign-in's) is On.
    fn policy_value(self) -> Option<bool> {
        match self {
            Change::Default => Some(true),
            change => change.value(),
        }
    }

    /// The word an account policy reports for a surface (`accountPolicy`): on or off.
    fn policy_word(self) -> &'static str {
        if self.policy_value() == Some(true) { "on" } else { "off" }
    }
}

/// A parsed grant (the contract's wire shape, camelCase JSON).
#[derive(Clone, Debug)]
pub struct Grant {
    pub grantor: String,
    pub account: String,
    pub machine_id: String,
    pub node_key: String,
    pub control: Change,
    pub screen: Change,
    pub issued_at: u64,
    pub expires_at: u64,
    /// Raw `r || s`, 64 bytes.
    pub signature: Vec<u8>,
    /// Not signed: the key an ask shows, when the grantor is not pinned.
    pub public_key: Option<Vec<u8>>,
    /// Not signed: the name an ask shows.
    pub name: String,
}

impl Grant {
    /// The sign-in's default account grant: both surfaces `default`, signed with no gesture. It
    /// ranks below every explicit account grant and every per-machine record.
    pub fn is_default(&self) -> bool {
        self.account_wide() && self.control == Change::Default
    }

    /// Whether this grant is for every machine of the account (`*`).
    pub fn account_wide(&self) -> bool {
        self.machine_id == ANY
    }

    /// The change for `surface` (`control` or `screen`).
    fn change(&self, surface: &str) -> Change {
        if surface == "control" { self.control } else { self.screen }
    }
}

/// Why a grant was refused: a reason code, a line for the person, and the four words of the key
/// an ask recorded ([`UNPINNED`] only).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
    pub reason: &'static str,
    pub error: String,
    pub words: Option<[&'static str; 4]>,
}

impl Refusal {
    fn new(reason: &'static str, error: impl Into<String>) -> Self {
        Self { reason, error: error.into(), words: None }
    }
}

/// `grantors.json`: the pinned keys and, per grantor, the last `issuedAt` accepted.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Grantors {
    #[serde(default)]
    pub grantors: Vec<Pin>,
    #[serde(default)]
    pub seq: BTreeMap<String, u64>,
}

/// One pinned grantor: its id, its 65-byte P-256 key as hex, its name, the account it was pinned
/// for and when (ms).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pin {
    pub id: String,
    #[serde(rename = "publicKey")]
    pub public_key: String,
    #[serde(default)]
    pub name: String,
    pub account: String,
    #[serde(rename = "pinnedAt")]
    pub pinned_at: u64,
}

impl Grantors {
    /// The pin of `id` for `account`; a pin for another account counts as none.
    pub fn pinned(&self, id: &str, account: &str) -> Option<&Pin> {
        self.grantors.iter().find(|pin| pin.id == id && pin.account == account)
    }
}

/// Parses a grant; anything off is [`MALFORMED`].
pub fn parse(value: &Value) -> Result<Grant, Refusal> {
    let bad = |what: &str| Refusal::new(MALFORMED, format!("the grant is malformed ({what})"));
    let text = |field: &'static str| -> Result<String, Refusal> {
        value
            .get(field)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty() && s.len() <= 128 && !s.chars().any(char::is_control))
            .map(str::to_owned)
            .ok_or_else(|| bad(field))
    };
    let number = |field: &'static str| value.get(field).and_then(Value::as_u64).ok_or(bad(field));
    let change = |field: &'static str| {
        value.get(field).and_then(Value::as_str).and_then(Change::parse).ok_or(bad(field))
    };
    if value.get("v").and_then(Value::as_u64) != Some(1) {
        return Err(bad("v"));
    }
    let grantor = text("grantor")?;
    if !valid_grantor(&grantor) {
        return Err(bad("grantor"));
    }
    let account = text("account")?;
    let machine_id = text("machineId")?;
    let node_key = text("nodeKey")?;
    // `*` for both, or a machine and its node key.
    let account_wide = machine_id == ANY;
    if account_wide != (node_key == ANY) || (!account_wide && !node_key_bytes(&node_key)) {
        return Err(bad("nodeKey"));
    }
    let (control, screen) = (change("control")?, change("screen")?);
    if control == Change::Keep && screen == Change::Keep {
        return Err(bad("control and screen are both keep"));
    }
    // The account policy is the newest account grant, whole, so it names both surfaces.
    let sets = |change: Change| matches!(change, Change::On | Change::Off);
    let default = control == Change::Default && screen == Change::Default;
    if account_wide && !(sets(control) && sets(screen)) && !default {
        return Err(bad("an account grant sets control and screen on or off, or both default"));
    }
    let (issued_at, expires_at) = (number("issuedAt")?, number("expiresAt")?);
    let signature = value
        .get("signature")
        .and_then(Value::as_str)
        .and_then(unhex)
        .filter(|s| s.len() == 64)
        .ok_or(bad("signature"))?;
    let public_key = match value.get("publicKey") {
        None | Some(Value::Null) => None,
        Some(key) => Some(
            key.as_str()
                .and_then(unhex)
                .filter(|k| k.len() == 65 && k.first() == Some(&4))
                .ok_or(bad("publicKey"))?,
        ),
    };
    let name = value
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .chars()
        .filter(|c| !c.is_control())
        .take(64)
        .collect();
    Ok(Grant {
        grantor,
        account,
        machine_id,
        node_key,
        control,
        screen,
        issued_at,
        expires_at,
        signature,
        public_key,
        name,
    })
}

/// One surface's signed setting: on or off, when it was issued, by which grantor for which
/// account, and when it was applied here (ms).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub on: bool,
    #[serde(rename = "issuedAt")]
    pub issued_at: u64,
    pub grantor: String,
    pub account: String,
    pub at: u64,
}

/// `machine-grants.json`: the per-machine grants' records, per surface.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct MachineGrants {
    #[serde(default)]
    control: Option<Record>,
    #[serde(default)]
    screen: Option<Record>,
}

/// The person's own setting of `surface` here. A file an older build wrote (no source) holds it
/// as the value itself: granted there was the person's own On. Its none is never set, not an
/// Off, so the person's own machines are still let in (`machine_record::joined_consent_allows`).
pub(crate) fn local_of(consent: &crate::machine_record::Consent, surface: &str) -> Option<bool> {
    let (local, source, state, by) = if surface == "control" {
        (
            consent.control_local,
            &consent.control_source,
            &consent.control,
            &consent.control_granted_by,
        )
    } else {
        (consent.screen_local, &consent.screen_source, &consent.screen, &consent.screen_granted_by)
    };
    if local.is_some() || source.is_some() {
        return local;
    }
    // A file an older build wrote is the person's own record: its granted is a local On; its
    // none is never set (joining is the consent for the person's own machines). No file at all
    // is no setting.
    if !consent.on_disk || by.is_some() {
        return None;
    }
    matches!(state, ConsentState::Granted).then_some(true)
}

/// The account policy kept here and when it was applied, parsed.
fn read_policy(root: &Path) -> Option<(Grant, u64)> {
    let kept: Value = read_json_opt(&root.join(POLICY))?;
    let at = kept.get("at").and_then(Value::as_u64).unwrap_or_default();
    parse(kept.get("grant")?).ok().map(|grant| (grant, at))
}

/// Writes the effective `control` and `screen` into `consent` from the person's own setting here
/// (`*Local`, which wins), else the newer of this machine's record and the account policy (a
/// record wins a tie), else none; with each one's source and, while a grant turns it on, who
/// granted it. With `account`, only grants for it count. The caller holds the lock.
pub(crate) fn recompute(
    root: &Path,
    consent: &mut crate::machine_record::Consent,
    account: Option<&str>,
) {
    // A record or policy counts only while its grantor is still pinned for its account: an unpin
    // takes back what that Mac granted.
    let grantors: Grantors = read_json(&root.join(GRANTORS));
    let counts = |grantor: &str, grant_account: &str| {
        account.is_none_or(|account| account == grant_account)
            && grantors.pinned(grantor, grant_account).is_some()
    };
    let records: MachineGrants = read_json(&root.join(MACHINE_GRANTS));
    let policy = read_policy(root).filter(|(grant, _)| counts(&grant.grantor, &grant.account));
    for surface in ["control", "screen"] {
        let local = if surface == "control" { consent.control_local } else { consent.screen_local };
        let record = if surface == "control" { &records.control } else { &records.screen };
        let record = record.clone().filter(|record| counts(&record.grantor, &record.account));
        let account_record = policy.as_ref().and_then(|(grant, at)| {
            grant.change(surface).policy_value().map(|on| Record {
                on,
                issued_at: grant.issued_at,
                grantor: grant.grantor.clone(),
                account: grant.account.clone(),
                at: *at,
            })
        });
        // A sign-in default ranks below every per-machine record, whatever their signing times.
        let default = policy.as_ref().is_some_and(|(grant, _)| grant.is_default());
        let signed = match (record, account_record) {
            (Some(record), Some(policy)) if !default && policy.issued_at > record.issued_at => {
                Some((policy, "account"))
            }
            (Some(record), _) => Some((record, "machine")),
            (None, Some(policy)) => Some((policy, "account")),
            (None, None) => None,
        };
        let (on, source, by) = match (local, signed) {
            (Some(on), _) => (on, "local", None),
            (None, Some((record, source))) => {
                let by = record.on.then(|| GrantedBy {
                    grantor: record.grantor.clone(),
                    account: record.account.clone(),
                    at: record.at,
                });
                (record.on, source, by)
            }
            (None, None) => (false, "none", None),
        };
        let state = if on { ConsentState::Granted } else { ConsentState::None };
        if surface == "control" {
            consent.control = state;
            consent.control_granted_by = by;
            consent.control_source = Some(source.to_owned());
        } else {
            consent.screen = state;
            consent.screen_granted_by = by;
            consent.screen_source = Some(source.to_owned());
        }
    }
}

/// Logs a local consent change (`machine_consent_set`), `by: "local"`: on, off, or cleared
/// (None, event `default`). The caller holds the lock.
pub(crate) fn log_local(authority: &Authority, surface: &str, local: Option<bool>) -> Result<()> {
    let what = match local {
        Some(true) => "grant",
        Some(false) => "revoke",
        None => "default",
    };
    let mut line = event(crate::fsutil::now_ms(), what, "local");
    put(&mut line, "surface", Some(surface));
    append_log(authority.root(), Value::Object(line))
}

fn append_log(root: &Path, line: Value) -> Result<()> {
    let path = root.join(LOG);
    let text = read_text(&path);
    let mut lines: Vec<String> =
        text.lines().filter(|line| !line.trim().is_empty()).map(str::to_owned).collect();
    lines.push(line.to_string());
    // Newest first, each kind up to its own cap: refusals and asks never evict the rest.
    let (mut noisy, mut other) = (0usize, 0usize);
    let mut kept: Vec<String> = Vec::new();
    for line in lines.into_iter().rev() {
        let event = serde_json::from_str::<Value>(&line)
            .ok()
            .and_then(|value| value.get("event").and_then(Value::as_str).map(str::to_owned));
        let (count, cap) = if matches!(event.as_deref(), Some("refused" | "ask")) {
            (&mut noisy, MAX_NOISY_LOG_LINES)
        } else {
            (&mut other, MAX_LOG_LINES)
        };
        if *count < cap {
            *count = count.saturating_add(1);
            kept.push(line);
        }
    }
    let mut out = String::new();
    for line in kept.into_iter().rev() {
        out.push_str(&line);
        out.push('\n');
    }
    crate::fsutil::write_atomic(&path, out.as_bytes())
}

fn event(at: u64, event: &str, by: &str) -> Map<String, Value> {
    let mut line = Map::new();
    line.insert("at".into(), json!(at));
    line.insert("event".into(), json!(event));
    line.insert("by".into(), json!(bounded(by)));
    line
}

fn put(line: &mut Map<String, Value>, key: &str, value: Option<&str>) {
    if let Some(value) = value {
        line.insert(key.into(), json!(bounded(value)));
    }
}

/// A text a log line or ask keeps: at most 128 characters, no control characters.
fn bounded(text: &str) -> String {
    text.chars().filter(|c| !c.is_control()).take(128).collect()
}

/// The authority's lock, waiting up to about half a second for another change to finish.
pub(crate) fn lock_waiting(authority: &Authority) -> Result<HeldLock> {
    for _ in 0..25 {
        if let Ok(lock) = authority.lock() {
            return Ok(lock);
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    authority.lock()
}

fn read_text(path: &Path) -> String {
    use std::io::Read;
    let mut text = String::new();
    let read = crate::fsutil::private_state_file(path)
        .is_ok_and(|mut file| file.read_to_string(&mut text).is_ok());
    if read { text } else { String::new() }
}

/// A file of the authority as `T`; missing or unreadable reads as none, which pins nothing.
fn read_json_opt<T: DeserializeOwned>(path: &Path) -> Option<T> {
    crate::fsutil::private_state_file(path)
        .ok()
        .and_then(|file| serde_json::from_reader(std::io::BufReader::new(file)).ok())
}

fn read_json<T: DeserializeOwned + Default>(path: &Path) -> T {
    read_json_opt(path).unwrap_or_default()
}

fn valid_grantor(id: &str) -> bool {
    id.strip_prefix("mac-").is_some_and(|rest| {
        rest.len() == 16 && rest.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

/// Standard base64 of 32 bytes, as the hub writes a `daemonId`.
fn node_key_bytes(text: &str) -> bool {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.decode(text).is_ok_and(|bytes| bytes.len() == 32)
}

/// Lowercase hex as bytes.
pub(crate) fn unhex(text: &str) -> Option<Vec<u8>> {
    let digit = |b: u8| match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        _ => None,
    };
    let bytes = text.as_bytes();
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    bytes
        .chunks_exact(2)
        .map(|pair| match pair {
            [high, low] => Some(digit(*high)?.wrapping_mul(16) | digit(*low)?),
            _ => None,
        })
        .collect()
}

