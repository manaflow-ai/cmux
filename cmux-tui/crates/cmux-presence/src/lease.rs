use serde::{Deserialize, Serialize};

use crate::{Doing, FileTarget, Kind, Presence, PresenceId, Status};

/// Only the fields changed since `base`. An empty list with a newer epoch renews the lease.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Delta {
    id: PresenceId,
    base: u64,
    epoch: u64,
    changes: Vec<Change>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Change {
    Kind(Kind),
    Name(Box<str>),
    Color(Option<Box<str>>),
    AvatarRef(Option<Box<str>>),
    Status(Status),
    Space(Option<Box<str>>),
    Workspace(Option<Box<str>>),
    Chat(Option<Box<str>>),
    File(Option<FileTarget>),
    Doing(Doing),
    Following(Option<PresenceId>),
    LeaseMs(u32),
}

impl Delta {
    pub fn between(old: &Presence, new: &Presence) -> Option<Self> {
        if old.epoch >= new.epoch || old.id != new.id {
            return None;
        }
        const KIND: u16 = 1 << 0;
        const NAME: u16 = 1 << 1;
        const COLOR: u16 = 1 << 2;
        const AVATAR_REF: u16 = 1 << 3;
        const STATUS: u16 = 1 << 4;
        const SPACE: u16 = 1 << 5;
        const WORKSPACE: u16 = 1 << 6;
        const CHAT: u16 = 1 << 7;
        const FILE: u16 = 1 << 8;
        const DOING: u16 = 1 << 9;
        const FOLLOWING: u16 = 1 << 10;
        const LEASE_MS: u16 = 1 << 11;

        let mut mask = 0u16;
        if old.kind != new.kind {
            mask |= KIND;
        }
        if old.name != new.name {
            mask |= NAME;
        }
        if old.color != new.color {
            mask |= COLOR;
        }
        if old.avatar_ref != new.avatar_ref {
            mask |= AVATAR_REF;
        }
        if old.status != new.status {
            mask |= STATUS;
        }
        if old.location.space != new.location.space {
            mask |= SPACE;
        }
        if old.location.workspace != new.location.workspace {
            mask |= WORKSPACE;
        }
        if old.location.chat != new.location.chat {
            mask |= CHAT;
        }
        if old.location.file != new.location.file {
            mask |= FILE;
        }
        if old.doing != new.doing {
            mask |= DOING;
        }
        if old.following != new.following {
            mask |= FOLLOWING;
        }
        if old.lease_ms != new.lease_ms {
            mask |= LEASE_MS;
        }

        let changes = if mask == 0 {
            Vec::new()
        } else {
            let cap = usize::try_from(mask.count_ones()).unwrap_or(0);
            let mut v = Vec::with_capacity(cap);
            if mask & KIND != 0 {
                v.push(Change::Kind(new.kind));
            }
            if mask & NAME != 0 {
                v.push(Change::Name(new.name.clone()));
            }
            if mask & COLOR != 0 {
                v.push(Change::Color(new.color.clone()));
            }
            if mask & AVATAR_REF != 0 {
                v.push(Change::AvatarRef(new.avatar_ref.clone()));
            }
            if mask & STATUS != 0 {
                v.push(Change::Status(new.status));
            }
            if mask & SPACE != 0 {
                v.push(Change::Space(new.location.space.clone()));
            }
            if mask & WORKSPACE != 0 {
                v.push(Change::Workspace(new.location.workspace.clone()));
            }
            if mask & CHAT != 0 {
                v.push(Change::Chat(new.location.chat.clone()));
            }
            if mask & FILE != 0 {
                v.push(Change::File(new.location.file.clone()));
            }
            if mask & DOING != 0 {
                v.push(Change::Doing(new.doing));
            }
            if mask & FOLLOWING != 0 {
                v.push(Change::Following(new.following.clone()));
            }
            if mask & LEASE_MS != 0 {
                v.push(Change::LeaseMs(new.lease_ms));
            }
            v
        };
        Some(Self { id: old.id.clone(), base: old.epoch, epoch: new.epoch, changes })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Merge {
    Applied,
    Stale,
    WrongOwner,
    WrongId,
    /// A field delta cannot fill a gap. Request one current full snapshot from the owner.
    NeedSnapshot,
}

/// One subscription to an id in an owner's session. Keep its epoch watermark until the subscription
/// closes, including while offline. A new owner session starts from a fresh authoritative snapshot.
pub struct Lease {
    owner: Box<str>,
    id: PresenceId,
    epoch: u64,
    until_ms: u64,
    record: Option<Presence>,
}

impl Lease {
    pub fn new(owner: impl Into<Box<str>>, record: Presence, now_ms: u64) -> Self {
        Self {
            owner: owner.into(),
            id: record.id.clone(),
            epoch: record.epoch,
            until_ms: now_ms.saturating_add(u64::from(record.lease_ms)),
            record: Some(record),
        }
    }

    pub fn get(&self, now_ms: u64) -> Option<&Presence> {
        self.record.as_ref().filter(|_| now_ms < self.until_ms)
    }

    /// The caller schedules this deadline or calls expire when advancing a virtual clock.
    pub fn deadline(&self) -> Option<u64> {
        self.record.as_ref().map(|_| self.until_ms)
    }

    pub fn expire(&mut self, now_ms: u64) -> bool {
        now_ms >= self.until_ms && self.record.take().is_some()
    }

    fn reject(&self, owner: &str, id: &PresenceId, epoch: u64) -> Option<Merge> {
        if self.owner.as_ref() != owner {
            Some(Merge::WrongOwner)
        } else if *id != self.id {
            Some(Merge::WrongId)
        } else if epoch <= self.epoch {
            Some(Merge::Stale)
        } else {
            None
        }
    }

    pub fn merge(&mut self, owner: &str, record: Presence, now_ms: u64) -> Merge {
        if let Some(reason) = self.reject(owner, &record.id, record.epoch) {
            return reason;
        }
        self.epoch = record.epoch;
        self.until_ms = now_ms.saturating_add(u64::from(record.lease_ms));
        self.record = Some(record);
        Merge::Applied
    }

    pub fn apply(&mut self, owner: &str, delta: Delta, now_ms: u64) -> Merge {
        if let Some(reason) = self.reject(owner, &delta.id, delta.epoch) {
            return reason;
        }
        if self.epoch != delta.base || now_ms >= self.until_ms {
            return Merge::NeedSnapshot;
        }
        let Some(record) = &mut self.record else { return Merge::NeedSnapshot };
        for field in delta.changes {
            match field {
                Change::Kind(v) => record.kind = v,
                Change::Name(v) => record.name = v,
                Change::Color(v) => record.color = v,
                Change::AvatarRef(v) => record.avatar_ref = v,
                Change::Status(v) => record.status = v,
                Change::Space(v) => record.location.space = v,
                Change::Workspace(v) => record.location.workspace = v,
                Change::Chat(v) => record.location.chat = v,
                Change::File(v) => record.location.file = v,
                Change::Doing(v) => record.doing = v,
                Change::Following(v) => record.following = v,
                Change::LeaseMs(v) => record.lease_ms = v,
            }
        }
        record.epoch = delta.epoch;
        self.epoch = delta.epoch;
        self.until_ms = now_ms.saturating_add(u64::from(record.lease_ms));
        Merge::Applied
    }
}
