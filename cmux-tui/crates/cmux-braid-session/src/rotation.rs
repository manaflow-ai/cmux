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
        // `current` and `retiring` are strictly invariant-disjoint from `revoked` (enforced by
        // `new`, `rotate`, `revoke_retiring` and `force_rekey`), so checking them directly avoids
        // walking the `revoked` BTreeSet on every handshake and live-link check.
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
mod tests {
    use super::*;

    const HOUR: u64 = 60 * 60 * 1000;
    const A: [u8; 32] = [0xa1; 32];
    const B: [u8; 32] = [0xb2; 32];
    const C: [u8; 32] = [0xc3; 32];

    #[test]
    fn a_ring_with_no_rotation_accepts_exactly_its_key() {
        let ring = KeyRing::new(A, 0);
        assert_eq!(ring.standing(&A, u64::MAX), Standing::Current);
        assert!(!ring.accepts(&B, 0));
        assert!(!ring.rotation_due(
            RotationPolicy::SUGGESTED,
            RotationPolicy::SUGGESTED.rotate_after_ms - 1
        ));
        assert!(
            ring.rotation_due(RotationPolicy::SUGGESTED, RotationPolicy::SUGGESTED.rotate_after_ms)
        );
    }

    #[test]
    fn the_old_key_is_accepted_through_its_grace_and_rejected_after() {
        let mut ring = KeyRing::new(A, 0);
        let epoch = ring.rotate(B, HOUR, 1_000).unwrap();
        assert_eq!((epoch.epoch, epoch.public), (1, B));
        assert_eq!(ring.standing(&B, 1_000), Standing::Current);
        assert_eq!(ring.standing(&A, 1_000), Standing::Retiring { until_unix_ms: 1_000 + HOUR });
        // A live link on the old key keeps running through the grace: no gap at rotation.
        assert!(!ring.must_rekey(&A, 1_000 + HOUR - 1));
        assert!(ring.must_rekey(&A, 1_000 + HOUR));
        assert_eq!(ring.standing(&A, 1_000 + HOUR), Standing::Rejected);
        assert!(ring.retiring(1_000 + HOUR).is_none());
    }

    #[test]
    fn a_second_rotation_drops_the_first_old_key_at_once() {
        let mut ring = KeyRing::new(A, 0);
        ring.rotate(B, HOUR, 0).unwrap();
        ring.rotate(C, HOUR, 10).unwrap();
        assert!(!ring.accepts(&A, 10), "only one old key is ever accepted");
        assert_eq!(ring.standing(&B, 10), Standing::Retiring { until_unix_ms: 10 + HOUR });
        assert_eq!(ring.current().epoch, 2);
    }

    #[test]
    fn a_revoke_ends_the_grace_now_and_the_key_never_comes_back() {
        let mut ring = KeyRing::new(A, 0);
        ring.rotate(B, HOUR, 0).unwrap();
        assert_eq!(ring.revoke_retiring().map(|old| old.public), Some(A));
        assert!(ring.must_rekey(&A, 1), "every live link on the revoked key re-handshakes now");
        assert_eq!(ring.rotate(A, HOUR, 2), Err(RotationError::Revoked));
        assert_eq!(ring.revoke_retiring(), None);
    }

    #[test]
    fn a_forced_rekey_leaves_no_window_for_the_compromised_key() {
        let mut ring = KeyRing::new(A, 0);
        ring.force_rekey(B, 0).unwrap();
        assert!(!ring.accepts(&A, 0));
        assert!(ring.accepts(&B, 0));
        assert_eq!(ring.rotate(A, HOUR, 5), Err(RotationError::Revoked));
    }

    #[test]
    fn rotating_to_a_key_already_in_the_ring_is_refused() {
        let mut ring = KeyRing::new(A, 0);
        assert_eq!(ring.rotate(A, HOUR, 0), Err(RotationError::SameKey));
        ring.rotate(B, HOUR, 0).unwrap();
        assert_eq!(ring.rotate(A, HOUR, 1), Err(RotationError::SameKey));
        assert_eq!(ring.rotate(B, HOUR, 1), Err(RotationError::SameKey));
    }

    #[test]
    fn the_schedule_is_off_unless_the_env_names_one() {
        assert_eq!(RotationPolicy::from_env_value(None), None);
        assert_eq!(RotationPolicy::from_env_value(Some("")), None);
        assert_eq!(RotationPolicy::from_env_value(Some("0")), None);
        assert_eq!(RotationPolicy::from_env_value(Some("0,5")), None);
        assert_eq!(RotationPolicy::from_env_value(Some("garbage")), None);
        assert_eq!(
            RotationPolicy::from_env_value(Some("86400000, 3600000")),
            Some(RotationPolicy { rotate_after_ms: 86_400_000, grace_ms: 3_600_000 })
        );
        // Grace is raised to the floor and never outlives the next rotation.
        assert_eq!(
            RotationPolicy::from_env_value(Some("86400000,1")).map(|p| p.grace_ms),
            Some(MIN_GRACE_MS)
        );
        assert_eq!(
            RotationPolicy::from_env_value(Some("1000,5000")).map(|p| p.grace_ms),
            Some(1000)
        );
    }

    /// The reconnect cost across one rotation, in handshake round trips to the welcome, for a
    /// fleet of clients that each reconnect once inside the grace. Without a ring, swapping the
    /// key drops every live link, and a client's IK to its ticket's (old) key fails and retries
    /// XX: one wasted round trip plus XX's two. With the ring, no live link drops at rotation,
    /// and a client told the new key re-keys with IK in one round trip.
    #[test]
    fn a_rotation_inside_the_grace_drops_no_link_and_rekeys_in_one_round_trip() {
        use crate::Pattern;
        let clients = 1000_u64;
        let rotation_at = 0;
        // Each client reconnects at a spread of times inside one hour.
        let reconnect_at = |i: u64| i * HOUR / clients;

        // Before: the responder holds only the new key.
        let swapped = KeyRing::new(B, rotation_at);
        let dropped_before = (0..clients).filter(|_| swapped.must_rekey(&A, rotation_at)).count();
        let rtt_before = 1 + Pattern::Xx.round_trips_to_welcome();

        // After: the ring, with a one-hour grace.
        let mut ring = KeyRing::new(A, 0);
        ring.rotate(B, HOUR, rotation_at).unwrap();
        let dropped_after = (0..clients).filter(|_| ring.must_rekey(&A, rotation_at)).count();
        let rekeyed_in_grace = (0..clients).filter(|&i| ring.accepts(&A, reconnect_at(i))).count();
        let rtt_after = Pattern::Ik.round_trips_to_welcome();

        assert_eq!((dropped_before, rtt_before), (1000, 3));
        assert_eq!((dropped_after, rekeyed_in_grace, rtt_after), (0, 1000, 1));
    }

    #[test]
    fn standing_matches_revoked_checked_reference_across_lifecycle() {
        let mut ring = KeyRing::new([0_u8; 32], 100);
        let mut ref_revoked = BTreeSet::new();
        for i in 1_u8..=40 {
            let next = [i; 32];
            if i % 5 == 0 {
                let prev = ring.current().public;
                ring.force_rekey(next, u64::from(i) * 1000).unwrap();
                ref_revoked.insert(prev);
            } else {
                ring.rotate(next, 500, u64::from(i) * 1000).unwrap();
                if i % 3 == 0
                    && let Some(rev) = ring.revoke_retiring()
                {
                    ref_revoked.insert(rev.public);
                }
            }
            for probe_byte in 0_u8..=42 {
                let probe = [probe_byte; 32];
                for now in
                    [u64::from(i) * 1000, u64::from(i) * 1000 + 499, u64::from(i) * 1000 + 500]
                {
                    let expected = if ref_revoked.contains(&probe) {
                        Standing::Rejected
                    } else if probe == ring.current().public {
                        Standing::Current
                    } else if let Some((old, until)) = ring.retiring(now) {
                        if old.public == probe {
                            Standing::Retiring { until_unix_ms: until }
                        } else {
                            Standing::Rejected
                        }
                    } else {
                        Standing::Rejected
                    };
                    assert_eq!(ring.standing(&probe, now), expected);
                    assert_eq!(ring.accepts(&probe, now), expected != Standing::Rejected);
                    assert_eq!(ring.must_rekey(&probe, now), expected == Standing::Rejected);
                }
            }
        }
    }
}
