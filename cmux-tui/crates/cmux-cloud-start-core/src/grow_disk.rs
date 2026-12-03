//! Growing a chat's machine disk before a move, the app's `CloudStartChat+GrowDisk`
//! rules moved here (cmuxterm-hq `docs/rfd/drafts/why-swift.md`): the sizes asked
//! for and what each resize answer means. The app measures the chat and makes
//! the resize calls.

use serde::{Deserialize, Serialize};

const MIB: u64 = 1_048_576;
/// Disks grow in steps of this many bytes (4 GiB).
pub const STEP_BYTES: u64 = 4 * 1024 * MIB;

/// The agent VM disk included with a plan (RFD 0144 "Disk", RFD 0063: 20 GiB at Code); the
/// same number as cmux-worktree-care `paused_clean::INCLUDED_BYTES`.
pub const INCLUDED_BYTES: u64 = 20 << 30;
/// The most an agent VM disk grows to under the disk limit (RFD 0144 "Disk": 64 GiB cap, more is
/// paid); the same number as cmux-worktree-care `paused_clean::CAP_BYTES`.
pub const CAP_BYTES: u64 = 64 << 30;

/// The disk in MB for `bytes` rounded up to a step, at most `cap` bytes.
pub fn disk_mb(bytes: i64, cap: u64) -> u64 {
    let bytes = bytes.max(0) as u64;
    (bytes.div_ceil(STEP_BYTES) * STEP_BYTES).min(cap) / MIB
}

/// The chat's sizes, as the app measured them (bytes).
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Sizes {
    /// The chat's bytes and the room it needs at least; either unknown means no grow.
    #[serde(default)]
    pub floor: Option<i64>,
    #[serde(default)]
    pub needed: Option<i64>,
    /// The largest disk any plan has.
    pub max_disk: u64,
    /// The disk limit (RFD 0144 "Disk"), off unless asked for: no grow past [`CAP_BYTES`], and a
    /// grow past [`INCLUDED_BYTES`] says by how much. An app that does not send it grows as before.
    #[serde(default)]
    pub disk_limit: bool,
}

impl Sizes {
    /// The most this grow may ask for: `largest`, and [`CAP_BYTES`] with the disk limit on.
    fn cap(&self, largest: u64) -> u64 {
        if self.disk_limit { largest.min(CAP_BYTES) } else { largest }
    }

    fn resize(&self, needed: i64, largest: u64) -> Next {
        let disk_mb = disk_mb(needed, self.cap(largest));
        let over = (disk_mb * MIB).saturating_sub(INCLUDED_BYTES);
        let over_included_mb = (self.disk_limit && over > 0).then_some(over / MIB);
        Next::Resize { disk_mb, over_included_mb }
    }
}

/// What the last resize answered.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(tag = "answer", rename_all = "snake_case")]
pub enum Answer {
    Done,
    /// The plan caps the disk: `plan_max` names the plan size, `largest` its disk (bytes).
    Locked {
        #[serde(default)]
        plan_max: Option<String>,
        #[serde(default)]
        largest: Option<u64>,
    },
    Failed,
}

/// What the app does next.
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(tag = "do", rename_all = "snake_case")]
pub enum Next {
    /// Resize the disk to `disk_mb`.
    Resize {
        #[serde(rename = "diskMb")]
        disk_mb: u64,
        /// With the disk limit on, how far the new disk is past the included disk (MB), for the
        /// notice row; absent otherwise, so the wire is unchanged.
        #[serde(rename = "overIncludedMb", skip_serializing_if = "Option::is_none")]
        over_included_mb: Option<u64>,
    },
    Grown,
    NotGrown,
    /// The chat needs more than `size` holds.
    PastPlan {
        size: String,
    },
    /// With the disk limit on, the chat needs more than [`CAP_BYTES`]; never sent with it off.
    PastLimit {
        #[serde(rename = "capBytes")]
        cap_bytes: u64,
    },
}

/// The largest plan size, as the platform spells it (`2xl`).
pub const LARGEST_SIZE: &str = "2xl";

/// The first step.
pub fn start(sizes: &Sizes) -> Next {
    let (Some(floor), Some(needed)) = (sizes.floor, sizes.needed) else {
        return Next::NotGrown;
    };
    if floor > 0 && floor as u64 > sizes.max_disk {
        return Next::PastPlan { size: LARGEST_SIZE.to_owned() };
    }
    if sizes.disk_limit && floor > 0 && floor as u64 > CAP_BYTES {
        return Next::PastLimit { cap_bytes: CAP_BYTES };
    }
    sizes.resize(needed, sizes.max_disk)
}

/// The step after a resize answer; `retried` when this answer is to the plan-capped retry.
pub fn after(sizes: &Sizes, answer: &Answer, retried: bool) -> Next {
    match answer {
        Answer::Done => Next::Grown,
        Answer::Failed => Next::NotGrown,
        Answer::Locked { plan_max, largest } => match (plan_max, retried) {
            (Some(plan), true) => Next::PastPlan { size: plan.clone() },
            (Some(plan), false) => {
                let (Some(floor), Some(needed), Some(largest)) =
                    (sizes.floor, sizes.needed, *largest)
                else {
                    return Next::NotGrown;
                };
                if floor > 0 && floor as u64 > largest {
                    Next::PastPlan { size: plan.clone() }
                } else if sizes.disk_limit && floor > 0 && floor as u64 > CAP_BYTES {
                    Next::PastLimit { cap_bytes: CAP_BYTES }
                } else {
                    sizes.resize(needed, largest)
                }
            }
            (None, _) => Next::NotGrown,
        },
    }
}

#[cfg(test)]
mod tests;
