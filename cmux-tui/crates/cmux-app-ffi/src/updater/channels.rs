//! The release channels (CmuxNextUpdater's `ChannelTrack`, `RingReturn` and
//! the Settings > Updates Channels card, `UpdaterService.channelsPage`): which
//! builds each ring lists, how each fared, the way back from a faster ring,
//! and the card's JSON. The app reads the feed, the notes index, the verdicts
//! and the kept builds; these ops decide.
//!
//! The ops (`call`, through `updater::call`):
//!
//! - `channels.tracks` `{index, verdicts, pulled, installedBuild, keptBuilds,
//!   followed, limit?, feedItems?, tipFeed?}` → one track per ring, slowest
//!   first: `{ring, isFollowed, releaseUrl, builds: [{build, shortVersion,
//!   date, commit, health, pulledReason, isInstalled, isKept}]}`.
//! - `channels.feed_only` `{feedItems, index, followed}` → the versions of the
//!   feed items the Nightly track lists that the index lacks.
//! - `channels.ring_return` `{installedBuild, offered, promoted, pulled?,
//!   kept}` → `{"way": "none"}`, `{"way": "waits"}` or `{"way": "goBack",
//!   "index": i}` (the index into `kept`, newest first).
//! - `channels.pr_list` `{items: [{pr?, title}]}` → every PR of a build's
//!   notes once, in order: `[{number, title}]`.
//! - `channels.page` `{tracks, prs, ring, way, switches, text}` → the card's
//!   JSON (`cmux.settings.channels.state`). `text` holds the app's localized
//!   strings; the `%@`/`%lld` ones are formatted here.
//!
//! An index entry is `{build, shortVersion, date, head?}`; a feed item
//! `{version, displayVersion?, date?, sparkleChannel?}` with `date` in
//! seconds since 1970; a pulled build `{build, reason}`.

use super::rollback::is_newer;
use super::{OpError, de};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};

/// The repository every build is cut from.
pub const REPOSITORY: &str = "https://github.com/manaflow-ai/cmux";

/// A release ring (`UpdateRing`), slowest first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Ring {
    Stable,
    Nightly,
    Canary,
    Dev,
}

impl Ring {
    pub const ALL: [Ring; 4] = [Ring::Stable, Ring::Nightly, Ring::Canary, Ring::Dev];

    /// The `sparkle:channel` tag of items published to this ring.
    pub fn sparkle_channel(self) -> &'static str {
        match self {
            Ring::Stable => "cmux-next-stable",
            Ring::Nightly => "cmux-next",
            Ring::Canary => "cmux-next-canary",
            Ring::Dev => "cmux-next-dev",
        }
    }

    /// The tags this ring accepts: its own and every slower ring's.
    pub fn accepted(self) -> HashSet<&'static str> {
        Ring::ALL
            .iter()
            .take_while(|r| **r != self)
            .chain(std::iter::once(&self))
            .map(|r| r.sparkle_channel())
            .collect()
    }

    fn key(self) -> &'static str {
        match self {
            Ring::Stable => "stable",
            Ring::Nightly => "nightly",
            Ring::Canary => "canary",
            Ring::Dev => "dev",
        }
    }
}

/// How a build fared after it was published (`ChannelBuild.Health`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Health {
    Promoted,
    Held,
    Pulled,
    #[default]
    Pending,
}

impl Health {
    /// A canary verdict's badge: pass promotes, fail holds, anything else none.
    pub fn of_verdict(verdict: Option<&str>) -> Health {
        match verdict {
            Some("pass") => Health::Promoted,
            Some("fail") => Health::Held,
            _ => Health::Pending,
        }
    }

    fn key(self) -> &'static str {
        match self {
            Health::Promoted => "promoted",
            Health::Held => "held",
            Health::Pulled => "pulled",
            Health::Pending => "pending",
        }
    }
}

/// One entry of `notes/index.json`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndexEntry {
    pub build: String,
    #[serde(default)]
    pub short_version: String,
    #[serde(default)]
    pub date: String,
    #[serde(default)]
    pub head: Option<String>,
}

/// One appcast item, as far as the tracks read it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FeedItem {
    pub version: String,
    #[serde(default)]
    pub display_version: Option<String>,
    /// Seconds since 1970.
    #[serde(default)]
    pub date: Option<f64>,
    #[serde(default)]
    pub sparkle_channel: Option<String>,
}

impl FeedItem {
    fn display(&self) -> String {
        self.display_version.clone().unwrap_or_else(|| self.version.clone())
    }

    fn day(&self) -> String {
        self.date.map(day).unwrap_or_default()
    }

    /// Untagged items reach every updater; tagged ones only one that allows the tag.
    fn is_offered(&self, accepted: &HashSet<&str>) -> bool {
        self.sparkle_channel.as_deref().is_none_or(|c| accepted.contains(c))
    }
}

/// A build on the feed's `pulled.json`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Pulled {
    pub build: String,
    #[serde(default)]
    pub reason: String,
}

/// One build on a ring's track (`ChannelBuild`).
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Build {
    pub build: String,
    pub short_version: String,
    /// `YYYY-MM-DD`.
    pub date: String,
    #[serde(default)]
    pub commit: Option<String>,
    #[serde(default)]
    pub health: Health,
    #[serde(default)]
    pub pulled_reason: Option<String>,
    #[serde(default)]
    pub is_installed: bool,
    #[serde(default)]
    pub is_kept: bool,
}

impl Build {
    /// The commit page the build was cut from; none for a value that is not a hex commit id.
    pub fn commit_url(&self) -> Option<String> {
        self.commit.as_deref().filter(|c| is_commit(c)).map(|c| format!("{REPOSITORY}/commit/{c}"))
    }

    /// GitHub's compare page from `installed` to this build; none for the installed build
    /// itself or when either commit is unknown.
    pub fn compare_url(&self, installed: Option<&Build>) -> Option<String> {
        let from = installed?.commit.as_deref()?;
        let to = self.commit.as_deref()?;
        (from != to && is_commit(from) && is_commit(to))
            .then(|| format!("{REPOSITORY}/compare/{from}...{to}"))
    }
}

/// One ring's recent builds, newest first (`ChannelTrack`).
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Track {
    pub ring: Ring,
    pub builds: Vec<Build>,
    pub is_followed: bool,
    #[serde(default)]
    pub release_url: Option<String>,
}

impl Track {
    /// The build this Mac runs, when it is on this track.
    pub fn installed(&self) -> Option<&Build> {
        self.builds.iter().find(|b| b.is_installed)
    }
}

/// A hex commit id of 7 to 40 digits, so a feed value never becomes another URL path.
pub fn is_commit(value: &str) -> bool {
    (7..=40).contains(&value.len()) && value.bytes().all(|b| b.is_ascii_hexdigit())
}

#[allow(
    clippy::cast_possible_truncation,
    reason = "floor(seconds / 86400) clamped to exact i64-representable f64 range"
)]
fn floor_days(seconds: f64) -> i64 {
    if !seconds.is_finite() {
        return 0;
    }
    (seconds / 86_400.0).floor().clamp(-9_007_199_254_740_992.0, 9_007_199_254_740_992.0) as i64
}

/// `YYYY-MM-DD` in UTC of `seconds` since 1970 (Howard Hinnant's civil-from-days).
pub fn day(seconds: f64) -> String {
    let days = floor_days(seconds);
    let z = days.saturating_add(719_468);
    let era = z.div_euclid(146_097);
    let doe = z.saturating_sub(era.saturating_mul(146_097));
    let yoe = doe
        .saturating_sub(doe.checked_div(1460).unwrap_or(0))
        .saturating_add(doe.checked_div(36_524).unwrap_or(0))
        .saturating_sub(doe.checked_div(146_096).unwrap_or(0))
        .checked_div(365)
        .unwrap_or(0);
    let doy = doe.saturating_sub(
        yoe.saturating_mul(365)
            .saturating_add(yoe.checked_div(4).unwrap_or(0))
            .saturating_sub(yoe.checked_div(100).unwrap_or(0)),
    );
    let mp = doy.saturating_mul(5).saturating_add(2).checked_div(153).unwrap_or(0);
    let d = doy
        .saturating_sub(mp.saturating_mul(153).saturating_add(2).checked_div(5).unwrap_or(0))
        .saturating_add(1);
    let m = if mp < 10 { mp.saturating_add(3) } else { mp.saturating_sub(9) };
    let y = yoe.saturating_add(era.saturating_mul(400)).saturating_add(i64::from(m <= 2));
    format!("{y:04}-{m:02}-{d:02}")
}

/// The feed's items the Nightly track lists that the notes index lacks: each one offered on
/// the Nightly ring or the followed one, whichever is faster, so the running build is never
/// missing from its own list.
pub fn nightly_feed_only<'a>(
    feed: &'a [FeedItem],
    index: &[IndexEntry],
    followed: Ring,
) -> Vec<&'a FeedItem> {
    let indexed: HashSet<&str> = index.iter().map(|e| e.build.as_str()).collect();
    let mut accepted = Ring::Nightly.accepted();
    accepted.extend(followed.accepted());
    let mut seen = HashSet::new();
    feed.iter()
        .filter(|item| {
            !item.version.is_empty()
                && !indexed.contains(item.version.as_str())
                && item.is_offered(&accepted)
                && seen.insert(item.version.as_str())
        })
        .collect()
}

/// What `channels.tracks` reads.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TracksInput {
    pub index: Vec<IndexEntry>,
    #[serde(default)]
    pub verdicts: HashMap<String, String>,
    #[serde(default)]
    pub pulled: Vec<Pulled>,
    pub installed_build: String,
    #[serde(default)]
    pub kept_builds: HashSet<String>,
    pub followed: Ring,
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

/// The tracks shown, one per ring, slowest first. The Nightly track is every build the feed
/// offers this Mac's ring plus the older builds the index lists, each with its verdict or
/// pull; Dev also takes the feed's builds the index lacks (a DEV app's tip feed has no notes
/// index); Stable and Canary list nothing until CI publishes them.
pub fn tracks(input: &TracksInput) -> Vec<Track> {
    let limit = usize::try_from(input.limit.max(0)).unwrap_or(0);
    let mut pulled: HashMap<&str, &Pulled> = HashMap::new();
    for p in &input.pulled {
        pulled.entry(p.build.as_str()).or_insert(p);
    }
    let health = |build: &str| {
        if pulled.contains_key(build) {
            Health::Pulled
        } else {
            Health::of_verdict(input.verdicts.get(build).map(String::as_str))
        }
    };
    let reason = |build: &str| pulled.get(build).map(|p| p.reason.clone());
    let mine = |build: &str| (build == input.installed_build, input.kept_builds.contains(build));
    let from_index = input.index.iter().take(limit).map(|entry| {
        let (is_installed, is_kept) = mine(&entry.build);
        Build {
            build: entry.build.clone(),
            short_version: entry.short_version.clone(),
            date: entry.date.clone(),
            commit: entry.head.clone(),
            health: health(&entry.build),
            pulled_reason: reason(&entry.build),
            is_installed,
            is_kept,
        }
    });
    let ahead = if input.tip_feed {
        Vec::new()
    } else {
        nightly_feed_only(&input.feed_items, &input.index, input.followed)
    };
    let ahead = ahead.into_iter().map(|item| {
        let (is_installed, is_kept) = mine(&item.version);
        Build {
            build: item.version.clone(),
            short_version: item.display(),
            date: item.day(),
            commit: None,
            health: health(&item.version),
            pulled_reason: reason(&item.version),
            is_installed,
            is_kept,
        }
    });
    let newest_first = |a: &Build, b: &Build| {
        if is_newer(&a.build, &b.build) {
            std::cmp::Ordering::Less
        } else if is_newer(&b.build, &a.build) {
            std::cmp::Ordering::Greater
        } else {
            std::cmp::Ordering::Equal
        }
    };
    let mut nightly: Vec<Build> = from_index.chain(ahead).collect();
    nightly.sort_by(newest_first);
    nightly.truncate(limit);
    let indexed: HashSet<&str> = input.index.iter().map(|e| e.build.as_str()).collect();
    let from_feed = input
        .feed_items
        .iter()
        .filter(|item| {
            !indexed.contains(item.version.as_str()) && !pulled.contains_key(item.version.as_str())
        })
        .map(|item| {
            let (is_installed, is_kept) = mine(&item.version);
            Build {
                build: item.version.clone(),
                short_version: item.display(),
                date: item.day(),
                is_installed,
                is_kept,
                ..Build::default()
            }
        });
    let mut dev: Vec<Build> = nightly.iter().cloned().chain(from_feed).collect();
    dev.sort_by(newest_first);
    dev.truncate(limit);
    Ring::ALL
        .iter()
        .map(|&ring| Track {
            ring,
            builds: match ring {
                Ring::Nightly => nightly.clone(),
                Ring::Dev => dev.clone(),
                Ring::Stable | Ring::Canary => Vec::new(),
            },
            is_followed: ring == input.followed,
            release_url: (ring == Ring::Nightly)
                .then(|| format!("{REPOSITORY}/releases/tag/nightly-next")),
        })
        .collect()
}

/// What picking a slower ring does to the running build (`RingReturn`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "way", rename_all = "camelCase")]
pub enum Way {
    /// The running build is on the ring, or the ring offers a newer one.
    None,
    /// Restart into the kept build at this index, the newest one on the ring.
    GoBack { index: usize },
    /// Nothing kept on the ring: the running build stays until the ring passes it.
    Waits,
}

/// The way back to a ring: none when the running build is on it (offered, or promoted and not
/// pulled) or the ring offers a newer build; else the newest kept build on the ring older than
/// the running one; else wait.
pub fn ring_return(
    installed: &str,
    offered: &[String],
    promoted: &HashSet<String>,
    pulled: &HashSet<String>,
    kept: &[String],
) -> Way {
    let on_ring: HashSet<&str> = offered
        .iter()
        .chain(promoted.iter())
        .map(String::as_str)
        .filter(|b| !pulled.contains(*b))
        .collect();
    if on_ring.contains(installed) {
        return Way::None;
    }
    if offered.iter().any(|v| super::appcast::is_older(installed, v)) {
        return Way::None;
    }
    kept.iter()
        .position(|b| on_ring.contains(b.as_str()) && super::appcast::is_older(b, installed))
        .map_or(Way::Waits, |index| Way::GoBack { index })
}

/// One PR of a build on the card.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct Pr {
    pub number: i64,
    pub title: String,
}

/// One change of a build's notes.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ChangeItem {
    #[serde(default)]
    pub pr: Option<i64>,
    #[serde(default)]
    pub title: String,
}

/// Every PR of the notes once, in their order; changes with no PR are left out.
pub fn pr_list(items: &[ChangeItem]) -> Vec<Pr> {
    let mut seen = HashSet::new();
    items
        .iter()
        .filter_map(|item| {
            let number = item.pr?;
            seen.insert(number).then(|| Pr { number, title: item.title.clone() })
        })
        .collect()
}

/// `String(format:)` for the card's strings: `%@`, `%lld`, `%d` in order, `%N$@` and
/// `%N$lld` by position, `%%` a percent sign.
pub fn format(template: &str, args: &[String]) -> String {
    let mut out = String::with_capacity(template.len());
    let mut next = 0usize;
    let mut rest = template;
    while let Some((head, tail)) = rest.split_once('%') {
        out.push_str(head);
        if let Some(after) = tail.strip_prefix('%') {
            out.push('%');
            rest = after;
            continue;
        }
        let digits: String = tail.chars().take_while(char::is_ascii_digit).collect();
        let (position, spec) = match tail.get(digits.len()..).and_then(|s| s.strip_prefix('$')) {
            Some(spec) if !digits.is_empty() => {
                (digits.parse::<usize>().ok().and_then(|n| n.checked_sub(1)), spec)
            }
            _ => (None, tail),
        };
        let Some(len) =
            ["@", "lld", "ld", "d"].iter().find(|s| spec.starts_with(**s)).map(|s| s.len())
        else {
            out.push('%');
            rest = tail;
            continue;
        };
        let at = position.unwrap_or_else(|| {
            let at = next;
            next = next.saturating_add(1);
            at
        });
        out.push_str(args.get(at).map(String::as_str).unwrap_or_default());
        rest = spec.get(len..).unwrap_or_default();
    }
    out.push_str(rest);
    out
}

/// The way back as the card's request names it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PageWay {
    /// none, goBack or waits.
    #[serde(default)]
    pub way: String,
    #[serde(default)]
    pub build: Option<String>,
    #[serde(default)]
    pub short_version: Option<String>,
}

/// What `channels.page` reads.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PageInput {
    pub tracks: Vec<Track>,
    #[serde(default)]
    pub prs: BTreeMap<String, Vec<Pr>>,
    #[serde(default = "nightly")]
    pub ring: Ring,
    #[serde(default)]
    pub way: PageWay,
    #[serde(default)]
    pub switches: bool,
    pub installed_version: String,
    /// The app's localized strings by name (see `page`).
    pub text: BTreeMap<String, String>,
}

fn nightly() -> Ring {
    Ring::Nightly
}

/// The Channels card (`cmux.settings.channels.state`). `text` names: title, installed (with
/// `%@`), you_are_here, following, kept, compare, commit, release, switch, empty, prs (with
/// `%lld`), goBack, goBackDetail, waits, ring.stable|nightly|canary|dev and
/// health.promoted|held|pulled; a missing name reads empty.
pub fn page(input: &PageInput) -> Value {
    let text = |key: &str| input.text.get(key).cloned().unwrap_or_default();
    let ring_title = |ring: Ring| text(&format!("ring.{}", ring.key()));
    let installed = input.tracks.iter().find_map(Track::installed);
    let labels: Map<String, Value> =
        ["you_are_here", "following", "kept", "compare", "commit", "release", "switch"]
            .iter()
            .map(|k| ((*k).to_owned(), json!(text(k))))
            .collect();
    let switch = match input.way.way.as_str() {
        "goBack" => json!({
            "ring": input.ring.key(),
            "build": input.way.build,
            "action": format(&text("goBack"), &[ring_title(input.ring)]),
            "detail": format(&text("goBackDetail"), &[input.way.short_version.clone().unwrap_or_default()]),
        }),
        "waits" => json!({
            "ring": input.ring.key(),
            "build": null,
            "action": null,
            "detail": format(&text("waits"), &[input.installed_version.clone(), ring_title(input.ring)]),
        }),
        _ => Value::Null,
    };
    let tracks: Vec<Value> = input
        .tracks
        .iter()
        .map(|track| {
            let builds: Vec<Value> = track
                .builds
                .iter()
                .map(|build| {
                    let prs = input.prs.get(&build.build);
                    let pr_rows: Vec<Value> = prs
                        .map(|list| {
                            list.iter()
                                .map(|p| json!({"number": p.number, "title": p.title, "url": format!("{REPOSITORY}/pull/{}", p.number)}))
                                .collect()
                        })
                        .unwrap_or_default();
                    let health_title = match build.health {
                        Health::Pending => Value::Null,
                        h => json!(text(&format!("health.{}", h.key()))),
                    };
                    json!({
                        "build": build.build,
                        "version": build.short_version,
                        "date": build.date,
                        "commit": build.commit.as_ref().map(|c| c.chars().take(8).collect::<String>()),
                        "commit_url": build.commit_url(),
                        "compare_url": build.compare_url(installed),
                        "health": build.health.key(),
                        "health_title": health_title,
                        "pulled_reason": build.pulled_reason,
                        "installed": build.is_installed,
                        "kept": build.is_kept,
                        "switch": input.switches && !build.is_installed && build.health != Health::Pulled,
                        "prs": pr_rows,
                        "prs_label": prs.map(|list| format(&text("prs"), &[list.len().to_string()])),
                    })
                })
                .collect();
            json!({
                "ring": track.ring.key(),
                "title": ring_title(track.ring),
                "followed": track.is_followed,
                "release_url": track.release_url,
                "empty": if track.builds.is_empty() { json!(text("empty")) } else { Value::Null },
                "builds": builds,
            })
        })
        .collect();
    json!({
        "title": text("title"),
        "installed": format(&text("installed"), std::slice::from_ref(&input.installed_version)),
        "switch": switch,
        "labels": labels,
        "tracks": tracks,
    })
}

/// One `channels.*` op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct FeedOnly {
        feed_items: Vec<FeedItem>,
        #[serde(default)]
        index: Vec<IndexEntry>,
        followed: Ring,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Return {
        installed_build: String,
        #[serde(default)]
        offered: Vec<String>,
        #[serde(default)]
        promoted: HashSet<String>,
        #[serde(default)]
        pulled: HashSet<String>,
        #[serde(default)]
        kept: Vec<String>,
    }
    #[derive(Deserialize)]
    struct Items {
        items: Vec<ChangeItem>,
    }
    match op {
        "channels.tracks" => Ok(json!(tracks(&de::<TracksInput>(request)?))),
        "channels.feed_only" => {
            let f: FeedOnly = de(request)?;
            let versions: Vec<&str> = nightly_feed_only(&f.feed_items, &f.index, f.followed)
                .iter()
                .map(|i| i.version.as_str())
                .collect();
            Ok(json!(versions))
        }
        "channels.ring_return" => {
            let r: Return = de(request)?;
            Ok(json!(ring_return(&r.installed_build, &r.offered, &r.promoted, &r.pulled, &r.kept)))
        }
        "channels.pr_list" => {
            let Items { items } = de(request)?;
            Ok(json!(pr_list(&items)))
        }
        "channels.page" => Ok(page(&de::<PageInput>(request)?)),
        _ => Err(OpError::Unknown),
    }
}

#[cfg(test)]
#[path = "channels_tests.rs"]
mod tests;
