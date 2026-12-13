//! Static key rotation and forced re-key (RFD 0164 B8, cmux#56312).
//!
//! Today a peer's static key lives as long as its pairing: nothing rotates it on a schedule and
//! nothing forces live links off a key that may be compromised. [`KeyRing`] is the rule every
//! responder of that key follows once rotation is wired in:
//!
//! - one current key, and at most one retiring key that is still accepted until its grace ends;
//! - a rotation ([`KeyRing::rotate`]) makes a new key current and starts the old key's grace, so a
//!   link on the old key keeps running and its client re-keys to the new key before the grace
//!   ends (make before break, no reconnect gap);
//! - a revoke ([`KeyRing::revoke_retiring`]) ends the grace at once: every live link on that key
//!   must re-handshake now ([`KeyRing::must_rekey`]), and the key is never accepted again, even
//!   if it is offered as a "new" key later.
//!
//! The ring only narrows what is accepted: with no rotation it accepts exactly the one key it
//! was built with, as today. Accepting the old key for a bounded grace replaces accepting it
//! forever. The schedule is off unless [`ROTATION_ENV`] sets it, so no build rotates a key until
//! the wiring and its security review land.

use std::collections::BTreeSet;

/// Turns the schedule on: `CMUX_BRAID_KEY_ROTATION=<rotate_after_ms>,<grace_ms>`. Unset, empty,
/// `0`, or anything unreadable: no scheduled rotation (a revoke still works).
pub const ROTATION_ENV: &str = "CMUX_BRAID_KEY_ROTATION";

/// The shortest grace a schedule may set: a client that reconnects every few minutes must get
/// at least one chance to re-key before its old key stops being accepted.
pub const MIN_GRACE_MS: u64 = 10 * 60 * 1000;

/// When a key is due to rotate and how long the key it replaces stays accepted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RotationPolicy {
    /// A key this old (since it became current) is due to rotate.
    pub rotate_after_ms: u64,
    /// How long a replaced key is still accepted, so live links re-key without a gap.
    pub grace_ms: u64,
}

impl RotationPolicy {
    /// Tailscale's node-key default (180 days), with a one-day grace.
    pub const SUGGESTED: Self =
        Self { rotate_after_ms: 180 * 24 * 60 * 60 * 1000, grace_ms: 24 * 60 * 60 * 1000 };

    /// The policy [`ROTATION_ENV`]'s value names, or `None` (the default: no schedule).
    /// A grace below [`MIN_GRACE_MS`] is raised to it; a grace longer than the rotation period is
    /// cut to it, so at most one old key is ever accepted.
    pub fn from_env_value(value: Option<&str>) -> Option<Self> {
        let (rotate, grace) = value?.trim().split_once(',')?;
        let rotate_after_ms: u64 = rotate.trim().parse().ok()?;
        let grace_ms: u64 = grace.trim().parse().ok()?;
        if rotate_after_ms == 0 {
            return None;
        }
        Some(Self { rotate_after_ms, grace_ms: grace_ms.max(MIN_GRACE_MS).min(rotate_after_ms) })
    }

    /// The policy this process's environment names.
    pub fn from_env() -> Option<Self> {
        Self::from_env_value(std::env::var(ROTATION_ENV).ok().as_deref())
    }
}

/// One generation of a peer's static key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyEpoch {
    /// Starts at 0 and goes up by one on every rotation.
    pub epoch: u64,
    pub public: [u8; 32],
    /// When the key became current, in milliseconds since the Unix epoch.
    pub since_unix_ms: u64,
}

/// What the ring says about a key offered in a handshake, or held by a live link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Standing {
    Current,
    /// Replaced, still accepted until `until_unix_ms`; a link on it re-keys before then.
    Retiring {
        until_unix_ms: u64,
    },
    /// Never accepted: unknown, past its grace, or revoked.
    Rejected,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RotationError {
    /// The new key is the current or the retiring key.
    SameKey,
    /// The new key was revoked once; a revoked key never comes back.
    Revoked,
}

impl std::fmt::Display for RotationError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::SameKey => "the new key is already in the ring",
            Self::Revoked => "the new key was revoked",
        })
    }
}

impl std::error::Error for RotationError {}

/// A peer's current key, the key it replaced while that key's grace lasts, and every key it
/// revoked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyRing {
    current: KeyEpoch,
    retiring: Option<(KeyEpoch, u64)>,
    revoked: BTreeSet<[u8; 32]>,
}

impl KeyRing {
    /// A ring holding only `public`: it accepts that key and nothing else, as today.
    pub fn new(public: [u8; 32], since_unix_ms: u64) -> Self {
        Self {
            current: KeyEpoch { epoch: 0, public, since_unix_ms },
            retiring: None,
            revoked: BTreeSet::new(),
        }
    }

    pub fn current(&self) -> KeyEpoch {
        self.current
    }

    /// The replaced key and the end of its grace, while it lasts at `now_unix_ms`.
    pub fn retiring(&self, now_unix_ms: u64) -> Option<(KeyEpoch, u64)> {
        self.retiring.filter(|(_, until)| now_unix_ms < *until)
    }

    /// Whether the current key is due to rotate under `policy` at `now_unix_ms`.
    pub fn rotation_due(&self, policy: RotationPolicy, now_unix_ms: u64) -> bool {
        now_unix_ms.saturating_sub(self.current.since_unix_ms) >= policy.rotate_after_ms
    }

    /// Makes `new_public` current. The old key is accepted for `grace_ms` more; a key that was
    /// still retiring from an earlier rotation is dropped now, so at most one old key is accepted.
    pub fn rotate(
        &mut self,
        new_public: [u8; 32],
        grace_ms: u64,
        now_unix_ms: u64,
    ) -> Result<KeyEpoch, RotationError> {
        if self.revoked.contains(&new_public) {
            return Err(RotationError::Revoked);
        }
        if new_public == self.current.public
            || self.retiring.is_some_and(|(old, _)| old.public == new_public)
        {
            return Err(RotationError::SameKey);
        }
        let old = self.current;
        self.current = KeyEpoch {
            epoch: old.epoch.saturating_add(1),
            public: new_public,
            since_unix_ms: now_unix_ms,
        };
        self.retiring = (grace_ms > 0).then(|| (old, now_unix_ms.saturating_add(grace_ms)));
        Ok(self.current)
    }

    /// Forced re-key: ends the retiring key's grace now and never accepts it again. Every live
    /// link on it must re-handshake ([`Self::must_rekey`]). Returns the revoked key, if one was
    /// retiring. To revoke the current key, [`Self::rotate`] to a fresh one with a grace of 0.
    pub fn revoke_retiring(&mut self) -> Option<KeyEpoch> {
        let (old, _) = self.retiring.take()?;
        self.revoked.insert(old.public);
        Some(old)
    }

    /// Rotates to `new_public` and revokes the key it replaces at once: the response to a
    /// compromised key. No grace: every live link re-handshakes on the new key now.
    pub fn force_rekey(
        &mut self,
        new_public: [u8; 32],
        now_unix_ms: u64,
    ) -> Result<KeyEpoch, RotationError> {
        let compromised = self.current.public;
        let epoch = self.rotate(new_public, 0, now_unix_ms)?;
        self.revoked.insert(compromised);
        Ok(epoch)
    }

    /// How a handshake offering `public` (or a live link keyed to it) stands at `now_unix_ms`.
    pub fn standing(&self, public: &[u8; 32], now_unix_ms: u64) -> Standing {
        if self.revoked.contains(public) {
            return Standing::Rejected;
        }
        if public == &self.current.public {
            return Standing::Current;
        }
        match self.retiring(now_unix_ms) {
            Some((old, until_unix_ms)) if &old.public == public => {
                Standing::Retiring { until_unix_ms }
            }
            _ => Standing::Rejected,
        }
    }

    /// Whether a handshake for `public` is accepted at `now_unix_ms`.
    pub fn accepts(&self, public: &[u8; 32], now_unix_ms: u64) -> bool {
        self.standing(public, now_unix_ms) != Standing::Rejected
    }

    /// Whether a live link keyed to `public` must be torn down and re-handshaken now.
    pub fn must_rekey(&self, public: &[u8; 32], now_unix_ms: u64) -> bool {
        !self.accepts(public, now_unix_ms)
    }
}

#[cfg(test)]
#[path = "rotation_tests.rs"]
mod tests;
