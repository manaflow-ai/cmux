//! The per-piece switch file of cmux's web updates (cmuxterm-hq
//! docs/design/ship-without-update.md, plans/cmux-next/web-ota.md).
//!
//! A web update is one signed tree with several independent pieces ([`PIECES`]): the agent
//! pane, the pages, Agent Activity, the viewers and the inspector. The switch file says, per
//! piece, what an app that follows the channel serves instead of the newest update, and which
//! whole updates it never serves:
//!
//! ```json
//! {"schema": 1, "purpose": "cmux-web-pieces", "channel": "every-merge", "serial": 7,
//!  "published_at": 1795340000,
//!  "pieces": {"agent-pane": {"serve": "last-good", "reason": "composer loses drafts, cmux#1"}},
//!  "refuse": ["<update key, 64 hex>"]}
//! ```
//!
//! It travels in cmux's signed envelope (`cmux-signed-envelope`, signed by
//! scripts/cmux-next/web-ota-pointer.py with the web update key) at
//! `cmux-next-web/ota/pieces-<channel>.json`. [`open`] reads it: a signature by a pinned key
//! ([`trusted_keys`]) before any field, then its `purpose`, its channel and its `serial`,
//! which never goes back, so a replayed old file cannot switch a piece back in. [`plan`]
//! turns it and the updates the app holds into what each piece serves. Nothing here does
//! I/O: the host fetches the file, keeps the serial and the log line ([`evaluate`] gives
//! both), and serves the folders.
//!
//! Only web code moves this way: a piece is HTML, JavaScript and CSS a web view loads. The
//! file names no URL and no native code, on any platform.

use serde::de::{self, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::{Map, Value};
use std::borrow::Cow;
use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::OnceLock;

/// The payload schema [`open`] reads.
pub const SCHEMA: u64 = 1;
/// The payload's `purpose`: no other signed cmux file carries it, so none opens as this one.
pub const PURPOSE: &str = "cmux-web-pieces";
/// A switch file is a few hundred bytes; a host reads no more than this.
pub const MAX_BYTES: usize = 64 * 1024;

/// Each piece and the folder (or file) it is inside an update, the repository layout of
/// `build-web-bundles.sh --out-root`: scripts/cmux-next/web-bundle-key.py `OUTPUTS`, in its
/// order (the test `pieces_are_the_web_bundle_outputs` reads the script).
pub const PIECES: &[(&str, &str)] = &[
    ("agent-pane", "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"),
    ("pages", "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"),
    (
        "agent-activity",
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
    ),
    ("webviews-app", "Resources/markdown-viewer/webviews-app"),
    ("inspector", "Native/OptChat/optchat-chief/inspector/index.html"),
];

/// The keys a switch file may be signed with: `(id, base64 raw ed25519 key)`. The same key as
/// Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json (the test
/// `keys_match_the_web_update_keys` keeps them equal). To rotate, add the next key to both,
/// ship it in a nightly, then switch the CI secret.
pub const KEYS: &[(&str, &str)] =
    &[("e5d7bbcacc70703d", "uroy2ajE6JWnMjkx3FNdn88SJN4DCMfLpqZjkwx45WY=")];

fn cached_trusted_keys() -> &'static [cmux_signed_envelope::Key] {
    static TRUSTED: OnceLock<Vec<cmux_signed_envelope::Key>> = OnceLock::new();
    TRUSTED.get_or_init(|| {
        use base64::Engine as _;
        KEYS.iter()
            .filter_map(|(id, b64)| {
                let raw = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
                let raw: [u8; 32] = raw.try_into().ok()?;
                Some(((*id).to_owned(), raw))
            })
            .collect()
    })
}

/// The trusted keys of [`KEYS`], decoded.
pub fn trusted_keys() -> Vec<cmux_signed_envelope::Key> {
    cached_trusted_keys().to_vec()
}

/// What a switched piece serves instead of the newest update.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Serve {
    /// The web the app shipped with.
    Bundled,
    /// The newest update the app still holds that is not refused; the bundle when none.
    LastGood,
}

/// One piece's switch.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct Switch {
    pub serve: Serve,
    /// Why, for the log and the status (an issue or PR).
    #[serde(default)]
    pub reason: String,
}

enum RawSwitch {
    Valid(Switch),
    Invalid,
}

struct MaybeServe(Option<Serve>);

impl<'de> Deserialize<'de> for MaybeServe {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ServeOrInvalid;

        impl<'de> Visitor<'de> for ServeOrInvalid {
            type Value = MaybeServe;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a serve value")
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                let parsed = match v {
                    "bundled" => Some(Serve::Bundled),
                    "last-good" => Some(Serve::LastGood),
                    _ => None,
                };
                Ok(MaybeServe(parsed))
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(MaybeServe(None))
            }

            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(MaybeServe(None))
            }

            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(MaybeServe(None))
            }

            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(MaybeServe(None))
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(MaybeServe(None))
            }

            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(MaybeServe(None))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(MaybeServe(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(MaybeServe(None))
            }
        }

        deserializer.deserialize_any(ServeOrInvalid)
    }
}

struct MaybeReason(Option<String>);

impl<'de> Deserialize<'de> for MaybeReason {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ReasonOrInvalid;

        impl<'de> Visitor<'de> for ReasonOrInvalid {
            type Value = MaybeReason;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a reason string")
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(MaybeReason(Some(v.to_owned())))
            }

            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(MaybeReason(Some(v)))
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(MaybeReason(None))
            }

            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(MaybeReason(None))
            }

            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(MaybeReason(None))
            }

            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(MaybeReason(None))
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(MaybeReason(None))
            }

            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(MaybeReason(None))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(MaybeReason(None))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(MaybeReason(None))
            }
        }

        deserializer.deserialize_any(ReasonOrInvalid)
    }
}

impl<'de> Deserialize<'de> for RawSwitch {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawSwitchVisitor;

        impl<'de> Visitor<'de> for RawSwitchVisitor {
            type Value = RawSwitch;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a switch object")
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(RawSwitch::Invalid)
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(RawSwitch::Invalid)
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut serve: Option<Option<Serve>> = None;
                let mut reason: Option<Option<String>> = None;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "serve" => {
                            serve = Some(map.next_value::<MaybeServe>()?.0);
                        }
                        "reason" => {
                            reason = Some(map.next_value::<MaybeReason>()?.0);
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let Some(Some(serve)) = serve else {
                    return Ok(RawSwitch::Invalid);
                };
                let reason = match reason {
                    None => String::new(),
                    Some(Some(text)) => text,
                    Some(None) => return Ok(RawSwitch::Invalid),
                };
                Ok(RawSwitch::Valid(Switch { serve, reason }))
            }
        }

        deserializer.deserialize_any(RawSwitchVisitor)
    }
}

#[derive(Deserialize)]
struct Payload {
    schema: u64,
    #[serde(default)]
    purpose: String,
    channel: String,
    serial: u64,
    #[serde(default)]
    published_at: u64,
    #[serde(default)]
    expires_at: Option<u64>,
    #[serde(default)]
    pieces: BTreeMap<String, RawSwitch>,
    #[serde(default)]
    refuse: Vec<String>,
}

/// A verified switch file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Switches {
    pub channel: String,
    /// Counts publishes; an app never takes a lower one than the last it took.
    pub serial: u64,
    pub published_at: u64,
    /// The switched pieces of [`PIECES`]; a piece not named serves the newest update.
    pub pieces: BTreeMap<String, Switch>,
    /// Updates (their keys) never served, whole.
    pub refuse: BTreeSet<String>,
    /// Names the file switched that this build does not know (a piece added later), or whose
    /// switch it cannot read. Such a piece serves the bundle: a switch this build cannot
    /// read is still a switch.
    pub unknown: Vec<String>,
}

/// Why a switch file was not taken. The app then keeps the switches it last took.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// Larger than [`MAX_BYTES`].
    TooLarge(usize),
    /// Not an envelope, or no signature by a pinned key.
    Unsigned(String),
    Malformed(String),
    /// A signed cmux file of another kind.
    WrongPurpose(String),
    WrongChannel(String),
    /// Older than the last file taken (a replay).
    Stale {
        serial: u64,
        floor: u64,
    },
    /// Past its optional `expires_at` bound.
    Expired(u64),
}

impl Refusal {
    /// A short stable code for the log.
    pub fn code(&self) -> &'static str {
        match self {
            Self::TooLarge(_) => "too_large",
            Self::Unsigned(_) => "unsigned",
            Self::Malformed(_) => "malformed",
            Self::WrongPurpose(_) => "wrong_purpose",
            Self::WrongChannel(_) => "wrong_channel",
            Self::Stale { .. } => "stale",
            Self::Expired(_) => "expired",
        }
    }
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooLarge(size) => write!(f, "the switch file is {size} bytes"),
            Self::Unsigned(why) | Self::Malformed(why) => f.write_str(why),
            Self::WrongPurpose(purpose) => write!(f, "the payload's purpose is {purpose:?}"),
            Self::WrongChannel(channel) => write!(f, "the payload is for channel {channel:?}"),
            Self::Stale { serial, floor } => {
                write!(f, "serial {serial} is older than the last one taken ({floor})")
            }
            Self::Expired(at) => write!(f, "the switch file expired at {at}"),
        }
    }
}

const LOWER_HEX: [bool; 256] = [
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, true, true, true, true, true,
    true, true, true, true, true, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, true, true, true, true, true, true, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false,
];

fn is_key(text: &str) -> bool {
    text.len() == 64
        && text.bytes().all(|b| LOWER_HEX.get(usize::from(b)).copied().unwrap_or(false))
}

/// The switches of the envelope `body` when a `keys` signature covers it, it is `channel`'s
/// switch file and its serial is at least `floor` (the serial of the last file taken; the
/// same file read again is taken again).
pub fn open(
    body: &[u8],
    keys: &[cmux_signed_envelope::Key],
    channel: &str,
    floor: u64,
) -> Result<Switches, Refusal> {
    open_at_with_ratchet(body, keys, channel, floor, 0, None)
}

/// [`open`] checking optional `expires_at` against `now` (unix seconds; 0 skips clock expiry).
pub fn open_at(
    body: &[u8],
    keys: &[cmux_signed_envelope::Key],
    channel: &str,
    floor: u64,
    now: u64,
) -> Result<Switches, Refusal> {
    open_at_with_ratchet(body, keys, channel, floor, now, None)
}

/// [`open_at`] with an isolated persistent post-quantum ratchet file at `ratchet_path`.
pub fn open_at_with_ratchet(
    body: &[u8],
    keys: &[cmux_signed_envelope::Key],
    channel: &str,
    floor: u64,
    now: u64,
    ratchet_path: Option<&Path>,
) -> Result<Switches, Refusal> {
    if body.len() > MAX_BYTES {
        return Err(Refusal::TooLarge(body.len()));
    }
    let payload =
        cmux_signed_envelope::open_with_partners_and_ratchet(body, keys, &[], ratchet_path)
            .map_err(Refusal::Unsigned)?;
    let payload: Payload = serde_json::from_slice(&payload)
        .map_err(|e| Refusal::Malformed(format!("the payload does not parse: {e}")))?;
    if payload.purpose != PURPOSE {
        return Err(Refusal::WrongPurpose(payload.purpose));
    }
    if payload.schema != SCHEMA {
        return Err(Refusal::Malformed(format!("unknown payload schema {}", payload.schema)));
    }
    if payload.channel != channel {
        return Err(Refusal::WrongChannel(payload.channel));
    }
    if let Some(expires_at) = payload.expires_at {
        if expires_at < payload.published_at {
            return Err(Refusal::Malformed(
                "the switch file expires before it was published".to_owned(),
            ));
        }
        if now > 0 && now >= expires_at {
            return Err(Refusal::Expired(expires_at));
        }
    }
    if payload.serial < floor {
        return Err(Refusal::Stale { serial: payload.serial, floor });
    }
    if let Some(bad) = payload.refuse.iter().find(|key| !is_key(key)) {
        return Err(Refusal::Malformed(format!("refuse names {bad:?}, not an update key")));
    }
    let mut pieces = BTreeMap::new();
    let mut unknown = Vec::new();
    for (name, raw_switch) in payload.pieces {
        match (piece_of(&name), raw_switch) {
            // A finer id (`pages/settings`) switches its whole piece in this build; of several
            // switches on one piece the bundle wins over the last good update.
            (Some(piece), RawSwitch::Valid(switch)) => match pieces.entry(piece.to_owned()) {
                Entry::Vacant(slot) => {
                    slot.insert(switch);
                }
                Entry::Occupied(mut slot) => {
                    if !matches!(slot.get().serve, Serve::Bundled)
                        && matches!(switch.serve, Serve::Bundled)
                    {
                        slot.insert(switch);
                    }
                }
            },
            // A switch this build cannot read, on a piece it knows: the whole piece.
            (Some(piece), RawSwitch::Invalid) => unknown.push(piece.to_owned()),
            (None, _) => unknown.push(name),
        }
    }
    unknown.sort();
    unknown.dedup();
    Ok(Switches {
        channel: payload.channel,
        serial: payload.serial,
        published_at: payload.published_at,
        pieces,
        refuse: payload.refuse.into_iter().collect(),
        unknown,
    })
}

/// The piece a switch name is about: the piece itself (`pages`) or a finer id under it
/// (`pages/settings`, `agent-pane/pr-49884`), which a build that cannot switch that finely
/// takes as the whole piece. None for a name of no piece this build knows.
fn matches_piece(name: &str, piece: &'static str) -> Option<&'static str> {
    name.strip_prefix(piece).filter(|rest| rest.is_empty() || rest.starts_with('/')).map(|_| piece)
}

#[must_use]
pub fn piece_of(name: &str) -> Option<&'static str> {
    match name.as_bytes().first().copied()? {
        b'a' => matches_piece(name, "agent-pane").or_else(|| matches_piece(name, "agent-activity")),
        b'p' => matches_piece(name, "pages"),
        b'w' => matches_piece(name, "webviews-app"),
        b'i' => matches_piece(name, "inspector"),
        _ => None,
    }
}

fn piece_index(name: &str) -> Option<usize> {
    match name.as_bytes().first().copied()? {
        b'a' => match name {
            "agent-pane" => Some(0),
            "agent-activity" => Some(2),
            _ => None,
        },
        b'p' if name == "pages" => Some(1),
        b'w' if name == "webviews-app" => Some(3),
        b'i' if name == "inspector" => Some(4),
        _ => None,
    }
}

fn known_unknown_mask(unknown: &[String]) -> u8 {
    if unknown.is_empty() {
        return 0;
    }
    let mut mask = 0u8;
    for entry in unknown {
        if let Some(idx) = piece_index(entry) {
            mask |= 1u8 << idx;
        }
    }
    mask
}

/// Where a piece is served from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Source {
    /// The app's own bundle.
    Bundled,
    /// The kept update with this key.
    Update(String),
}

impl Source {
    fn into_json(self) -> Value {
        match self {
            Self::Bundled => Value::Null,
            Self::Update(key) => Value::String(key),
        }
    }
}

/// What the app serves under a switch file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plan {
    /// Every piece of [`PIECES`], in its order.
    pub pieces: Vec<(&'static str, Source)>,
    /// Whether the active update is refused: the app rolls back and never takes it again.
    pub refused_active: bool,
}

impl Plan {
    /// The source of `piece`; the bundle for a name that is no piece.
    pub fn source(&self, piece: &str) -> &Source {
        self.pieces.iter().find(|(name, _)| *name == piece).map_or(&Source::Bundled, |(_, s)| s)
    }
}

/// What each piece serves: `active` is the key of the update the app would serve with no
/// switch file (none: its bundle), `kept` the keys of the older verified updates it still
/// holds, newest first.
///
/// - A piece with no switch serves `active`, unless `refuse` names it: then the newest kept
///   update that is not refused, else the bundle.
/// - `bundled` serves the bundle.
/// - `last-good` serves the newest kept update that is not refused (never `active`, the one
///   being switched out), else the bundle.
/// - A piece the file switched in a way this build cannot read serves the bundle.
pub fn plan(switches: Option<&Switches>, active: Option<&str>, kept: &[&str]) -> Plan {
    let refused = |key: &str| switches.is_some_and(|s| s.refuse.contains(key));
    let last_good = kept
        .iter()
        .find(|key| Some(**key) != active && !refused(key))
        .map(|key| Source::Update((*key).to_owned()));
    let refused_active = active.is_some_and(refused);
    let normal = match active {
        Some(key) if !refused_active => Source::Update(key.to_owned()),
        Some(_) => last_good.clone().unwrap_or(Source::Bundled),
        None => Source::Bundled,
    };
    let unknown_mask = switches.map_or(0, |s| known_unknown_mask(&s.unknown));
    let mut pieces = Vec::with_capacity(PIECES.len());
    for (idx, (name, _)) in PIECES.iter().enumerate() {
        let source = match switches {
            Some(_) if (unknown_mask & (1u8 << idx)) != 0 => Source::Bundled,
            Some(s) => match s.pieces.get(*name).map(|switch| switch.serve) {
                Some(Serve::Bundled) => Source::Bundled,
                Some(Serve::LastGood) => last_good.clone().unwrap_or(Source::Bundled),
                None => normal.clone(),
            },
            None => normal.clone(),
        };
        pieces.push((*name, source));
    }
    Plan { pieces, refused_active }
}

/// One read of a switch file as JSON in and JSON out, for a host on the other side of an
/// RPC or a C ABI (the Mac app asks its daemon; the iPhone app its Rust core).
///
/// `input`: `{"envelope": "<the file's text>" | null, "channel": "every-merge", "floor": 6,
/// "active": "<key>" | null, "kept": ["<key>", ...], "now": 1795340000,
/// "last": {the "switches" of the last reply} | absent}`. A null `envelope` (no file
/// published, or the read failed) and a refused file both plan with `last`, the switches the
/// host last took, so a blocked or forged read never switches a piece back in.
///
/// Reply: `{"taken": bool, "refusal": {"code", "message"} | null, "serial": n,
/// "switches": {...} | null, "pieces": {"agent-pane": {"output": "...", "update": "<key>" |
/// null, "serve": "live" | "bundled" | "last-good", "reason": "..."}}, "refused_active":
/// bool, "refuse": [...], "log": {one line for the host's log}}`. The host stores `serial`
/// as its next `floor` and `switches` as its next `last` only when `taken`.
pub fn evaluate(input: &Value) -> Value {
    evaluate_with(input, cached_trusted_keys())
}

/// [`evaluate`] against `keys` (the tests' own).
pub fn evaluate_with(input: &Value, keys: &[cmux_signed_envelope::Key]) -> Value {
    evaluate_with_ratchet(input, keys, None)
}

/// [`evaluate_with`] using an isolated persistent post-quantum ratchet at `ratchet_path`.
pub fn evaluate_with_ratchet(
    input: &Value,
    keys: &[cmux_signed_envelope::Key],
    ratchet_path: Option<&Path>,
) -> Value {
    let channel = input.get("channel").and_then(Value::as_str).unwrap_or_default();
    let floor = input.get("floor").and_then(Value::as_u64).unwrap_or(0);
    let active = input.get("active").and_then(Value::as_str);
    let kept: Vec<&str> = input
        .get("kept")
        .and_then(Value::as_array)
        .map(|keys| keys.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    let now = input.get("now").and_then(Value::as_u64).unwrap_or(0);
    let (taken, refusal) = match input.get("envelope").and_then(Value::as_str) {
        None => (None, None),
        Some(text) => {
            match open_at_with_ratchet(text.as_bytes(), keys, channel, floor, now, ratchet_path) {
                Ok(switches) => (Some(switches), None),
                Err(refusal) => (None, Some(refusal)),
            }
        }
    };
    let is_taken = taken.is_some();
    let switches = taken.or_else(|| {
        input.get("last").and_then(switches_from_json).filter(|s| s.channel == channel)
    });
    let plan = plan(switches.as_ref(), active, &kept);
    let unknown_mask = switches.as_ref().map_or(0, |s| known_unknown_mask(&s.unknown));
    let mut pieces = Map::with_capacity(PIECES.len());
    let mut switched_pairs: [Option<(&str, &str)>; 5] = [None; 5];
    let mut switched_len = 0usize;
    for (idx, ((name, output), (_, source))) in PIECES.iter().zip(plan.pieces).enumerate() {
        let switch = switches.as_ref().and_then(|s| s.pieces.get(*name));
        let unknown = (unknown_mask & (1u8 << idx)) != 0;
        let serve = match switch.map(|s| s.serve) {
            Some(Serve::Bundled) => "bundled",
            Some(Serve::LastGood) => "last-good",
            None if unknown => "bundled",
            None => "live",
        };
        if serve != "live"
            && let Some(slot) = switched_pairs.get_mut(switched_len)
        {
            *slot = Some((*name, serve));
            switched_len += 1;
        }
        let mut entry = Map::with_capacity(4);
        entry.insert("output".to_owned(), Value::String((*output).to_owned()));
        entry.insert("update".to_owned(), source.into_json());
        entry.insert("serve".to_owned(), Value::String(serve.to_owned()));
        entry.insert(
            "reason".to_owned(),
            Value::String(switch.map(|s| s.reason.as_str()).unwrap_or_default().to_owned()),
        );
        pieces.insert((*name).to_owned(), Value::Object(entry));
    }
    let serial = switches.as_ref().map_or(floor, |s| s.serial.max(floor));
    let refusal_json = refusal.as_ref().map_or(Value::Null, |r| {
        let mut map = Map::with_capacity(2);
        map.insert("code".to_owned(), Value::String(r.code().to_owned()));
        map.insert("message".to_owned(), Value::String(r.to_string()));
        Value::Object(map)
    });
    // Preserve BTreeMap key order (`pieces.iter()`) for `switched`.
    let mut switched_sorted = switched_pairs;
    if let Some(used) = switched_sorted.get_mut(..switched_len) {
        used.sort_unstable_by_key(|pair| pair.map(|(n, _)| n));
    }
    let mut switched = Vec::with_capacity(switched_len);
    for (name, serve) in switched_sorted.into_iter().take(switched_len).flatten() {
        let mut tag = String::with_capacity(name.len() + 1 + serve.len());
        tag.push_str(name);
        tag.push('=');
        tag.push_str(serve);
        switched.push(Value::String(tag));
    }
    let mut log = Map::with_capacity(9);
    log.insert("at".to_owned(), Value::from(now));
    log.insert("event".to_owned(), Value::String("web-pieces".to_owned()));
    log.insert("channel".to_owned(), Value::String(channel.to_owned()));
    log.insert(
        "verdict".to_owned(),
        Value::String(
            match (&refusal, is_taken) {
                (Some(refusal), _) => refusal.code(),
                (None, true) => "taken",
                (None, false) => "no_file",
            }
            .to_owned(),
        ),
    );
    log.insert("serial".to_owned(), Value::from(serial));
    log.insert("floor".to_owned(), Value::from(floor));
    log.insert("active".to_owned(), active.map_or(Value::Null, |a| Value::String(a.to_owned())));
    log.insert("switched".to_owned(), Value::Array(switched));
    log.insert("refused_active".to_owned(), Value::Bool(plan.refused_active));

    let refuse_values = switches
        .as_ref()
        .map_or_else(Vec::new, |s| s.refuse.iter().map(|k| Value::String(k.clone())).collect());
    let mut out = Map::with_capacity(8);
    out.insert("taken".to_owned(), Value::Bool(is_taken));
    out.insert("refusal".to_owned(), refusal_json);
    out.insert("serial".to_owned(), Value::from(serial));
    out.insert("switches".to_owned(), switches.as_ref().map_or(Value::Null, switches_json));
    out.insert("pieces".to_owned(), Value::Object(pieces));
    out.insert("refused_active".to_owned(), Value::Bool(plan.refused_active));
    out.insert("refuse".to_owned(), Value::Array(refuse_values));
    out.insert("log".to_owned(), Value::Object(log));
    Value::Object(out)
}

/// A verified file's switches as the JSON a host keeps between reads (`last`).
fn switches_json(switches: &Switches) -> Value {
    let mut pieces = Map::with_capacity(switches.pieces.len());
    for (name, switch) in &switches.pieces {
        let serve = match switch.serve {
            Serve::Bundled => "bundled",
            Serve::LastGood => "last-good",
        };
        let mut entry = Map::with_capacity(2);
        entry.insert("serve".to_owned(), Value::String(serve.to_owned()));
        entry.insert("reason".to_owned(), Value::String(switch.reason.clone()));
        pieces.insert(name.clone(), Value::Object(entry));
    }
    let mut out = Map::with_capacity(6);
    out.insert("channel".to_owned(), Value::String(switches.channel.clone()));
    out.insert("serial".to_owned(), Value::from(switches.serial));
    out.insert("published_at".to_owned(), Value::from(switches.published_at));
    out.insert("pieces".to_owned(), Value::Object(pieces));
    out.insert(
        "refuse".to_owned(),
        Value::Array(switches.refuse.iter().map(|k| Value::String(k.clone())).collect()),
    );
    out.insert(
        "unknown".to_owned(),
        Value::Array(switches.unknown.iter().map(|u| Value::String(u.clone())).collect()),
    );
    Value::Object(out)
}

fn switch_from_value(value: &Value) -> Option<Switch> {
    let obj = value.as_object()?;
    let serve = match obj.get("serve")?.as_str()? {
        "bundled" => Serve::Bundled,
        "last-good" => Serve::LastGood,
        _ => return None,
    };
    let reason = match obj.get("reason") {
        None => String::new(),
        Some(v) => v.as_str()?.to_owned(),
    };
    Some(Switch { serve, reason })
}

/// The switches a host kept ([`switches_json`]). The host's own file, read back: it was
/// verified when it was taken.
fn switches_from_json(value: &Value) -> Option<Switches> {
    let pieces = value
        .get("pieces")?
        .as_object()?
        .iter()
        .filter_map(|(name, switch)| Some((name.clone(), switch_from_value(switch)?)))
        .collect();
    let channel = value.get("channel")?.as_str()?.to_owned();
    let serial = value.get("serial")?.as_u64()?;
    let published_at = value.get("published_at").and_then(Value::as_u64).unwrap_or(0);
    let refuse = value
        .get("refuse")
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .filter_map(Value::as_str)
                .filter(|key| is_key(key))
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    let unknown = value
        .get("unknown")
        .and_then(Value::as_array)
        .map(|list| list.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default();
    Some(Switches { channel, serial, published_at, pieces, refuse, unknown })
}

#[cfg(test)]
mod tests;
