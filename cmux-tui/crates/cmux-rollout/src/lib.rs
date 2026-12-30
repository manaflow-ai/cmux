//! Staged rollout of a channel build (hq RFD 0224, "One update system for every place cmux
//! runs", Channels, triggers, rollout and holds): a channel file names `rollout: {pct}`, and a
//! host takes the channel's build only when `hash(host id, build) mod 100 < pct`.
//!
//! Every channel reader calls the one [`Rollout::takes`], so a host lands in the same bucket for
//! a build on every surface and every run, and a different build reshuffles the buckets (the
//! same hosts are not always the canaries). A channel file from before the field names no
//! `rollout`: that reads as [`Rollout::FULL`], every host, as before.
//!
//! A channel may also name an internal-first ring, `rollout: {pct, rings: {internal: {pct}}}`:
//! our own machines (the platform writes `internal` to [`RING_FILE`]) read the internal share,
//! every other host reads `pct`. A file with no `rings`, or a host with no ring file, reads `pct`
//! alone, as before.
//!
//! The gate only ever holds a host back from a *new* build. A reader still moves a host off a
//! revoked build at any `pct`: the kill switch is never staged.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// Domain separation for the bucket hash: a rollout bucket is never another hash's value.
const DOMAIN: &[u8] = b"cmux rollout bucket v1\0";

/// Where a host learns its ring: the platform writes `internal` or `customer` at create.
pub const RING_FILE: &str = "/etc/cmux/rollout-ring";

/// Which share of a channel's rollout a host reads.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Ring {
    /// Our own machines: they take a build first.
    Internal,
    /// Everyone else, and any host that cannot say.
    #[default]
    Customer,
}

impl Ring {
    /// The ring a [`RING_FILE`]'s text names: `internal`, else customer (missing, empty,
    /// unreadable or unknown text never makes a host a canary).
    pub fn parse(text: Option<&str>) -> Ring {
        match text.map(str::trim) {
            Some("internal") => Ring::Internal,
            _ => Ring::Customer,
        }
    }

    /// The ring named by the file at `path` (normally [`RING_FILE`]).
    pub fn read(path: &std::path::Path) -> Ring {
        Ring::parse(std::fs::read_to_string(path).ok().as_deref())
    }
}

/// One ring's share in a channel file's `rollout.rings`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Share {
    pub pct: u8,
}

/// A channel file's `rollout.rings`: the internal ring's own share. Missing: one ring.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub internal: Option<Share>,
}

impl Rings {
    fn is_empty(&self) -> bool {
        self.internal.is_none()
    }
}

/// A channel file's `rollout`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rollout {
    /// The share of hosts, 0..=100, that take the channel's build (the customer ring when the
    /// file names `rings`). Missing reads as 100.
    #[serde(default = "full")]
    pub pct: u8,
    /// The internal-first ring's share, when the file names one.
    #[serde(default, skip_serializing_if = "Rings::is_empty")]
    pub rings: Rings,
}

const fn full() -> u8 {
    Rollout::FULL.pct
}

impl Default for Rollout {
    fn default() -> Self {
        Rollout::FULL
    }
}

impl Rollout {
    /// Every host: what a channel file without the field means.
    pub const FULL: Rollout = Rollout::at(100);

    /// One ring at `pct`.
    pub const fn at(pct: u8) -> Rollout {
        Rollout { pct, rings: Rings { internal: None } }
    }

    /// The single-ring rollout a host in `ring` reads: the internal share for an internal host
    /// when the file names one, else `pct`.
    pub fn for_ring(self, ring: Ring) -> Rollout {
        match (ring, self.rings.internal) {
            (Ring::Internal, Some(share)) => Rollout::at(share.pct),
            _ => Rollout::at(self.pct),
        }
    }

    /// The rollout when `pct` is a share (0..=100); else why not. A reader refuses a channel file
    /// whose rollout is out of range rather than guessing what it meant.
    pub fn checked(self) -> Result<Rollout, String> {
        if self.pct > 100 {
            return Err(format!("rollout.pct {} is not 0..=100", self.pct));
        }
        if let Some(share) = self.rings.internal
            && share.pct > 100
        {
            return Err(format!("rollout.rings.internal.pct {} is not 0..=100", share.pct));
        }
        Ok(self)
    }

    /// Whether the host `host` takes the build `build` (its commit or sha256: the same string on
    /// every host). At 100 every host does, one with no id too. Below 100 a host with no id
    /// waits for 100: a host that cannot place itself is never a canary.
    pub fn takes(self, host: Option<&str>, build: &str) -> bool {
        if self.pct >= 100 {
            return true;
        }
        host.filter(|h| !h.is_empty()).is_some_and(|h| bucket(h, build) < self.pct)
    }

    /// Why this host waits, for the reader's status line, or `None` when it takes the build.
    pub fn held_back(self, host: Option<&str>, build: &str) -> Option<String> {
        if self.pct >= 100 {
            return None;
        }
        let Some(h) = host.filter(|h| !h.is_empty()) else {
            return Some(format!(
                "staged rollout at {}%: this host has no id, so it waits for 100%",
                self.pct
            ));
        };
        let b = bucket(h, build);
        if b < self.pct {
            return None;
        }
        Some(format!("staged rollout at {}%: this host's bucket for {build} is {b}", self.pct))
    }
}

/// The host's bucket, 0..100, for `build`: SHA-256 over the domain, the host id and the build,
/// its first eight bytes big-endian, mod 100.
pub fn bucket(host: &str, build: &str) -> u8 {
    let mut hash = Sha256::new();
    hash.update(DOMAIN);
    hash.update(host.as_bytes());
    hash.update([0]);
    hash.update(build.as_bytes());
    let digest = hash.finalize();
    // A SHA-256 digest is 32 bytes, so the first eight always exist.
    let top = digest.first_chunk::<8>().copied().unwrap_or_default();
    (u64::from_be_bytes(top) % 100) as u8
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
