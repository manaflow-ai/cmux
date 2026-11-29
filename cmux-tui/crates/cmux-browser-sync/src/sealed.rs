//! End-to-end encrypted browser sync records on the wire (RFD 0125 D8, second row of the table): history first,
//! bookmarks and open tabs through the same store. cmux-platform `POST /v1/sync/browser/sealed` keeps one
//! [`SealedRecord`] per `(profile, collection, record)` and can read only its plain header; the body is an
//! [`Envelope`] sealed with the profile key, whose associated data is that same header, so the store cannot move a
//! body to another record, profile, collection or key version.
//!
//! The store runs the same rule as [`wins`]: last writer wins by `(updatedAtMs, device)`; a tombstone is kept, and
//! only a strictly newer write revives the record. [`exchange`] is one push and pull: pushes go in chunks of at most
//! [`MAX_PUSH`], then it pulls page after page (the store answers at most 1000 records or 4 MiB of bodies, and the
//! cursor is the last revision in the page) until a page comes back empty; the cursor in [`SealedSyncState`] moves
//! only once all of that succeeded. A push over the per-person cap is refused whole with 409 `sync.sealed_full`,
//! which surfaces as [`SealedStoreFull`], not as something to retry.

use anyhow::{Context as _, bail, ensure};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::envelope::{ENVELOPE_VERSION, Envelope};
use crate::keys::{ProfileKey, b64, unb64};

/// The collection of page visits; a record id is the visit's stable uid.
pub const HISTORY: &str = "history";
/// The collection of bookmark nodes (D8 order step 3, with history; not written yet).
pub const BOOKMARKS: &str = "bookmarks";
/// The collection of open tabs: one snapshot per device, the record id is the device id.
pub const OPEN_TABS: &str = "open_tabs";

/// The most records one push carries (the store's cap).
pub const MAX_PUSH: usize = 500;
/// The longest profile, record or device id.
pub const MAX_ID: usize = 160;
/// The largest body the store takes, decoded.
pub const MAX_BODY_BYTES: usize = 16 * 1024;
/// The most pages one round pulls; a store that keeps answering past this is broken, and the round fails.
pub const MAX_PULL_PAGES: usize = 100_000;
/// ChaCha20-Poly1305's nonce length: the body is `nonce || ciphertext`.
const NONCE_LEN: usize = 12;

/// One sealed record as the store keeps it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SealedRecord {
    pub profile: String,
    pub collection: String,
    pub record: String,
    pub key_version: u32,
    pub device: String,
    pub updated_at_ms: u64,
    #[serde(default)]
    pub deleted: bool,
    /// Standard base64 of the nonce and the ciphertext; empty on a tombstone.
    #[serde(default)]
    pub body: String,
    /// The store's revision of this record; set by the store, never sent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revision: Option<u64>,
}

impl SealedRecord {
    /// Seals `plaintext` as a live record.
    #[allow(clippy::too_many_arguments)]
    pub fn seal(
        key: &ProfileKey,
        profile: &str,
        collection: &str,
        record: &str,
        key_version: u32,
        device: &str,
        updated_at_ms: u64,
        plaintext: &[u8],
    ) -> anyhow::Result<Self> {
        let envelope = Envelope::seal(key, profile, collection, record, key_version, plaintext)?;
        let mut body = unb64(&envelope.nonce)?;
        body.extend(unb64(&envelope.ciphertext)?);
        ensure!(
            body.len() <= MAX_BODY_BYTES,
            "a sealed {collection} record is {} bytes; the store takes at most {MAX_BODY_BYTES}",
            body.len()
        );
        Ok(Self {
            profile: profile.to_owned(),
            collection: collection.to_owned(),
            record: record.to_owned(),
            key_version,
            device: device.to_owned(),
            updated_at_ms,
            deleted: false,
            body: STANDARD.encode(body),
            revision: None,
        })
    }

    /// A tombstone: no body.
    pub fn tombstone(
        profile: &str,
        collection: &str,
        record: &str,
        key_version: u32,
        device: &str,
        updated_at_ms: u64,
    ) -> Self {
        Self {
            profile: profile.to_owned(),
            collection: collection.to_owned(),
            record: record.to_owned(),
            key_version,
            device: device.to_owned(),
            updated_at_ms,
            deleted: true,
            body: String::new(),
            revision: None,
        }
    }

    /// Opens a live record's body with the profile key. Fails on a tombstone, a body sealed for another header, or
    /// a body that was changed.
    pub fn open(&self, key: &ProfileKey) -> anyhow::Result<Vec<u8>> {
        ensure!(!self.deleted, "a tombstone has no body");
        let body = STANDARD.decode(&self.body).context("sealed body is not base64")?;
        ensure!(body.len() > NONCE_LEN, "sealed body is too short");
        let (nonce, ciphertext) = body.split_at(NONCE_LEN);
        Envelope {
            v: ENVELOPE_VERSION,
            profile: self.profile.clone(),
            collection: self.collection.clone(),
            record: self.record.clone(),
            key_version: self.key_version,
            nonce: b64(nonce),
            ciphertext: b64(ciphertext),
        }
        .open(key)
    }
}

/// Last writer wins, as the store decides: later `updated_at_ms`, then the greater device id. An identical stamp
/// never replaces.
pub fn wins(incoming: &SealedRecord, current: &SealedRecord) -> bool {
    (incoming.updated_at_ms, incoming.device.as_str())
        > (current.updated_at_ms, current.device.as_str())
}

/// Checks a record's shape before it is sent (the store checks the same).
pub fn validate(record: &SealedRecord) -> anyhow::Result<()> {
    for (name, value) in
        [("profile", &record.profile), ("record", &record.record), ("device", &record.device)]
    {
        if value.is_empty() || value.len() > MAX_ID || value.contains('\n') {
            bail!("bad sealed record: {name} must be one line of 1 to {MAX_ID} characters");
        }
    }
    if ![HISTORY, BOOKMARKS, OPEN_TABS].contains(&record.collection.as_str()) {
        bail!("bad sealed record: unknown collection {}", record.collection);
    }
    match (record.deleted, record.body.is_empty()) {
        (true, false) => bail!("bad sealed record: a tombstone carries no body"),
        (false, true) => bail!("bad sealed record: a live record carries a body"),
        _ => {}
    }
    // Standard base64 decodes to 3 bytes per 4 characters, less padding.
    let decoded =
        (record.body.len() / 4 * 3).saturating_sub(record.body.matches('=').count().min(2));
    ensure!(
        decoded <= MAX_BODY_BYTES,
        "bad sealed record: the body is {decoded} bytes; the store takes at most {MAX_BODY_BYTES}"
    );
    Ok(())
}

/// The store refused a push: this person's sealed records are at the cap (200k records or 256 MiB), and nothing
/// from that push was kept. Retrying sends the same push into the same cap; the caller stops and says so.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SealedStoreFull;

impl std::fmt::Display for SealedStoreFull {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(
            "browser sync store is full (sync.sealed_full); nothing from this push was kept",
        )
    }
}

impl std::error::Error for SealedStoreFull {}

/// Whether `error` is the store's [`SealedStoreFull`] refusal.
pub fn is_store_full(error: &anyhow::Error) -> bool {
    error.downcast_ref::<SealedStoreFull>().is_some()
}

/// The store's answer: every record it took since the cursor (this device's included) and the new cursor.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SealedPull {
    pub cursor: u64,
    pub records: Vec<SealedRecord>,
}

/// One push and pull against the account store.
#[allow(async_fn_in_trait)]
pub trait SealedTransport {
    async fn exchange(&self, since: u64, push: &[SealedRecord]) -> anyhow::Result<SealedPull>;
}

/// What a device keeps between rounds: the store cursor. One cursor covers every profile and collection, so a
/// round hands back every collection it pulled.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SealedSyncState {
    pub cursor: u64,
}

/// Pushes `push` in chunks, then pulls page after page until the store answers an empty page. `state` moves only
/// when all of it succeeded, so a failed round is retried whole (the store keeps the same record once: an
/// identical stamp never replaces).
pub async fn exchange<T: SealedTransport>(
    transport: &T,
    state: &mut SealedSyncState,
    push: &[SealedRecord],
) -> anyhow::Result<Vec<SealedRecord>> {
    for record in push {
        validate(record)
            .with_context(|| format!("local {} {}", record.collection, record.record))?;
    }
    let mut cursor = state.cursor;
    let mut pulled = Vec::new();
    let mut chunks: Vec<&[SealedRecord]> = push.chunks(MAX_PUSH).collect();
    if chunks.is_empty() {
        chunks.push(&[]);
    }
    let mut last_page_empty = false;
    for chunk in chunks {
        let answer = transport.exchange(cursor, chunk).await?;
        last_page_empty = answer.records.is_empty();
        cursor = cursor.max(answer.cursor);
        pulled.extend(answer.records);
    }
    let mut pages = 0;
    while !last_page_empty {
        pages += 1;
        ensure!(
            pages <= MAX_PULL_PAGES,
            "browser sync store kept paging past {MAX_PULL_PAGES} pages"
        );
        let answer = transport.exchange(cursor, &[]).await?;
        last_page_empty = answer.records.is_empty();
        ensure!(
            last_page_empty || answer.cursor > cursor,
            "browser sync store answered a page without moving the cursor"
        );
        cursor = cursor.max(answer.cursor);
        pulled.extend(answer.records);
    }
    state.cursor = cursor;
    Ok(pulled)
}

/// The account store over HTTPS: `POST {origin}/v1/sync/browser/sealed` with a person's cmux access token.
pub struct HttpSealedTransport {
    origin: String,
    token: String,
    http: reqwest::Client,
}

impl HttpSealedTransport {
    pub fn new(origin: &str, token: &str) -> anyhow::Result<Self> {
        let origin = origin.trim_end_matches('/');
        if !(origin.starts_with("https://") || origin.starts_with("http://127.0.0.1")) {
            bail!("browser sync origin must be https");
        }
        let http = cmux_egress::client_builder("cmux_browser_sync::sealed")
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("cmux-browser-sync/", env!("CARGO_PKG_VERSION")))
            .timeout(std::time::Duration::from_secs(30))
            .build()?;
        Ok(Self { origin: origin.to_owned(), token: token.to_owned(), http })
    }
}

impl SealedTransport for HttpSealedTransport {
    async fn exchange(&self, since: u64, push: &[SealedRecord]) -> anyhow::Result<SealedPull> {
        let url = format!("{}/v1/sync/browser/sealed", self.origin);
        let response = self
            .http
            .post(&url)
            .bearer_auth(&self.token)
            .json(&json!({ "since": since, "records": push }))
            .send()
            .await
            .map_err(|error| {
                anyhow::anyhow!("browser sync did not answer: {}", error.without_url())
            })?;
        let status = response.status();
        let body: Value = response.json().await.unwrap_or(Value::Null);
        if !status.is_success() {
            let code = body.get("code").and_then(Value::as_str).unwrap_or("");
            if status.as_u16() == 409 && code == "sync.sealed_full" {
                return Err(SealedStoreFull.into());
            }
            bail!("browser sync refused: {} {code}", status.as_u16());
        }
        serde_json::from_value(body).context("browser sync answer")
    }
}

#[cfg(test)]
#[path = "sealed_seeded_tests.rs"]
mod seeded_tests;
