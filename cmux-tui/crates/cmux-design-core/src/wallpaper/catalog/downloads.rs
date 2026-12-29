//! Art downloads (Swift `BackdropArtDownloads`): where a work that does not ship in the app is
//! fetched from, the file it is cached as, and whether the bytes that came are the ones the
//! manifest names. The app fetches, hashes (SHA-256) and writes; these rules decide.

use super::art;
use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Where the art lives on the web (`remoteBase`), each work as `<sha256>.avif`.
pub const REMOTE_BASE: &str = "https://files.cmux.com/cmux-art/";

/// The link a work's full image downloads from: `remoteBase` + `<sha256>.avif`
/// (BackdropArtDownloads.swift:17, :54).
pub fn remote_url(sha256: &str) -> String {
    format!("{REMOTE_BASE}{sha256}.avif")
}

/// The cache file's name for `id` (`file(named:)`, BackdropArtDownloads.swift:71-73): `<id>.avif`,
/// none for an empty id, one with a `/` or one that starts with a dot.
pub fn cache_name(id: &str) -> Option<String> {
    if id.is_empty() || id.contains('/') || id.starts_with('.') {
        return None;
    }
    Some(format!("{id}.avif"))
}

/// Whether a download is kept: its SHA-256 (lowercase hex, as `hex(_:)` writes it) equals the
/// manifest's, compared lowercased (BackdropArtDownloads.swift:60).
pub fn hash_matches(digest: &str, sha256: &str) -> bool {
    if digest.is_ascii() && sha256.is_ascii() {
        digest.eq_ignore_ascii_case(sha256)
    } else {
        digest.to_lowercase() == sha256.to_lowercase()
    }
}

/// What fetching one work takes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    /// The id the cache file is named for.
    pub id: String,
    /// The cache file's name in the backgrounds folder.
    pub file: String,
    /// The link to fetch.
    pub remote: String,
    /// The hash the bytes must have.
    pub sha256: String,
}

/// `file(id:sha256:)`'s plan (BackdropArtDownloads.swift:51-55): none when the id names no file.
pub fn plan(id: &str, sha256: &str) -> Option<Plan> {
    Some(Plan {
        id: id.to_string(),
        file: cache_name(id)?,
        remote: remote_url(sha256),
        sha256: sha256.to_string(),
    })
}

/// `file(for: art)` (BackdropArtDownloads.swift:45-47): a work's own id and manifest hash; a
/// retired id plans its replacement.
pub fn plan_for_art(id: &str) -> Option<Plan> {
    let work = art::named(id)?;
    plan(&work.id, &work.sha256)
}

/// Runs the download ops.
///
/// - `downloadPlan` `{id, sha256?}`: with `sha256`, that file and link (`file(id:sha256:)`);
///   without, the art work `id` names (`file(for:)`). Null when there is none.
/// - `downloadVerify` `{digest, sha256}`: whether bytes hashing to `digest` are kept.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "downloadPlan" => {
            #[derive(Deserialize)]
            struct R {
                id: String,
                sha256: Option<String>,
            }
            let r: R = parse(request)?;
            reply(&match r.sha256 {
                Some(sha) => plan(&r.id, &sha),
                None => plan_for_art(&r.id),
            })
        }
        "downloadVerify" => {
            #[derive(Deserialize)]
            struct R {
                digest: String,
                sha256: String,
            }
            let r: R = parse(request)?;
            reply(&hash_matches(&r.digest, &r.sha256))
        }
        _ => Err(OpError::Unknown),
    }
}
