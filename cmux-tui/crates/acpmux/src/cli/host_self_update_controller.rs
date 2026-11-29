//! The build controller's channel marker (schema `ci-channel/v1`): where a
//! self-update reads it, what it installs from, and when the R2 channel's newer
//! commit decides instead.

use super::{CHANNEL_MAX_BYTES, Channel, Fetch, lower_hex};
use serde::Deserialize;
use std::collections::BTreeMap;

/// The build controller a self-update asks first: its base URL (no trailing
/// `/`) and how it is read.
pub(crate) struct Controller<'a> {
    pub(crate) url: String,
    pub(crate) fetch: &'a dyn Fetch,
}

impl Controller<'_> {
    /// The base URL: `CMUX_CI_CONTROLLER`, else `controller` in the fleet
    /// client's `~/.local/share/cmux-fleet-client/client.json`. None when
    /// neither names an http(s) URL.
    pub(super) fn configured() -> Option<String> {
        let from_env = std::env::var("CMUX_CI_CONTROLLER").ok().filter(|v| !v.trim().is_empty());
        let url = from_env.or_else(|| {
            let file = dirs::home_dir()?.join(".local/share/cmux-fleet-client/client.json");
            let text = std::fs::read(file).ok()?;
            let client: serde_json::Value = serde_json::from_slice(&text).ok()?;
            client.get("controller")?.as_str().map(str::to_owned)
        })?;
        let url = url.trim().trim_end_matches('/').to_owned();
        (url.starts_with("http://") || url.starts_with("https://")).then_some(url)
    }

    fn marker_url(&self, channel: &str) -> String {
        format!("{}/v1/channels/{channel}", self.url)
    }

    fn artifact_url(&self, sha: &str) -> String {
        format!("{}/v1/artifacts/sha256:{sha}/url", self.url)
    }

    /// The channel's marker, when it is on and has an acpmux build for
    /// `target`; else why it is not used.
    pub(super) async fn marker(&self, channel: &str, target: &str) -> Result<Marker, String> {
        let url = self.marker_url(channel);
        let body = self
            .fetch
            .get(&url, CHANNEL_MAX_BYTES)
            .await
            .map_err(|e| format!("reading the controller's marker ({url}): {e}"))?;
        let marker = Marker::parse(&body, channel, target)
            .map_err(|e| format!("the controller's marker ({url}): {e}"))?;
        Ok(marker)
    }

    /// The presigned URL of the binary whose sha256 is `sha`.
    pub(super) async fn binary_url(&self, sha: &str) -> Result<String, String> {
        let url = self.artifact_url(sha);
        let body = self
            .fetch
            .get(&url, CHANNEL_MAX_BYTES)
            .await
            .map_err(|e| format!("asking the controller for the binary ({url}): {e}"))?;
        let answer: ArtifactUrl = serde_json::from_slice(&body)
            .map_err(|e| format!("the controller's answer ({url}) is not an artifact URL: {e}"))?;
        if answer.sha256 != format!("sha256:{sha}") {
            return Err(format!("the controller ({url}) answered for {}", answer.sha256));
        }
        if !answer.url.starts_with("https://") {
            return Err(format!("the controller ({url}) gave a URL that is not https"));
        }
        Ok(answer.url)
    }
}

/// `{controller}/v1/artifacts/sha256:<hex>/url`'s answer.
#[derive(Deserialize)]
struct ArtifactUrl {
    url: String,
    sha256: String,
}

/// The build controller's channel marker (schema `ci-channel/v1`), the
/// fields a self-update reads.
#[derive(Debug, Deserialize)]
struct MarkerFile {
    schema: String,
    channel: String,
    commit: String,
    /// `on` is installed from; `report` (the controller tests and builds but
    /// GitHub Actions' channel still decides) and anything else is not.
    #[serde(default)]
    mode: String,
    /// sha256s by binary, then by target: `"sha256:<hex>"`.
    #[serde(default)]
    binaries: BTreeMap<String, BTreeMap<String, String>>,
    /// The commit's committer time (RFC 3339); missing in markers from before the field.
    #[serde(default)]
    committed_at: Option<String>,
}

/// A marker a self-update installs from.
#[derive(Debug)]
pub(crate) struct Marker {
    pub(super) commit: String,
    pub(super) sha256: String,
    committed_at: Option<String>,
}

/// An RFC 3339 committer time, `None` when absent or unreadable.
fn committed_time(at: Option<&str>) -> Option<chrono::DateTime<chrono::FixedOffset>> {
    at.and_then(|at| chrono::DateTime::parse_from_rfc3339(at).ok())
}

/// Why the controller's `marker` is passed over for the channel `feed` (when it was read): the
/// marker names a revoked build, or the channel's build is the newer one. None takes the marker.
pub(super) fn marker_skip(
    feed: Option<&Channel>,
    marker: &Marker,
    target: &str,
    installed: Option<&[u8]>,
) -> Option<String> {
    let feed = feed?;
    if let Some(why) = feed.revokes(&marker.sha256, Some(marker.commit.as_str())) {
        return Some(format!("the marker names a revoked build ({why})"));
    }
    newer_than_marker(feed, marker, target, installed)
}

/// Why the R2 channel decides over a marker that is on: both name their commit's committer
/// time, the channel's is later, and it has this host's build. feat-cmux-next lands by squash
/// merge, so a later committer time is a later commit on the branch. On 2026-11-29 the
/// controller's marker stood 5 hours behind the channel and lane hosts kept its build, 17853 s
/// behind the branch: a marker that stopped moving must cost nothing. A channel time that is
/// absent or does not parse keeps the marker-first pick.
///
/// A marker with no time of its own (one written before the field, as the stalled marker of
/// 2026-11-29 10:46Z was: R2 on cba2b29cf5 of 09:00Z carried the fix every lane host waited for,
/// the marker still named 2f4e03e499 of 22:48Z the day before with no `committed_at`, and every
/// host kept a build older than R2's as `newerInstalled`) is judged by the `installed` binary's
/// commit stamp instead: the channel decides when it is newer than what this host runs. The
/// marker's build is never newer than an installed build it cannot replace, so this never takes
/// a host back; nothing installed or no stamp keeps the marker-first pick.
pub(super) fn newer_than_marker(
    feed: &Channel,
    marker: &Marker,
    target: &str,
    installed: Option<&[u8]>,
) -> Option<String> {
    if feed.commit == marker.commit || feed.sha256_for(target).is_err() {
        return None;
    }
    let ours = committed_time(feed.committed_at.as_deref())?;
    if let Some(theirs) = committed_time(marker.committed_at.as_deref()) {
        return (ours > theirs).then(|| {
            format!(
                "the R2 channel's commit {} ({ours}) is newer than the marker's {} ({theirs})",
                short(&feed.commit),
                short(&marker.commit)
            )
        });
    }
    let stamp = crate::daemon::start_exe::embedded_commit_time(installed?).filter(|t| *t > 0)?;
    let runs = chrono::DateTime::from_timestamp(i64::try_from(stamp).ok()?, 0)?;
    (ours.timestamp() > runs.timestamp()).then(|| {
        format!(
            "the marker {} names no commit time and the R2 channel's commit {} ({ours}) is newer than the installed build's ({})",
            short(&marker.commit),
            short(&feed.commit),
            runs.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
        )
    })
}

fn short(commit: &str) -> &str {
    commit.get(..12).unwrap_or(commit)
}

impl Marker {
    fn parse(body: &[u8], channel: &str, target: &str) -> Result<Marker, String> {
        let file: MarkerFile =
            serde_json::from_slice(body).map_err(|e| format!("not a marker: {e}"))?;
        if file.schema != "ci-channel/v1" {
            return Err(format!("schema {:?}, not ci-channel/v1", file.schema));
        }
        if file.channel != channel {
            return Err(format!("it is for channel {:?}, not {channel}", file.channel));
        }
        if file.mode != "on" {
            return Err(format!("its mode is {:?}, not \"on\"", file.mode));
        }
        if !lower_hex(&file.commit, 40) {
            return Err("it names no commit".to_owned());
        }
        let sha = file
            .binaries
            .get("acpmux")
            .and_then(|targets| targets.get(target))
            .ok_or_else(|| format!("it has no acpmux build for {target}"))?;
        let sha = sha
            .strip_prefix("sha256:")
            .filter(|hex| lower_hex(hex, 64))
            .ok_or_else(|| format!("its sha256 for {target} is not a sha256"))?;
        Ok(Marker { commit: file.commit, sha256: sha.to_owned(), committed_at: file.committed_at })
    }
}
