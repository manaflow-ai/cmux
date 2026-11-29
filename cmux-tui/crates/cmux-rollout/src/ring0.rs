//! Ring 0: our own teams take a channel build before any customer machine (hq RFD 0224,
//! Channels, triggers, rollout and holds: "internal first, then 1/10/50/100").
//!
//! A channel file names `ring0: ["<team id>", ...]`, each entry [`ring0_id`] of a team: a
//! hash, so the public channel file never lists a team. A machine whose bound team is in it
//! takes the build at any `rollout.pct`, 0 included, so `pct: 0` with a ring 0 means "our
//! machines only": the stepper widens to customers only after ring 0 settled healthy.
//!
//! Missing on older files: no ring 0, and the pct gate alone decides, as before. A reader from
//! before the field ignores it (and reads `pct` alone), so a ring-0-only build reaches no
//! customer on it either; a reader from before `rollout` takes every build, as it always did.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::Rollout;

/// Domain separation: a ring 0 id is never another hash's value.
const DOMAIN: &[u8] = b"cmux rollout ring0 v1\0";

/// At most this many teams in ring 0: a channel file naming more is refused.
pub const RING0_MAX: usize = 64;

/// A ring 0 entry's length: 16 lowercase hex characters (the hash's first eight bytes).
const ID_LEN: usize = 16;

/// A channel file's `ring0`: the teams (as [`ring0_id`]) that take every build first.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Ring0(pub Vec<String>);

impl Ring0 {
    /// This ring 0 when every entry has a ring 0 id's shape and there are at most
    /// [`RING0_MAX`]; else why not. A reader refuses such a channel file rather than guess.
    pub fn checked(&self) -> Result<&Ring0, String> {
        if self.0.len() > RING0_MAX {
            return Err(format!("ring0 names {} teams, more than {RING0_MAX}", self.0.len()));
        }
        if let Some(bad) = self.0.iter().find(|id| !id_ok(id)) {
            return Err(format!("ring0 entry {bad:?} is not 16 lowercase hex characters"));
        }
        Ok(self)
    }

    /// Whether `team` (the machine's bound team id) is in ring 0. No team: never.
    pub fn includes(&self, team: Option<&str>) -> bool {
        team.filter(|t| !t.is_empty())
            .is_some_and(|t| !self.0.is_empty() && self.0.contains(&ring0_id(t)))
    }

    /// Whether a machine of `team`, host `host`, takes `build` under `rollout`: ring 0 always
    /// does; the rest as [`Rollout::takes`].
    pub fn takes(
        &self,
        rollout: Rollout,
        team: Option<&str>,
        host: Option<&str>,
        build: &str,
    ) -> bool {
        self.includes(team) || rollout.takes(host, build)
    }

    /// Why this machine waits, or `None` when it takes the build ([`Ring0::takes`]).
    pub fn held_back(
        &self,
        rollout: Rollout,
        team: Option<&str>,
        host: Option<&str>,
        build: &str,
    ) -> Option<String> {
        if self.includes(team) {
            return None;
        }
        let why = rollout.held_back(host, build)?;
        Some(if self.0.is_empty() || rollout.pct > 0 {
            why
        } else {
            format!("{why} (ring 0 only: our own teams take it first)")
        })
    }
}

/// The ring 0 id of a team: SHA-256 over the domain and the team id, its first eight bytes as
/// lowercase hex.
pub fn ring0_id(team: &str) -> String {
    let mut hash = Sha256::new();
    hash.update(DOMAIN);
    hash.update(team.as_bytes());
    hash.finalize()[..ID_LEN / 2].iter().map(|b| format!("{b:02x}")).collect()
}

fn id_ok(id: &str) -> bool {
    id.len() == ID_LEN && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[cfg(test)]
#[path = "ring0_tests.rs"]
mod tests;
