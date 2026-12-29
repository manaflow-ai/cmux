//! `cmux.share-approval.v1`: the signed yes behind Share This Mac for a Mac
//! already the owner's, made on the device the owner is at.
//!
//! The format, its canonical bytes and the asker's half live here, so the two
//! Rust sides share one definition: the target Mac's acpmux reads and admits
//! it (`acpmux::share_approval::admit`), and the iPhone builds the one it signs
//! after the person's tap (cmux-mobile-link-ffi `share_approval`). The Mac
//! app's Swift twin is `CmuxRemoteShareApproval`; `share_approval_vectors.json`
//! (in acpmux) holds every side to one canonical string.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::fmt;

/// The approval format; the first line of [`ShareApproval::canonical`].
pub const VERSION: &str = "cmux.share-approval.v1";

/// The same signed yes for a different grant: "control for my other signed-in machines" on the
/// target Mac (acpmux's `signedInMachines` consent), given from the device the owner is at
/// instead of by a click at that Mac. It is the first line of the signed bytes, so a tap that
/// shares a screen is never a control grant, nor the other way round.
pub const CONTROL_VERSION: &str = "cmux.control-approval.v1";

/// The asker app's answer to one Allow click: what the person allowed, where
/// and when, signed by the asker's device key. Ids are the device hub's; the
/// names are for people (the audit and the dialog) and are not signed.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShareApproval {
    pub v: String,
    /// The Mac to share (its device hub id).
    pub target: String,
    #[serde(default)]
    pub target_name: String,
    /// The device the person clicked Allow on (its device hub id).
    pub asker: String,
    #[serde(default)]
    pub asker_name: String,
    /// The signed-in account (device hub user id) that clicked.
    pub confirmed_by: String,
    /// When the person clicked, Unix seconds. Read from a JSON number or a
    /// decimal string; written as a decimal string, as the apps send it, so no
    /// float rounding touches it.
    #[serde(deserialize_with = "unix_seconds", serialize_with = "decimal")]
    pub confirmed_at: u64,
    /// Random per click; the target admits each once.
    pub nonce: String,
    /// base64 raw r||s ECDSA P-256 SHA-256 signature of [`Self::canonical`].
    pub signature: String,
}

const DEC_PAIRS: &[u8; 200] = b"00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899";

#[inline]
fn format_u64_stack(mut value: u64, buf: &mut [u8; 20]) -> &str {
    let mut pos = buf.len();
    while value >= 100 {
        let pair = (value.checked_rem(100).unwrap_or(0) as usize).saturating_mul(2);
        value = value.checked_div(100).unwrap_or(0);
        pos = pos.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(pos..pos.saturating_add(2)), DEC_PAIRS.get(pair..pair.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    }
    if value >= 10 {
        let pair = (value as usize).saturating_mul(2);
        pos = pos.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(pos..pos.saturating_add(2)), DEC_PAIRS.get(pair..pair.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    } else {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(value as u8);
        }
    }
    buf.get(pos..).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("0")
}

fn unix_seconds<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<u64, D::Error> {
    struct UnixSecondsVisitor;

    impl serde::de::Visitor<'_> for UnixSecondsVisitor {
        type Value = u64;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("confirmed_at must be whole Unix seconds")
        }

        fn visit_u64<E: serde::de::Error>(self, value: u64) -> Result<Self::Value, E> {
            Ok(value)
        }

        fn visit_i64<E: serde::de::Error>(self, value: i64) -> Result<Self::Value, E> {
            u64::try_from(value).map_err(|_| E::custom("confirmed_at must be whole Unix seconds"))
        }

        fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<Self::Value, E> {
            value.parse::<u64>().map_err(|_| E::custom("confirmed_at must be whole Unix seconds"))
        }
    }

    deserializer.deserialize_any(UnixSecondsVisitor)
}

fn decimal<S: serde::Serializer>(secs: &u64, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.collect_str(secs)
}

/// One device in an approval: its device hub id and the name people see.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Device<'a> {
    pub id: &'a str,
    pub name: &'a str,
}

/// Why the asker cannot make an approval: a stable code and the person's words.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AskRefused {
    pub code: &'static str,
    pub message: String,
}

impl ShareApproval {
    /// The asker's unsigned approval for one tap: the person asked `asker`
    /// (this device) to share `target`, signed in as `account`, at
    /// `confirmed_at`, with a fresh `nonce`. Nothing is signed here: the
    /// device signs [`Self::canonical`] after the tap, and [`Self::signed`]
    /// takes its signature.
    pub fn asked(
        target: Device<'_>,
        asker: Device<'_>,
        account: &str,
        confirmed_at: u64,
        nonce: &str,
    ) -> Result<Self, AskRefused> {
        Self::asked_for(VERSION, target, asker, account, confirmed_at, nonce)
    }

    /// [`Self::asked`] for the grant `version` names: [`VERSION`] (share this Mac's screen) or
    /// [`CONTROL_VERSION`] (control for the person's other signed-in machines).
    pub fn asked_for(
        version: &str,
        target: Device<'_>,
        asker: Device<'_>,
        account: &str,
        confirmed_at: u64,
        nonce: &str,
    ) -> Result<Self, AskRefused> {
        let refuse = |code, message: &str| Err(AskRefused { code, message: message.into() });
        let (target_id, asker_id, account, nonce) =
            (target.id.trim(), asker.id.trim(), account.trim(), nonce.trim());
        if version != VERSION && version != CONTROL_VERSION {
            return refuse("share.bad_version", "unknown approval format");
        }
        if target_id.is_empty() {
            return refuse("share.no_target", "no Mac to share");
        }
        if asker_id.is_empty() {
            return refuse(
                "share.no_device",
                "this device is not registered with your devices yet; try again in a moment",
            );
        }
        if account.is_empty() {
            return refuse("share.signed_out", "sign in to share your Mac");
        }
        if target_id == asker_id {
            return refuse("share.self", "a device cannot ask itself to share");
        }
        if nonce.is_empty() {
            return refuse("share.no_nonce", "an approval needs a nonce");
        }
        // A field holding a line break would change what the canonical lines mean.
        if [target_id, asker_id, account, nonce].iter().any(|field| field.contains('\n')) {
            return refuse("share.bad_field", "an approval field holds a line break");
        }
        Ok(Self {
            v: version.into(),
            target: target_id.into(),
            target_name: target.name.trim().into(),
            asker: asker_id.into(),
            asker_name: asker.name.trim().into(),
            confirmed_by: account.into(),
            confirmed_at,
            nonce: nonce.into(),
            signature: String::new(),
        })
    }

    /// This approval with the device's signature of [`Self::canonical`].
    #[must_use]
    pub fn signed(self, signature: impl Into<String>) -> Self {
        Self { signature: signature.into(), ..self }
    }

    /// The signed bytes, one field per line. The app builds the same string
    /// (`CmuxRemoteShareApproval.canonical`); `share_approval_vectors.json`
    /// holds both sides to it.
    pub fn canonical(&self) -> String {
        let mut secs_buf = [0_u8; 20];
        let secs = format_u64_stack(self.confirmed_at, &mut secs_buf);
        // Fixed labels: "\ntarget=" (8) + "\nasker=" (7) + "\nconfirmed_by=" (14)
        // + "\nconfirmed_at=" (14) + "\nnonce=" (7) = 50 bytes.
        let cap = 50usize
            .saturating_add(self.v.len())
            .saturating_add(self.target.len())
            .saturating_add(self.asker.len())
            .saturating_add(self.confirmed_by.len())
            .saturating_add(secs.len())
            .saturating_add(self.nonce.len());
        let mut out = String::with_capacity(cap);
        out.push_str(&self.v);
        out.push_str("\ntarget=");
        out.push_str(&self.target);
        out.push_str("\nasker=");
        out.push_str(&self.asker);
        out.push_str("\nconfirmed_by=");
        out.push_str(&self.confirmed_by);
        out.push_str("\nconfirmed_at=");
        out.push_str(secs);
        out.push_str("\nnonce=");
        out.push_str(&self.nonce);
        out
    }

    /// The approval as it travels: the JSON object the target reads back.
    pub fn wire(&self) -> Value {
        let mut secs_buf = [0_u8; 20];
        let secs = format_u64_stack(self.confirmed_at, &mut secs_buf);
        let mut map = Map::with_capacity(9);
        map.insert("v".to_owned(), Value::String(self.v.clone()));
        map.insert("target".to_owned(), Value::String(self.target.clone()));
        map.insert("target_name".to_owned(), Value::String(self.target_name.clone()));
        map.insert("asker".to_owned(), Value::String(self.asker.clone()));
        map.insert("asker_name".to_owned(), Value::String(self.asker_name.clone()));
        map.insert("confirmed_by".to_owned(), Value::String(self.confirmed_by.clone()));
        map.insert("confirmed_at".to_owned(), Value::String(secs.to_owned()));
        map.insert("nonce".to_owned(), Value::String(self.nonce.clone()));
        map.insert("signature".to_owned(), Value::String(self.signature.clone()));
        Value::Object(map)
    }

    pub fn display_target(&self) -> &str {
        if self.target_name.is_empty() { &self.target } else { &self.target_name }
    }

    pub fn display_asker(&self) -> &str {
        if self.asker_name.is_empty() { &self.asker } else { &self.asker_name }
    }
}

#[cfg(test)]
mod tests;
