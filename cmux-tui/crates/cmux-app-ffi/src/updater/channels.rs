//! The release channels (Settings > Updates, the channels view; CmuxNextUpdater's `ChannelTrack`
//! and `RingReturn`): each ring's recent builds, and what following a slower ring does to the
//! running build. Ops (`call`):
//!
//! - `channels.tracks` `{index: [{build, shortVersion, date, head?}], verdicts: {build: verdict},
//!   pulled: [{build, reason}], installedBuild, keptBuilds, followed, limit?, feedItems?: [{version,
//!   displayVersion, date? (epoch seconds), channel?}], tipFeed?}` → one track per ring, slowest
//!   first: `{ring, isFollowed, releaseURL?, builds: [{build, shortVersion, date, commit?, health,
//!   pulledReason?, isInstalled, isKept}]}` (`health` is `promoted`, `held`, `pulled` or `pending`).
//! - `channels.ring_return` `{installedBuild, offered: [version], promoted, pulled, kept: [build]}`
//!   → `{kind: "none" | "waits"}` or `{kind: "goBack", index}` (an index into `kept`, newest first).
//! - `channels.nightly_feed_only` `{feedItems, indexed: [build], followed}` → the indexes of the
//!   feed items the Nightly track adds to the index's builds.

use super::appcast::is_older;
use super::rollback::is_newer;
use super::{OpError, de};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};

pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    match op {
        "channels.tracks" => Ok(json!(tracks(&de(request)?))),
        "channels.ring_return" => Ok(ring_return(&de(request)?)),
        "channels.nightly_feed_only" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                feed_items: Vec<FeedItem>,
                indexed: HashSet<String>,
                followed: String,
            }
            let Request { feed_items, indexed, followed } = de(request)?;
            let at = |item: &FeedItem| feed_items.iter().position(|i| std::ptr::eq(i, item));
            Ok(json!(
                nightly_feed_only(&feed_items, &indexed, &followed)
                    .filter_map(at)
                    .collect::<Vec<_>>()
            ))
        }
        _ => Err(OpError::Unknown),
    }
}

/// A release ring (`UpdateRing`), slowest first: each accepts its own tag and every slower one's.
pub const RINGS: [&str; 4] = ["stable", "nightly", "canary", "dev"];

/// The `sparkle:channel` tag items of `ring` are published with.
fn sparkle_channel(ring: &str) -> Option<&'static str> {
    Some(match ring {
        "stable" => "cmux-next-stable",
        "nightly" => "cmux-next",
        "canary" => "cmux-next-canary",
        "dev" => "cmux-next-dev",
        _ => return None,
    })
}

/// The tags `ring` accepts: its own and every slower ring's (none for an unknown ring).
pub fn accepted_channels(ring: &str) -> HashSet<&'static str> {
    match RINGS.iter().position(|r| *r == ring) {
        Some(at) => RINGS[..=at].iter().filter_map(|r| sparkle_channel(r)).collect(),
        None => HashSet::new(),
    }
}

const REPOSITORY: &str = "https://github.com/manaflow-ai/cmux";

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndexEntry {
    pub build: String,
    pub short_version: String,
    pub date: String,
    #[serde(default)]
    pub head: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct Pulled {
    pub build: String,
    #[serde(default)]
    pub reason: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FeedItem {
    pub version: String,
    pub display_version: String,
    /// `<pubDate>` in seconds since 1970.
    #[serde(default)]
    pub date: Option<f64>,
    #[serde(default)]
    pub channel: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TracksRequest {
    pub index: Vec<IndexEntry>,
    #[serde(default)]
    pub verdicts: HashMap<String, String>,
    #[serde(default)]
    pub pulled: Vec<Pulled>,
    pub installed_build: String,
    #[serde(default)]
    pub kept_builds: HashSet<String>,
    pub followed: String,
    #[serde(default = "default_limit")]
    pub limit: i64,
    #[serde(default)]
    pub feed_items: Vec<FeedItem>,
    #[serde(default)]
    pub tip_feed: bool,
}

fn default_limit() -> i64 {
    10
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Build {
    pub build: String,
    pub short_version: String,
    pub date: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
    pub health: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pulled_reason: Option<String>,
    pub is_installed: bool,
    pub is_kept: bool,
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Track {
    pub ring: &'static str,
    pub builds: Vec<Build>,
    pub is_followed: bool,
    #[serde(skip_serializing_if = "Option::is_none", rename = "releaseURL")]
    pub release_url: Option<String>,
}

/// A canary verdict's badge: `pass` promoted, `fail` held, anything else none.
fn health(verdict: Option<&String>) -> &'static str {
    match verdict.map(String::as_str) {
        Some("pass") => "promoted",
        Some("fail") => "held",
        _ => "pending",
    }
}

/// Newest build first by Foundation's numeric compare; ties keep their order.
fn newest_first(a: &Build, b: &Build) -> Ordering {
    if is_newer(&a.build, &b.build) {
        Ordering::Less
    } else if is_newer(&b.build, &a.build) {
        Ordering::Greater
    } else {
        Ordering::Equal
    }
}

/// `YYYY-MM-DD` in UTC of `seconds` since 1970, as `notes/index.json` writes a build's day.
pub fn day(seconds: f64) -> String {
    let days = (seconds / 86_400.0).floor() as i64;
    // Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}")
}

/// The tracks shown today, one per ring, slowest first. The Nightly track is the index's newest
/// builds plus the feed's builds the index lacks that the Nightly (or a faster followed) ring is
/// offered, unless the feed is the DEV app's tip feed; Dev adds every feed build the index lacks
/// and the pulled list does not name. Stable and Canary list nothing yet.
pub fn tracks(r: &TracksRequest) -> Vec<Track> {
    let limit = usize::try_from(r.limit.max(0)).unwrap_or(0);
    let mut pulled: HashMap<&str, &Pulled> = HashMap::new();
    for p in &r.pulled {
        pulled.entry(p.build.as_str()).or_insert(p);
    }
    let rated = |build: &str| {
        if pulled.contains_key(build) { "pulled" } else { health(r.verdicts.get(build)) }
    };
    let reason = |build: &str| pulled.get(build).map(|p| p.reason.clone());
    let from_feed = |item: &FeedItem, rate: bool| Build {
        build: item.version.clone(),
        short_version: item.display_version.clone(),
        date: item.date.map(day).unwrap_or_default(),
        commit: None,
        health: if rate { rated(&item.version) } else { "pending" },
        pulled_reason: if rate { reason(&item.version) } else { None },
        is_installed: item.version == r.installed_build,
        is_kept: r.kept_builds.contains(&item.version),
    };
    let mut nightly: Vec<Build> = r
        .index
        .iter()
        .take(limit)
        .map(|e| Build {
            build: e.build.clone(),
            short_version: e.short_version.clone(),
            date: e.date.clone(),
            commit: e.head.clone(),
            health: rated(&e.build),
            pulled_reason: reason(&e.build),
            is_installed: e.build == r.installed_build,
            is_kept: r.kept_builds.contains(&e.build),
        })
        .collect();
    if !r.tip_feed {
        let indexed = r.index.iter().map(|e| e.build.clone()).collect();
        nightly.extend(
            nightly_feed_only(&r.feed_items, &indexed, &r.followed).map(|i| from_feed(i, true)),
        );
    }
    nightly.sort_by(newest_first);
    nightly.truncate(limit);
    let indexed: HashSet<&str> = r.index.iter().map(|e| e.build.as_str()).collect();
    let mut dev = nightly.clone();
    dev.extend(
        r.feed_items
            .iter()
            .filter(|i| {
                !indexed.contains(i.version.as_str()) && !pulled.contains_key(i.version.as_str())
            })
            .map(|i| from_feed(i, false)),
    );
    dev.sort_by(newest_first);
    dev.truncate(limit);
    RINGS
        .iter()
        .map(|&ring| Track {
            ring,
            builds: match ring {
                "nightly" => nightly.clone(),
                "dev" => dev.clone(),
                _ => Vec::new(),
            },
            is_followed: ring == r.followed,
            release_url: (ring == "nightly")
                .then(|| format!("{REPOSITORY}/releases/tag/nightly-next")),
        })
        .collect()
}

/// The feed's items the Nightly track lists that the index lacks: each one offered on the
/// Nightly ring or the followed one, whichever is faster, once per build.
fn nightly_feed_only<'a>(
    items: &'a [FeedItem],
    indexed: &'a HashSet<String>,
    followed: &str,
) -> impl Iterator<Item = &'a FeedItem> {
    let mut accepted = accepted_channels("nightly");
    accepted.extend(accepted_channels(followed));
    let mut seen = HashSet::new();
    items.iter().filter(move |item| {
        !item.version.is_empty()
            && !indexed.contains(&item.version)
            && item.channel.as_deref().is_none_or(|c| accepted.contains(c))
            && seen.insert(item.version.clone())
    })
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RingReturnRequest {
    pub installed_build: String,
    pub offered: Vec<String>,
    #[serde(default)]
    pub promoted: Vec<String>,
    #[serde(default)]
    pub pulled: Vec<String>,
    /// Kept builds, newest first.
    #[serde(default)]
    pub kept: Vec<String>,
}

/// What picking a slower ring does to the running build: nothing when it is on the ring (offered
/// or promoted, never pulled) or the ring offers a newer one; else the newest kept build on the
/// ring older than it; else it waits for the ring to pass it.
pub fn ring_return(r: &RingReturnRequest) -> Value {
    let pulled: HashSet<&str> = r.pulled.iter().map(String::as_str).collect();
    let on_ring: HashSet<&str> = r
        .offered
        .iter()
        .chain(&r.promoted)
        .map(String::as_str)
        .filter(|b| !pulled.contains(b))
        .collect();
    if on_ring.contains(r.installed_build.as_str())
        || r.offered.iter().any(|v| is_older(&r.installed_build, v))
    {
        return json!({ "kind": "none" });
    }
    match r
        .kept
        .iter()
        .position(|k| on_ring.contains(k.as_str()) && is_older(k, &r.installed_build))
    {
        Some(index) => json!({ "kind": "goBack", "index": index }),
        None => json!({ "kind": "waits" }),
    }
}

#[cfg(test)]
#[path = "channels_tests.rs"]
mod tests;
