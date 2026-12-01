//! History sync (RFD 0125 D8 order step 3): every page visit travels sealed under its profile's key, named on the
//! wire by its stable uid (D8 step 1, cmux-history schema v5), so every device names the same visit the same way
//! and a removal is a tombstone for that uid. History is an append-only set with tombstones: a visit is written
//! once (a retitle rewrites it), a removal tombstones it, and a restore on any device writes it again, newer.
//!
//! [`sync_history_once`] seals the local changes, runs one [`sealed::exchange`], and opens what other devices
//! wrote. It hands back the records of other collections untouched, since one cursor covers them all.

use std::collections::BTreeMap;

use anyhow::{Context as _, ensure};
use serde::{Deserialize, Serialize};

use crate::keys::ProfileKey;
use crate::sealed::{self, HISTORY, SealedRecord, SealedSyncState, SealedTransport};

/// Who drove a visit (RFD 0125 D5): the person, or an agent and, when known, its session.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum HistoryActor {
    #[default]
    Person,
    Agent {
        #[serde(default, rename = "sessionId", skip_serializing_if = "Option::is_none")]
        session_id: Option<String>,
    },
}

/// One visit as it is sealed. The actor travels with it, so a device that pulls an agent's visit files it under
/// Agents (the Mine / Agents / All filter) and keeps it out of visited-link colour and the omnibox, the same as the
/// device that recorded it. The tab is left out: a local tab handle means nothing on another device.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryVisit {
    pub uid: String,
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub visited_at_ms: i64,
    pub actor: HistoryActor,
}

impl HistoryVisit {
    pub fn seal(
        &self,
        key: &ProfileKey,
        profile: &str,
        key_version: u32,
        device: &str,
        updated_at_ms: u64,
    ) -> anyhow::Result<SealedRecord> {
        ensure_uid(&self.uid)?;
        SealedRecord::seal(
            key,
            profile,
            HISTORY,
            &self.uid,
            key_version,
            device,
            updated_at_ms,
            &serde_json::to_vec(self)?,
        )
    }

    pub fn open(record: &SealedRecord, key: &ProfileKey) -> anyhow::Result<Self> {
        ensure!(record.collection == HISTORY, "not a history record");
        let visit: Self = serde_json::from_slice(&record.open(key)?)?;
        ensure!(visit.uid == record.record, "the sealed uid does not match the record's");
        Ok(visit)
    }
}

/// A visit uid is 32 lowercase hex characters (128 random bits).
pub fn ensure_uid(uid: &str) -> anyhow::Result<()> {
    ensure!(
        uid.len() == 32 && uid.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')),
        "a visit uid is 32 lowercase hex characters"
    );
    Ok(())
}

/// One local change to send: a visit added or retitled, or a tombstone (`visit: None`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalHistoryChange {
    pub profile: String,
    pub uid: String,
    /// When the change happened here: the last-writer-wins stamp.
    pub updated_at_ms: u64,
    pub visit: Option<HistoryVisit>,
}

/// One change another device made.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HistoryChange {
    Visit(HistoryVisit),
    Tombstone { uid: String },
}

/// A remote change and the profile it belongs to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteHistoryChange {
    pub profile: String,
    pub change: HistoryChange,
}

/// The key each synced profile seals with, and its version.
#[derive(Default)]
pub struct ProfileKeys(BTreeMap<String, (u32, ProfileKey)>);

impl ProfileKeys {
    pub fn insert(&mut self, profile: &str, key_version: u32, key: ProfileKey) {
        self.0.insert(profile.to_owned(), (key_version, key));
    }

    pub fn get(&self, profile: &str) -> Option<(u32, &ProfileKey)> {
        self.0.get(profile).map(|(version, key)| (*version, key))
    }
}

/// The outcome of [`sync_history_once`].
#[derive(Debug, Default)]
pub struct HistoryRound {
    pub pushed: usize,
    pub pulled: usize,
    /// Other devices' history changes, in the store's order, to apply locally by uid.
    pub remote: Vec<RemoteHistoryChange>,
    /// History records this device holds no key for (another profile, another key version) or that did not
    /// open (tampered); skipped, never fatal, so one bad record cannot stall sync.
    pub unreadable: usize,
    /// Records of other collections (open tabs, bookmarks) from the same pull, for their own handlers.
    pub other: Vec<SealedRecord>,
}

/// One round of history sync for this device. Local changes of a profile without a key are an error (nothing is
/// sent in the clear). `state` moves only when the store answered every chunk.
pub async fn sync_history_once<T: SealedTransport>(
    transport: &T,
    keys: &ProfileKeys,
    device: &str,
    local: &[LocalHistoryChange],
    state: &mut SealedSyncState,
) -> anyhow::Result<HistoryRound> {
    let mut push = Vec::with_capacity(local.len());
    for change in local {
        let (key_version, key) = keys
            .get(&change.profile)
            .with_context(|| format!("no sync key for profile {}", change.profile))?;
        ensure_uid(&change.uid)?;
        push.push(match &change.visit {
            Some(visit) => {
                ensure!(visit.uid == change.uid, "a change's visit names another uid");
                visit.seal(key, &change.profile, key_version, device, change.updated_at_ms)?
            }
            None => SealedRecord::tombstone(
                &change.profile,
                HISTORY,
                &change.uid,
                key_version,
                device,
                change.updated_at_ms,
            ),
        });
    }
    let pulled = sealed::exchange(transport, state, &push).await?;
    let mut round =
        HistoryRound { pushed: push.len(), pulled: pulled.len(), ..HistoryRound::default() };
    for record in pulled {
        if record.collection != HISTORY {
            round.other.push(record);
            continue;
        }
        // This device's own writes come back in the pull; it already has them.
        if record.device == device {
            continue;
        }
        if ensure_uid(&record.record).is_err() {
            round.unreadable += 1;
            continue;
        }
        if record.deleted {
            round.remote.push(RemoteHistoryChange {
                profile: record.profile.clone(),
                change: HistoryChange::Tombstone { uid: record.record.clone() },
            });
            continue;
        }
        let opened = keys
            .get(&record.profile)
            .filter(|(version, _)| *version == record.key_version)
            .map(|(_, key)| HistoryVisit::open(&record, key));
        match opened {
            Some(Ok(visit)) => round.remote.push(RemoteHistoryChange {
                profile: record.profile.clone(),
                change: HistoryChange::Visit(visit),
            }),
            _ => round.unreadable += 1,
        }
    }
    Ok(round)
}
