//! The phone's approve proof (`FeedApproveProofCheck`, `FeedApproveShownText`,
//! `FeedApproveProofMessage`), presence keys and install token claims.

use crate::json::{
    ByteSink, Sha256Sink, hex_encode_lower, is_true, obj_at, str_at, write_i64, write_u64,
};
use base64::Engine;
use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
use p256::ecdsa::signature::Verifier;
use p256::ecdsa::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

/// A proof older than this is refused (10 minutes).
pub const MAX_AGE_MS: f64 = 300_000.0;

/// Clock skew ahead of this Mac allowed on a proof (1 minute).
pub const MAX_SKEW_MS: f64 = 60_000.0;

/// One presence key (`FeedPresenceKey`), as `user.presence_key.list` returns it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Key {
    pub platform: String,
    /// Uncompressed P-256 public key (`04 ‖ x ‖ y`), lowercase hex.
    pub public_key: String,
    pub attested: bool,
    /// Epoch ms when the key becomes usable after enrollment.
    pub usable_from: Option<f64>,
    pub revoked: bool,
    pub install_active: bool,
}

/// Who this Mac is signed in as, from its install token.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Context {
    pub environment: String,
    pub user: String,
    pub mac_install: String,
}

/// Why a proof does not hold.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Failure {
    NoProof,
    OtherInstall,
    NoKey,
    NotPhone,
    NotAttested,
    Revoked,
    CoolingDown,
    Stale,
    BadKey,
    BadSignature,
}

/// An approve answer: allow or deny, its scope, and the phone's proof.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Decision {
    pub outcome: Outcome,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<Scope>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub proof: Option<Proof>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Allow,
    Deny,
}

impl Outcome {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Allow => "allow",
            Self::Deny => "deny",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Scope {
    Once,
    Session,
    Always,
}

impl Scope {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Once => "once",
            Self::Session => "session",
            Self::Always => "always",
        }
    }

    fn parse(text: &str) -> Option<Self> {
        match text {
            "once" => Some(Self::Once),
            "session" => Some(Self::Session),
            "always" => Some(Self::Always),
            _ => None,
        }
    }
}

/// The signing install, when it signed (ms) and the base64url raw `r‖s` signature.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Proof {
    pub install: String,
    #[serde(rename = "ts")]
    pub timestamp_ms: i64,
    #[serde(rename = "sig")]
    pub signature: String,
}

/// A closed approve item's decision (`FeedDaemonItem.approveDecision`): `None` unless the item is
/// an approve with an answer value. An unknown decision is a deny.
pub fn approve_decision(item: &Value) -> Option<Decision> {
    if str_at(item, "kind") != Some("approve") {
        return None;
    }
    let value = item.get("answer")?.get("value")?;
    if !value.is_object() {
        return None;
    }
    let proof = value.get("proof").and_then(|proof| {
        Some(Proof {
            install: str_at(proof, "install")?.to_owned(),
            timestamp_ms: proof.get("ts")?.as_i64()?,
            signature: str_at(proof, "sig")?.to_owned(),
        })
    });
    Some(Decision {
        outcome: if str_at(value, "decision") == Some("allow") {
            Outcome::Allow
        } else {
            Outcome::Deny
        },
        scope: str_at(value, "scope").and_then(Scope::parse),
        reason: str_at(value, "reason").map(str::to_owned),
        proof,
    })
}

const LENIENT: GeneralPurpose = GeneralPurpose::new(
    &base64::alphabet::STANDARD,
    GeneralPurposeConfig::new().with_decode_allow_trailing_bits(true),
);

const LENIENT_URL: GeneralPurpose = GeneralPurpose::new(
    &base64::alphabet::URL_SAFE,
    GeneralPurposeConfig::new()
        .with_decode_padding_mode(DecodePaddingMode::Indifferent)
        .with_decode_allow_trailing_bits(true),
);

#[inline]
fn is_unpadded_b64url(bytes: &[u8]) -> bool {
    bytes.iter().all(|&b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Decodes base64url directly into `out`, returning the decoded length.
fn base64_url_into(text: &str, out: &mut [u8]) -> Option<usize> {
    let bytes = text.as_bytes();
    if is_unpadded_b64url(bytes) {
        return LENIENT_URL.decode_slice(bytes, out).ok();
    }
    if !bytes.is_ascii() {
        return None;
    }
    let pad = (4 - bytes.len() % 4) % 4;
    let total = bytes.len() + pad;
    if total <= 256 {
        let mut norm = [b'='; 256];
        for (dst, &src) in norm.iter_mut().zip(bytes.iter()) {
            *dst = match src {
                b'-' => b'+',
                b'_' => b'/',
                other => other,
            };
        }
        return LENIENT.decode_slice(norm.get(..total)?, out).ok();
    }
    let mut norm = Vec::with_capacity(total);
    for &src in bytes {
        norm.push(match src {
            b'-' => b'+',
            b'_' => b'/',
            other => other,
        });
    }
    norm.resize(total, b'=');
    LENIENT.decode_slice(&norm, out).ok()
}

/// Base64url (unpadded or padded) decoded as Foundation's `Data(base64Encoded:)` would after the
/// alphabet swap and padding.
pub fn base64_url(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if is_unpadded_b64url(bytes) {
        return LENIENT_URL.decode(bytes).ok();
    }
    if !bytes.is_ascii() {
        return None;
    }
    let pad = (4 - bytes.len() % 4) % 4;
    let total = bytes.len() + pad;
    if total <= 256 {
        let mut norm = [b'='; 256];
        for (dst, &src) in norm.iter_mut().zip(bytes.iter()) {
            *dst = match src {
                b'-' => b'+',
                b'_' => b'/',
                other => other,
            };
        }
        return LENIENT.decode(norm.get(..total)?).ok();
    }
    let mut norm = Vec::with_capacity(total);
    for &src in bytes {
        norm.push(match src {
            b'-' => b'+',
            b'_' => b'/',
            other => other,
        });
    }
    norm.resize(total, b'=');
    LENIENT.decode(&norm).ok()
}

/// The presence keys of `user.presence_key.list`'s value, by install. An entry without a 32-byte
/// `x` and `y` or a numeric `usable_from` is left out; a missing `revoked_at` counts as revoked.
pub fn keys(value: &Value) -> BTreeMap<String, Key> {
    let mut out = BTreeMap::new();
    let mut public_key = [0u8; 65];
    if let Some(first) = public_key.first_mut() {
        *first = 0x04;
    }
    let mut coord_buf = [0u8; 48];
    for entry in value.get("keys").and_then(Value::as_array).into_iter().flatten() {
        let Some(install) = str_at(entry, "install") else { continue };
        let Some(jwk) = entry.get("jwk").filter(|jwk| jwk.is_object()) else { continue };
        let Some(x_str) = str_at(jwk, "x") else { continue };
        if base64_url_into(x_str, &mut coord_buf) != Some(32) {
            continue;
        }
        if let (Some(dst), Some(src)) = (public_key.get_mut(1..33), coord_buf.get(..32)) {
            dst.copy_from_slice(src);
        }
        let Some(y_str) = str_at(jwk, "y") else { continue };
        if base64_url_into(y_str, &mut coord_buf) != Some(32) {
            continue;
        }
        if let (Some(dst), Some(src)) = (public_key.get_mut(33..65), coord_buf.get(..32)) {
            dst.copy_from_slice(src);
        }
        let Some(usable_from) = entry.get("usable_from").and_then(Value::as_f64) else { continue };
        out.insert(
            install.to_owned(),
            Key {
                platform: str_at(entry, "platform").unwrap_or_default().to_owned(),
                public_key: hex_encode_lower(&public_key),
                attested: is_true(entry, "attested"),
                usable_from: Some(usable_from),
                revoked: entry.get("revoked_at") != Some(&Value::Null),
                install_active: is_true(entry, "install_active"),
            },
        );
    }
    out
}

struct JwtClaims {
    iss: Option<String>,
    sub: Option<String>,
    inst: Option<String>,
}

/// Zero-DOM JWT payload visitor: validates that the payload is a JSON object, extracts only
/// string `"iss"`, `"sub"`, and `"inst"` claims (matching `str_at`), and skips all other fields.
fn parse_jwt_claims(bytes: &[u8]) -> Option<JwtClaims> {
    use serde::de::{self, DeserializeSeed, Deserializer, IgnoredAny, MapAccess, Visitor};
    use std::borrow::Cow;
    use std::fmt;

    struct OptStrSeed;
    impl<'de> DeserializeSeed<'de> for OptStrSeed {
        type Value = Option<String>;
        fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
            d.deserialize_any(self)
        }
    }
    impl<'de> Visitor<'de> for OptStrSeed {
        type Value = Option<String>;
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("any JSON value")
        }
        fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Some(v.to_owned()))
        }
        fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
            Ok(Some(v))
        }
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok(None)
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok(None)
        }
    }

    struct ClaimsVisitor;
    impl<'de> Visitor<'de> for ClaimsVisitor {
        type Value = JwtClaims;
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a JSON object")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut iss = None;
            let mut sub = None;
            let mut inst = None;
            while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                match key.as_ref() {
                    "iss" => iss = map.next_value_seed(OptStrSeed)?,
                    "sub" => sub = map.next_value_seed(OptStrSeed)?,
                    "inst" => inst = map.next_value_seed(OptStrSeed)?,
                    _ => {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
            }
            Ok(JwtClaims { iss, sub, inst })
        }
    }

    let mut de = serde_json::Deserializer::from_slice(bytes);
    let claims = de.deserialize_map(ClaimsVisitor).ok()?;
    de.end().ok()?;
    Some(claims)
}

/// A JWT's claims (the middle of three non-empty dot-separated parts), as `split(".")` reads it.
fn claims_parsed(token: &str) -> Option<JwtClaims> {
    let mut parts = token.split('.').filter(|part| !part.is_empty());
    let _header = parts.next()?;
    let payload = parts.next()?;
    let _sig = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let mut stack_buf = [0u8; 1024];
    if let Some(len) = base64_url_into(payload, &mut stack_buf) {
        return parse_jwt_claims(stack_buf.get(..len)?);
    }
    let decoded = base64_url(payload)?;
    parse_jwt_claims(&decoded)
}

const ISSUER: &str = "https://cmux-api/";

fn context_from_claims(claims: JwtClaims) -> Option<Context> {
    let environment = claims.iss.as_deref()?.strip_prefix(ISSUER)?;
    let user = claims.sub.filter(|user| !user.is_empty())?;
    let install = claims.inst.filter(|install| !install.is_empty())?;
    if environment.is_empty() {
        return None;
    }
    Some(Context { environment: environment.to_owned(), user, mac_install: install })
}

/// Parses a JWT once for both `context_of_token` and `install_of_token` (used by `ops.rs`).
pub(crate) fn context_and_install_of_token(token: &str) -> (Option<Context>, Option<String>) {
    let Some(claims) = claims_parsed(token) else { return (None, None) };
    let install = claims.inst.as_deref().filter(|install| !install.is_empty()).map(str::to_owned);
    let context = context_from_claims(claims);
    (context, install)
}

/// This Mac's context from its install token: `iss` `https://cmux-api/<env>`, `sub`, `inst`.
pub fn context_of_token(token: &str) -> Option<Context> {
    context_from_claims(claims_parsed(token)?)
}

/// The install an install token names (`FeedInstallPrincipal.install(ofToken:)`).
pub fn install_of_token(token: &str) -> Option<String> {
    claims_parsed(token)?.inst.filter(|install| !install.is_empty())
}

/// What the phone showed for an approve action, as the proof signs it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ShownText {
    pub tool: String,
    pub summary: String,
    pub command: String,
    pub input: BTreeMap<String, String>,
    pub truncated: bool,
}

#[inline]
fn write_shown_field<S: ByteSink>(name: &str, value: &str, out: &mut S) {
    out.push_str(name);
    out.push_byte(b':');
    write_u64(value.len() as u64, out);
    out.push_byte(b':');
    out.push_str(value);
    out.push_byte(b'\n');
}

#[inline]
fn write_shown_input<S: ByteSink>(key: &str, value: &str, out: &mut S) {
    out.push_str("input:");
    write_u64(key.len() as u64, out);
    out.push_byte(b':');
    out.push_str(key);
    out.push_byte(b':');
    write_u64(value.len() as u64, out);
    out.push_byte(b':');
    out.push_str(value);
    out.push_byte(b'\n');
}

#[inline]
fn is_sorted_map(map: &Map<String, Value>) -> bool {
    let mut prev: Option<&str> = None;
    for key in map.keys() {
        if let Some(p) = prev
            && p > key.as_str()
        {
            return false;
        }
        prev = Some(key.as_str());
    }
    true
}

fn write_action_canonical<S: ByteSink>(action: &Value, out: &mut S) {
    out.push_str("cmux-feed-shown-v2\n");
    write_shown_field("tool", str_at(action, "tool").unwrap_or_default(), out);
    write_shown_field("summary", str_at(action, "summary").unwrap_or_default(), out);
    write_shown_field("command", str_at(action, "command").unwrap_or_default(), out);
    if let Some(input) = obj_at(action, "input") {
        if input.len() <= 1 || is_sorted_map(input) {
            for (key, value) in input {
                if let Some(val_str) = value.as_str() {
                    write_shown_input(key, val_str, out);
                }
            }
        } else {
            let mut entries: Vec<(&str, &str)> =
                input.iter().filter_map(|(k, v)| Some((k.as_str(), v.as_str()?))).collect();
            entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
            for (key, val_str) in entries {
                write_shown_input(key, val_str, out);
            }
        }
    }
    out.push_str(if is_true(action, "truncated") { "truncated:1\n" } else { "truncated:0\n" });
}

/// Builds the canonical shown text directly from an action `Value` without allocating `ShownText`.
pub(crate) fn action_canonical(action: &Value) -> String {
    let mut out = String::with_capacity(128);
    write_action_canonical(action, &mut out);
    out
}

impl ShownText {
    /// The shown text of a posted `prompt.action`: string fields only, `truncated` only as the JSON
    /// boolean `true`.
    pub fn of_action(action: &Value) -> Self {
        let text = |name: &str| str_at(action, name).unwrap_or_default().to_owned();
        Self {
            tool: text("tool"),
            summary: text("summary"),
            command: text("command"),
            input: obj_at(action, "input")
                .map(|input| {
                    input
                        .iter()
                        .filter_map(|(key, value)| Some((key.clone(), value.as_str()?.to_owned())))
                        .collect()
                })
                .unwrap_or_default(),
            truncated: is_true(action, "truncated"),
        }
    }

    fn write_canonical<S: ByteSink>(&self, out: &mut S) {
        out.push_str("cmux-feed-shown-v2\n");
        write_shown_field("tool", &self.tool, out);
        write_shown_field("summary", &self.summary, out);
        write_shown_field("command", &self.command, out);
        for (key, value) in &self.input {
            write_shown_input(key, value, out);
        }
        out.push_str(if self.truncated { "truncated:1\n" } else { "truncated:0\n" });
    }

    /// The length-prefixed canonical text (`cmux-feed-shown-v2`).
    pub fn canonical(&self) -> String {
        let cap = 64
            + self.tool.len()
            + self.summary.len()
            + self.command.len()
            + self.input.iter().map(|(k, v)| k.len() + v.len() + 16).sum::<usize>();
        let mut text = String::with_capacity(cap);
        self.write_canonical(&mut text);
        text
    }

    pub fn sha256(&self) -> String {
        let mut sink = Sha256Sink::new();
        self.write_canonical(&mut sink);
        sink.finish_hex()
    }
}

/// `FeedApproveProofCheck.shownSHA256(action:)`.
pub fn shown_sha256(action: &Value) -> String {
    let mut sink = Sha256Sink::new();
    write_action_canonical(action, &mut sink);
    sink.finish_hex()
}

/// The bytes a phone signs (`cmux-feed-approve-v1`).
pub fn message(
    context: &Context,
    phone_install: &str,
    item: &str,
    shown_sha256: &str,
    decision: &str,
    scope: &str,
    timestamp_ms: i64,
) -> String {
    let cap = 21
        + context.environment.len()
        + context.user.len()
        + phone_install.len()
        + context.mac_install.len()
        + item.len()
        + shown_sha256.len()
        + decision.len()
        + scope.len()
        + 32;
    let mut out = String::with_capacity(cap);
    out.push_str("cmux-feed-approve-v1\n");
    for part in [
        context.environment.as_str(),
        context.user.as_str(),
        phone_install,
        context.mac_install.as_str(),
        item,
        shown_sha256,
        decision,
        scope,
    ] {
        out.push_str(part);
        out.push('\n');
    }
    write_i64(timestamp_ms, &mut out);
    out
}

#[inline]
const fn hex_nibble_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn hex_bytes_into(text: &str, out: &mut [u8]) -> Option<usize> {
    let bytes = text.as_bytes();
    let (pairs, rem) = bytes.as_chunks::<2>();
    if !rem.is_empty() || pairs.len() > out.len() {
        return None;
    }
    for (dst, &[hi, lo]) in out.iter_mut().zip(pairs.iter()) {
        let h = hex_nibble_val(hi)?;
        let l = hex_nibble_val(lo)?;
        *dst = (h << 4) | l;
    }
    Some(pairs.len())
}

fn hex_bytes(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    let (pairs, rem) = bytes.as_chunks::<2>();
    if !rem.is_empty() {
        return None;
    }
    let mut out = Vec::with_capacity(pairs.len());
    for &[hi, lo] in pairs {
        let h = hex_nibble_val(hi)?;
        let l = hex_nibble_val(lo)?;
        out.push((h << 4) | l);
    }
    Some(out)
}

/// Whether `decision`'s proof holds for the answer `by` gave to `item`, at `now_ms`.
pub fn check(
    decision: &Decision,
    by: &str,
    item: &str,
    shown_sha256: &str,
    context: &Context,
    keys: &BTreeMap<String, Key>,
    now_ms: f64,
) -> Result<(), Failure> {
    let proof = decision.proof.as_ref().ok_or(Failure::NoProof)?;
    if proof.install != by {
        return Err(Failure::OtherInstall);
    }
    let signed = proof.timestamp_ms as f64;
    if signed > now_ms + MAX_SKEW_MS || now_ms - signed > MAX_AGE_MS {
        return Err(Failure::Stale);
    }
    let key = keys.get(&proof.install).ok_or(Failure::NoKey)?;
    if key.platform != "ios" {
        return Err(Failure::NotPhone);
    }
    if !key.attested {
        return Err(Failure::NotAttested);
    }
    if key.revoked || !key.install_active {
        return Err(Failure::Revoked);
    }
    if key.usable_from.is_some_and(|from| from > now_ms) {
        return Err(Failure::CoolingDown);
    }
    let mut pk_buf = [0u8; 65];
    let pk_len = hex_bytes_into(&key.public_key, &mut pk_buf);
    let public_key = match pk_len {
        Some(len) => pk_buf
            .get(..len)
            .and_then(|bytes| VerifyingKey::from_sec1_bytes(bytes).ok())
            .ok_or(Failure::BadKey)?,
        None => hex_bytes(&key.public_key)
            .and_then(|bytes| VerifyingKey::from_sec1_bytes(&bytes).ok())
            .ok_or(Failure::BadKey)?,
    };
    let scope = decision.scope.map_or("once", Scope::as_str);
    let bytes = message(
        context,
        &proof.install,
        item,
        shown_sha256,
        decision.outcome.as_str(),
        scope,
        proof.timestamp_ms,
    );
    let mut sig_buf = [0u8; 96];
    let signature = match base64_url_into(&proof.signature, &mut sig_buf) {
        Some(len) => sig_buf
            .get(..len)
            .and_then(|raw| Signature::from_slice(raw).ok())
            .ok_or(Failure::BadSignature)?,
        None => base64_url(&proof.signature)
            .and_then(|raw| Signature::from_slice(&raw).ok())
            .ok_or(Failure::BadSignature)?,
    };
    public_key.verify(bytes.as_bytes(), &signature).map_err(|_| Failure::BadSignature)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json::sha256_hex;
    use serde_json::json;

    #[test]
    fn shown_text_is_truncated_only_by_the_json_boolean_true() {
        for (value, truncated) in
            [(json!(true), true), (json!(1), false), (json!("true"), false), (json!(false), false)]
        {
            let action = json!({"tool": "execute", "summary": "Run", "truncated": value});
            assert_eq!(ShownText::of_action(&action).truncated, truncated, "{value}");
            assert_eq!(shown_sha256(&action), ShownText::of_action(&action).sha256());
        }
        let action = json!({"tool": "execute"});
        assert!(!ShownText::of_action(&action).truncated);
        assert_eq!(
            shown_sha256(&action),
            sha256_hex(ShownText::of_action(&action).canonical().as_bytes())
        );
    }

    #[test]
    fn shown_text_canonical_counts_utf8_bytes_and_sorts_inputs() {
        let action = json!({"tool": "t", "summary": "é", "command": "", "input": {"b": "2", "a": "1", "n": 3}});
        let expected = "cmux-feed-shown-v2\ntool:1:t\nsummary:2:é\ncommand:0:\ninput:1:a:1:1\ninput:1:b:1:2\ntruncated:0\n";
        assert_eq!(ShownText::of_action(&action).canonical(), expected);
        assert_eq!(action_canonical(&action), expected);
        assert_eq!(shown_sha256(&action), sha256_hex(expected.as_bytes()));
    }

    #[test]
    fn base64_url_pads_and_swaps() {
        assert_eq!(base64_url("-_8").unwrap(), vec![0xfb, 0xff]);
        assert_eq!(base64_url("YQ").unwrap(), b"a");
        assert_eq!(base64_url("YQ==").unwrap(), b"a");
        assert_eq!(base64_url("YQ=").unwrap(), b"a");
        assert_eq!(base64_url("Y"), None);
        assert_eq!(base64_url("é"), None);
        assert_eq!(base64_url(""), Some(vec![]));
        let long = "ABCD".repeat(80);
        assert_eq!(base64_url(&long).unwrap().len(), 240);
    }

    #[test]
    fn hex_bytes_decodes_case_insensitively() {
        assert_eq!(hex_bytes("04aBcDeF"), Some(vec![0x04, 0xab, 0xcd, 0xef]));
        assert_eq!(hex_bytes("abc"), None);
        assert_eq!(hex_bytes("zz"), None);
    }
}
