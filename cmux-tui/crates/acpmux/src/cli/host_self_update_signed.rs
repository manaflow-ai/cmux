//! Signed hybrid (Ed25519 + ML-DSA-87) channel verification and one-way upgrade ratchet for
//! `acpmux host self-update` and `acpmux host enroll`.
//!
//! CI publishes `cmux-tui/channels/<channel>.signed.json` (a `cmux-signed-envelope` with
//! `purpose: "cmux-acpmux-channel"`, bounded `expires_at`, and `cmux-tui-*` / `cmux-tui-acpmux-*`
//! / `cmux-tui-rd-*` digests) beside the legacy unsigned `cmux-tui/channels/<channel>.json`.
//!
//! Verification rules:
//! 1. Always try `<channel>.signed.json` first. When it returns 200, it MUST verify under the
//!    trusted keyring (`cmux-signed-envelope`, including ML-DSA-87 hybrid enforcement and the
//!    persistent `pq-ratchet.json` in `home`), match `purpose` and `channel`, and be unexpired.
//!    A bad signature, tampered PQ partner, wrong channel, or expired payload NEVER falls back
//!    to the unsigned channel.
//! 2. On the first verified signed channel, `<home>/signed-channel-ratchet.json` is persistently
//!    armed for `acpmux-channel:<channel>` (`0o600`, atomic rename with `sync_all`). Once armed
//!    (or if the ratchet file is corrupt/symlinked), unsigned `<channel>.json` is permanently
//!    refused even if `<channel>.signed.json` is stripped to 404.

use super::{CHANNEL_MAX_BYTES, Channel, Fetch, channel_url};
use anyhow::{Context, Result, anyhow, bail};
use cmux_signed_envelope::{Key, hybrid::Partner, upgrade_ratchet};
use serde::Deserialize;
use std::path::{Path, PathBuf};

/// Payload purpose for signed acpmux channel envelopes.
pub(crate) const ACPMUX_CHANNEL_PURPOSE: &str = "cmux-acpmux-channel";
const SCHEMA: u64 = 1;
const PQ_RATCHET_FILE: &str = "pq-ratchet.json";
const UPGRADE_RATCHET_FILE: &str = "signed-channel-ratchet.json";

/// Current unix timestamp in seconds.
pub(crate) fn now_secs() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// The URL of a channel's signed envelope (`.../channels/<channel>.signed.json`).
pub(crate) fn signed_channel_url(channel: &str) -> Result<String> {
    let legacy = channel_url(channel)?;
    let stem = legacy.strip_suffix(".json").unwrap_or(&legacy);
    Ok(format!("{stem}.signed.json"))
}

pub(crate) fn pq_ratchet_path(home: &Path) -> PathBuf {
    home.join(PQ_RATCHET_FILE)
}

pub(crate) fn upgrade_ratchet_path(home: &Path) -> PathBuf {
    home.join(UPGRADE_RATCHET_FILE)
}

fn scope(channel: &str) -> String {
    format!("acpmux-channel:{channel}")
}

#[derive(Deserialize)]
struct SignedChannelEnvelopePayload {
    schema: u64,
    purpose: String,
    channel: String,
    published_at: u64,
    expires_at: u64,
}

/// Opens and validates a signed acpmux channel envelope against `keys`, `partners`, `channel`,
/// `now` (unix seconds), and the optional persistent PQ downgrade ratchet at `pq_ratchet`.
pub(crate) fn parse_signed_channel(
    body: &[u8],
    keys: &[Key],
    partners: &[Partner],
    channel: &str,
    now: u64,
    pq_ratchet: Option<&Path>,
) -> Result<Channel> {
    if body.len() > CHANNEL_MAX_BYTES {
        bail!("the signed channel exceeds {CHANNEL_MAX_BYTES} bytes");
    }
    let payload =
        cmux_signed_envelope::open_with_partners_and_ratchet(body, keys, partners, pq_ratchet)
            .map_err(|why| anyhow!("{why}"))?;
    let meta: SignedChannelEnvelopePayload =
        serde_json::from_slice(&payload).context("the signed channel payload is malformed")?;
    if meta.schema != SCHEMA {
        bail!("unknown signed channel schema {}", meta.schema);
    }
    if meta.purpose != ACPMUX_CHANNEL_PURPOSE {
        bail!("the signed payload is for {:?}, not {ACPMUX_CHANNEL_PURPOSE:?}", meta.purpose);
    }
    if meta.channel != channel {
        bail!("the signed channel is for {:?}, not {channel:?}", meta.channel);
    }
    if meta.expires_at < meta.published_at {
        bail!("the signed channel expires before it was published");
    }
    if meta.expires_at <= now {
        bail!("the signed channel expired at {} (now {now})", meta.expires_at);
    }
    Channel::parse(&payload)
}

/// Fetches the channel for `home`: tries `<channel>.signed.json` first (arming the one-way
/// signed-channel ratchet on success), and falls back to unsigned `<channel>.json` ONLY when the
/// signed URL is absent (404) AND the ratchet for `channel` is unarmed and valid.
/// Returns `(Channel, from_signed)`.
pub(super) async fn fetch_channel(
    home: &Path,
    fetch: &dyn Fetch,
    channel: &str,
    keys: &[Key],
    partners: &[Partner],
    now: u64,
) -> Result<(Channel, bool), String> {
    let signed_url = signed_channel_url(channel).map_err(|e| format!("{e:#}"))?;
    let legacy_url = channel_url(channel).map_err(|e| format!("{e:#}"))?;
    let pq_ratchet = pq_ratchet_path(home);
    let ratchet = upgrade_ratchet_path(home);
    let channel_scope = scope(channel);

    match fetch.get(&signed_url, CHANNEL_MAX_BYTES).await {
        Ok(body) => {
            let feed = parse_signed_channel(
                &body,
                keys,
                partners,
                channel,
                now,
                Some(pq_ratchet.as_path()),
            )
            .map_err(|e| format!("the signed {channel} channel ({signed_url}): {e:#}"))?;
            upgrade_ratchet::arm(&ratchet, &channel_scope)
                .map_err(|why| format!("persisting signed-channel ratchet: {why}"))?;
            Ok((feed, true))
        }
        Err(signed_err) => {
            match upgrade_ratchet::is_armed(&ratchet, &channel_scope) {
                Ok(true) => {
                    return Err(format!(
                        "the signed {channel} channel ({signed_url}) failed ({signed_err}); \
                         refusing downgrade to unsigned channel after signed ratchet armed"
                    ));
                }
                Err(why) => {
                    return Err(format!(
                        "the signed-channel ratchet is unreadable ({why}); refusing unsigned {channel} channel"
                    ));
                }
                Ok(false) => {}
            }
            let is_not_found =
                signed_err == "the server answered 404" || signed_err == "the server answered 410";
            if !is_not_found {
                return Err(format!(
                    "reading the signed {channel} channel ({signed_url}): {signed_err}"
                ));
            }
            let body = fetch
                .get(&legacy_url, CHANNEL_MAX_BYTES)
                .await
                .map_err(|e| format!("reading the {channel} channel ({legacy_url}): {e}"))?;
            let feed = Channel::parse(&body)
                .map_err(|e| format!("the {channel} channel ({legacy_url}): {e:#}"))?;
            Ok((feed, false))
        }
    }
}

/// Parses the channel fetched by `host_enroll_install::bootstrap` (which fetches `.signed.json`
/// first and tags the result with `signed\n` or `unsigned\n`, or passes raw JSON in tests),
/// enforcing the same hybrid signature check and local one-way ratchet.
pub(crate) fn parse_bootstrap_channel(
    body: &[u8],
    home: &Path,
    channel: &str,
    keys: &[Key],
    partners: &[Partner],
    now: u64,
) -> Result<Channel> {
    let pq_ratchet = pq_ratchet_path(home);
    let ratchet = upgrade_ratchet_path(home);
    let channel_scope = scope(channel);
    let (explicit_signed, payload) = if let Some(rest) = body.strip_prefix(b"signed\n") {
        (Some(true), rest)
    } else if let Some(rest) = body.strip_prefix(b"unsigned\n") {
        (Some(false), rest)
    } else {
        (None, body)
    };
    let looks_like_envelope = explicit_signed == Some(true)
        || (explicit_signed.is_none()
            && serde_json::from_slice::<serde_json::Value>(payload)
                .ok()
                .and_then(|v| v.get("signatures").cloned())
                .is_some());
    if looks_like_envelope {
        let feed = parse_signed_channel(
            payload,
            keys,
            partners,
            channel,
            now,
            Some(pq_ratchet.as_path()),
        )?;
        upgrade_ratchet::arm(&ratchet, &channel_scope)
            .map_err(|why| anyhow!("persisting signed-channel ratchet: {why}"))?;
        return Ok(feed);
    }
    match upgrade_ratchet::is_armed(&ratchet, &channel_scope) {
        Ok(true) => bail!("refusing unsigned {channel} channel after signed channel ratchet armed"),
        Err(why) => {
            bail!("signed-channel ratchet is unreadable ({why}); refusing unsigned channel")
        }
        Ok(false) => Channel::parse(payload),
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_self_update_signed_tests.rs"]
mod tests;
