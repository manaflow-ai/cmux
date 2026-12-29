//! The rules around this Mac's install identity that are not key or Keychain calls (the app's
//! `CmuxNextCloud/Identity`): which team a `cmux auth token` mint is for, what a minted token's
//! claims say, which refusals are the service's trouble, the name of a user's install key, and
//! the origin a share install is kept by.

use std::borrow::Cow;
use std::fmt;

use base64::Engine;
use serde::de::{self, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use sha2::{Digest, Sha256};

use crate::origin;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    for &byte in bytes {
        if let (Some(&hi), Some(&lo)) =
            (HEX_LOWER.get(usize::from(byte >> 4)), HEX_LOWER.get(usize::from(byte & 0x0f)))
        {
            out.push(char::from(hi));
            out.push(char::from(lo));
        }
    }
}

fn write_prefixed_hex<const N: usize>(prefix: &[u8], bytes: &[u8]) -> [u8; N] {
    let mut buf = [0u8; N];
    let mut pos = 0usize;
    for &b in prefix {
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b;
            pos = pos.saturating_add(1);
        }
    }
    for &byte in bytes {
        if let (Some(&hi), Some(&lo)) =
            (HEX_LOWER.get(usize::from(byte >> 4)), HEX_LOWER.get(usize::from(byte & 0x0f)))
        {
            if let Some(slot) = buf.get_mut(pos) {
                *slot = hi;
                pos = pos.saturating_add(1);
            }
            if let Some(slot) = buf.get_mut(pos) {
                *slot = lo;
                pos = pos.saturating_add(1);
            }
        }
    }
    buf
}

fn format_prefixed_hex(prefix: &str, bytes: &[u8]) -> String {
    let mut out = String::with_capacity(prefix.len().saturating_add(bytes.len().saturating_mul(2)));
    out.push_str(prefix);
    push_hex_lower(&mut out, bytes);
    out
}

fn backend_team_digest(stack_project_id: &str, stack_team_id: &str) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(b"stack-team:");
    hasher.update(stack_project_id.as_bytes());
    hasher.update(b":");
    if stack_team_id.is_ascii() {
        let mut chunk = [0u8; 64];
        for part in stack_team_id.as_bytes().chunks(chunk.len()) {
            for (dst, &src) in chunk.iter_mut().zip(part.iter()) {
                *dst = src.to_ascii_lowercase();
            }
            if let Some(slice) = chunk.get(..part.len()) {
                hasher.update(slice);
            }
        }
    } else {
        let lowered = stack_team_id.to_lowercase();
        hasher.update(lowered.as_bytes());
    }
    hasher.finalize().into()
}

fn worker_user_digest(stack_project_id: &str, stack_user_id: &str) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(b"stack:");
    hasher.update(stack_project_id.as_bytes());
    hasher.update(b":");
    hasher.update(stack_user_id.as_bytes());
    hasher.finalize().into()
}

fn team_header_matches(stack_project_id: &str, team: &str, expected: &str) -> bool {
    if is_team(team) {
        return team == expected;
    }
    if !is_team(expected) {
        return false;
    }
    let digest = backend_team_digest(stack_project_id, team);
    let buf = write_prefixed_hex::<25>(b"team_", digest.get(..10).unwrap_or_default());
    buf.as_slice() == expected.as_bytes()
}

/// A backend team id: `team_` and 20 lowercase hex digits (the owner's form).
pub fn is_team(value: &str) -> bool {
    value.len() == 25
        && value.strip_prefix("team_").is_some_and(|rest| {
            rest.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
}

/// The backend's id for a Stack team (the API's `stackTeamIdFor`).
pub fn backend_team_id(stack_project_id: &str, stack_team_id: &str) -> String {
    let digest = backend_team_digest(stack_project_id, stack_team_id);
    format_prefixed_hex("team_", digest.get(..10).unwrap_or_default())
}

/// The backend's id for a Stack user (the API's `userIdFor`, backend `domains/user.ts`): the
/// conversations' participant and a cmux-next machine's `creator`. The Stack id keeps its case,
/// as the backend's does.
pub fn worker_user_id(stack_project_id: &str, stack_user_id: &str) -> String {
    let digest = worker_user_digest(stack_project_id, stack_user_id);
    format_prefixed_hex("user_", digest.get(..10).unwrap_or_default())
}

/// The backend's id for a user's personal team (the API's `personalTeamIdFor`): where the
/// person's own Cloud grant applies. Stack never lists it, so the app names it by this id (an
/// active team that [`is_team`] passes is this one; a Stack team id never is).
pub fn personal_team_id(stack_project_id: &str, stack_user_id: &str) -> String {
    let user_digest = worker_user_digest(stack_project_id, stack_user_id);
    let user_id = write_prefixed_hex::<25>(b"user_", user_digest.get(..10).unwrap_or_default());
    let mut hasher = Sha256::new();
    hasher.update(b"personal:");
    hasher.update(user_id);
    let digest: [u8; 32] = hasher.finalize().into();
    format_prefixed_hex("team_", digest.get(..10).unwrap_or_default())
}

/// The `x-cmux-team` (backend id) of an active team: the personal team's backend id as is, a
/// Stack team's hashed ([`backend_team_id`]). The one rule every caller uses.
pub fn team_header(stack_project_id: &str, team: &str) -> String {
    if is_team(team) { team.to_owned() } else { backend_team_id(stack_project_id, team) }
}

/// Why a token mint may not name the team it asked for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MintRefusal {
    /// The device is restricted to a managed team and the ask names another team, or the managed
    /// team is not the active one.
    Managed,
}

/// The backend team to mint for, from the app's team state (Stack ids, or the personal team's
/// backend id when that one is active): the asked team, else the active team ([`team_header`]),
/// else none (the install's own, personal team). A device restricted to a managed team mints only
/// for that team, and only while it is the active one, as every other Cloud call on it.
pub fn mint_team(
    requested: Option<&str>,
    active_stack_team: Option<&str>,
    managed_stack_team: Option<&str>,
    stack_project_id: &str,
) -> Result<Option<String>, MintRefusal> {
    let backend = |team: &str| team_header(stack_project_id, team);
    if let Some(managed) = managed_stack_team {
        if active_stack_team != Some(managed) {
            return Err(MintRefusal::Managed);
        }
        let only = backend(managed);
        if requested.is_some_and(|team| team != only) {
            return Err(MintRefusal::Managed);
        }
        return Ok(Some(only));
    }
    Ok(requested.map(str::to_owned).or_else(|| active_stack_team.map(backend)))
}

/// A team a chat can be shared with: its backend id and the name the app shows.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareTeam {
    pub id: String,
    pub name: String,
}

/// One of the account's teams as the app lists them: its Stack id (or the personal team's
/// backend id) and title.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamRow {
    pub id: String,
    pub title: String,
}

/// The teams a signed-in account can share a chat with: each listed team a token could be
/// minted for ([`mint_team`] with that team active), so a device restricted to a managed team
/// offers only that team. None signed out.
pub fn share_teams(
    signed_in: bool,
    rows: &[TeamRow],
    managed_stack_team: Option<&str>,
    stack_project_id: &str,
) -> Vec<ShareTeam> {
    if !signed_in {
        return Vec::new();
    }
    rows.iter()
        .filter_map(|row| {
            let id =
                mint_team(None, Some(&row.id), managed_stack_team, stack_project_id).ok()??;
            Some(ShareTeam { id, name: row.title.clone() })
        })
        .collect()
}

/// Whether a team share token may be minted for `requested` (a backend team id): it is one of
/// [`share_teams`] and the mint for it ([`mint_team`] with the account's active team) names it.
/// The app asks this before minting and again after, so a changed membership never hands a token
/// to an old consent.
pub fn share_team_allowed(
    requested: &str,
    signed_in: bool,
    rows: &[TeamRow],
    active_stack_team: Option<&str>,
    managed_stack_team: Option<&str>,
    stack_project_id: &str,
) -> bool {
    if !signed_in {
        return false;
    }
    if let Some(managed) = managed_stack_team {
        return active_stack_team == Some(managed)
            && team_header_matches(stack_project_id, managed, requested)
            && rows.iter().any(|row| row.id == managed);
    }
    rows.iter().any(|row| team_header_matches(stack_project_id, &row.id, requested))
}

/// A refusal that is the service's trouble, not the account's: a 5xx or 429 status with no owner
/// code (`http_503`), or a rate limit. The caller retries those; it never reads them as "not a
/// member of the team".
pub fn is_transient(code: &str) -> bool {
    if code == "http_429" || code.contains("rate_limit") {
        return true;
    }
    code.strip_prefix("http_").is_some_and(|status| {
        status.len() == 3 && status.starts_with('5') && status.bytes().all(|b| b.is_ascii_digit())
    })
}

/// What an access token says about itself (unverified: the API verifies it).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Claims {
    /// The token's `sub` (the backend user id), when non-empty.
    pub user: Option<String>,
    /// The token's `exp` in seconds since 1970, when finite and positive.
    pub expires_at: Option<f64>,
    /// The token's `team` (the backend team it was minted for), when non-empty: with no asked and
    /// no active team, `cmux auth token` mints for the install token's own team.
    pub team: Option<String>,
}

struct OptString(Option<String>);

impl<'de> Deserialize<'de> for OptString {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptStringVisitor;
        impl<'de> Visitor<'de> for OptStringVisitor {
            type Value = OptString;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptString((!v.is_empty()).then(|| v.to_owned())))
            }
            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptString((!v.is_empty()).then_some(v)))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptString(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptString(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptString(None))
            }
        }
        deserializer.deserialize_any(OptStringVisitor)
    }
}

struct OptF64(Option<f64>);

impl<'de> Deserialize<'de> for OptF64 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptF64Visitor;
        impl<'de> Visitor<'de> for OptF64Visitor {
            type Value = OptF64;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_f64<E: de::Error>(self, v: f64) -> Result<Self::Value, E> {
                Ok(OptF64((v.is_finite() && v > 0.0).then_some(v)))
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
                let f = v as f64;
                Ok(OptF64((f.is_finite() && f > 0.0).then_some(f)))
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
                let f = v as f64;
                Ok(OptF64((f.is_finite() && f > 0.0).then_some(f)))
            }
            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }
            fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }
            fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
                Ok(OptF64(None))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(OptF64(None))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(OptF64(None))
            }
        }
        deserializer.deserialize_any(OptF64Visitor)
    }
}

struct RawClaims(Claims);

impl<'de> Deserialize<'de> for RawClaims {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawClaimsVisitor;
        impl<'de> Visitor<'de> for RawClaimsVisitor {
            type Value = RawClaims;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JWT payload object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut claims = Claims::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "sub" => claims.user = map.next_value::<OptString>()?.0,
                        "exp" => claims.expires_at = map.next_value::<OptF64>()?.0,
                        "team" => claims.team = map.next_value::<OptString>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(RawClaims(claims))
            }
        }
        deserializer.deserialize_map(RawClaimsVisitor)
    }
}

/// The claims of a three-part JWT (each part non-empty); none of a token that is not one.
pub fn claims(token: &str) -> Claims {
    let mut parts = token.split('.');
    let middle = match (parts.next(), parts.next(), parts.next(), parts.next()) {
        // Three non-empty segments, as the old Swift parser required: `.payload.sig` or
        // `header.payload.` is not a token.
        (Some(header), Some(middle), Some(signature), None)
            if !header.is_empty() && !middle.is_empty() && !signature.is_empty() =>
        {
            middle.trim_end_matches('=')
        }
        _ => return Claims::default(),
    };
    if middle.len() <= 660 {
        let mut buf = [0u8; 512];
        match base64::engine::general_purpose::URL_SAFE_NO_PAD.decode_slice(middle, &mut buf) {
            Ok(len) => {
                return buf
                    .get(..len)
                    .and_then(|bytes| serde_json::from_slice::<RawClaims>(bytes).ok())
                    .map_or_else(Claims::default, |RawClaims(parsed)| parsed);
            }
            Err(base64::DecodeSliceError::DecodeError(_)) => return Claims::default(),
            Err(base64::DecodeSliceError::OutputSliceTooSmall) => {}
        }
    }
    base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(middle)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<RawClaims>(&bytes).ok())
        .map_or_else(Claims::default, |RawClaims(parsed)| parsed)
}

/// The Keychain account (or file name) of `user`'s install key, so two users on one Mac never
/// share or rotate each other's key: `install-key-<first 16 hex of SHA-256(user)>`.
pub fn install_key_account(user: &str) -> String {
    let digest = Sha256::digest(user.as_bytes());
    format_prefixed_hex("install-key-", digest.get(..8).unwrap_or_default())
}

/// The folder prefix of a share install's store (`install-share-<host>`).
pub const SHARE_FOLDER_PREFIX: &str = "install-share-";

/// An https URL's origin and host, by which a share install is kept; none for any other scheme,
/// so a token is never minted over plain http.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareOrigin {
    pub origin: String,
    pub host: String,
    /// The folder its store lives in.
    pub folder: String,
}

/// The share origin of `url`.
pub fn share_origin(url: &str) -> Option<ShareOrigin> {
    let parts = origin::parse_raw(url)?;
    if !parts.scheme.eq_ignore_ascii_case("https") || parts.host.is_empty() {
        return None;
    }
    let port = match parts.port {
        None => None,
        Some(port) => Some(port.parse::<u16>().ok()?),
    };
    let host = parts.host.to_ascii_lowercase();
    let origin = match port {
        None => format!("https://{host}"),
        Some(port) => format!("https://{host}:{port}"),
    };
    Some(ShareOrigin { folder: format!("{SHARE_FOLDER_PREFIX}{host}"), host, origin })
}

/// The API an earlier launch's share install folder was made for; none for any other folder.
pub fn share_folder_api(folder: &str) -> Option<String> {
    let host = folder.strip_prefix(SHARE_FOLDER_PREFIX)?;
    if host.is_empty() || host.bytes().any(|b| b.is_ascii_uppercase()) {
        return None;
    }
    let api = format!("https://{host}");
    let parsed = origin::parse_raw(&api)?;
    (parsed.host == host).then_some(api)
}

#[cfg(test)]
#[path = "identity_tests.rs"]
mod tests;
