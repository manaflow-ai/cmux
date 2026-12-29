//! Pure diff-comment file, thread, and GitHub review-mapping models.

use crate::resource::ResourceError;
use cmux_tui_util::sort::SliceSortErased as _;
use serde::{Deserialize, Serialize};
use serde_json::json;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

pub const MAX_ID_LENGTH: usize = 128;

fn now_rfc3339() -> String {
    time::OffsetDateTime::now_utc()
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap_or_else(|_| "1970-01-01T00:00:00Z".to_string())
}

pub const MAX_COMMENT_BYTES: usize = 64 * 1024;
pub const MAX_COMMENTS: usize = 500;

pub fn hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = vec![0u8; bytes.len().saturating_mul(2)];
    for (pair, &byte) in out.chunks_exact_mut(2).zip(bytes) {
        if let [hi, lo] = pair {
            *hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
            *lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    String::from_utf8(out).unwrap_or_default()
}

pub mod chase {
    pub const FIELDS: [&str; 7] =
        ["sentTo", "sentAtMs", "agentRepliesAtSend", "chases", "chasedAtMs", "stalled", "sentBy"];
}

pub mod github;
pub mod thread;

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct File {
    pub root: String,
    pub comments: Vec<Map<String, Value>>,
    /// The pull request a review worktree's comments go to, when
    /// `git.review.start` made the worktree: `{url, repo, number, title,
    /// head, base}`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review: Option<Value>,
}

impl File {
    pub fn root(&self) -> &str {
        &self.root
    }

    pub fn position(&self, id: &str) -> Option<usize> {
        self.comments
            .iter()
            .position(|comment| comment.get("id").and_then(Value::as_str) == Some(id))
    }

    /// Oldest first: by `createdAt` (RFC 3339 UTC, which sorts as text),
    /// then insertion order.
    pub fn sorted(&self) -> Vec<&Map<String, Value>> {
        let mut comments: Vec<_> = self.comments.iter().collect();
        comments.sort_by_erased(|left, right| {
            let created = |comment: &Map<String, Value>| {
                comment.get("createdAt").and_then(Value::as_str).unwrap_or_default().to_string()
            };
            created(left).cmp(&created(right))
        });
        comments
    }
}

/// Stamps and stores `comment`: an edit of the comment its `id` names, or a
/// new one. Returns `{comment}`.
pub fn save(
    file: &mut File,
    root: &str,
    key: &str,
    mut comment: Map<String, Value>,
) -> Result<(Value, bool), ResourceError> {
    const OPERATION: &str = "diff.comments.save";
    let now = now_rfc3339();
    let given = comment.get("id").and_then(Value::as_str).map(str::to_string);
    let existing = given.as_deref().and_then(|id| file.position(id));
    let id = match (existing, given) {
        (Some(_), Some(id)) => id,
        (None, Some(id)) if well_formed_id(&id) => id,
        // A new id from the key and root: a retry after a crash between the
        // file write and the ledger commit edits the same comment again.
        _ => new_id(root, key),
    };
    let existing = existing.or_else(|| file.position(&id));
    // The thread (replies, resolved, what the agent read) is the daemon's.
    thread::keep_thread(existing.and_then(|index| file.comments.get(index)), &mut comment);
    let created = existing
        .and_then(|index| file.comments.get(index)?.get("createdAt").cloned())
        .filter(Value::is_string)
        .unwrap_or_else(|| Value::String(now.clone()));
    comment.insert("id".into(), Value::String(id));
    comment.insert("createdAt".into(), created);
    comment.insert("updatedAt".into(), Value::String(now));
    let bytes = crate::json_bytes::object_bytes(&comment);
    if bytes > MAX_COMMENT_BYTES {
        return Err(ResourceError::validation_invalid(
            Some("comment"),
            format!("comment_too_large: a comment is at most {MAX_COMMENT_BYTES} bytes"),
        ));
    }
    match existing {
        Some(index) => {
            if let Some(slot) = file.comments.get_mut(index) {
                *slot = comment.clone();
            }
        }
        None if file.comments.len() >= MAX_COMMENTS => {
            let message = format!("this root already keeps {MAX_COMMENTS} comments");
            let extra = json!({"message": message, "maximum": MAX_COMMENTS});
            return Err(ResourceError::operation_failed(OPERATION, "too_many_comments", extra));
        }
        None => file.comments.push(comment.clone()),
    }
    Ok((json!({"comment": comment}), true))
}

/// Removes the comments `ids` names; unknown ids are ignored. A comment
/// `versions` names stays unless its `updatedAt` is still that version, so
/// an edit saved after the caller read it is never removed. Returns
/// `{deleted, ids}`: the count and the ids removed.
pub fn delete(file: &mut File, ids: &[String], versions: &Map<String, Value>) -> (Value, bool) {
    let mut removed = Vec::new();
    file.comments.retain(|comment| {
        let Some(id) = comment.get("id").and_then(Value::as_str) else { return true };
        if !ids.iter().any(|x| x == id) {
            return true;
        }
        if versions.get(id).is_some_and(|version| comment.get("updatedAt") != Some(version)) {
            return true;
        }
        removed.push(id.to_string());
        false
    });
    (json!({"deleted": removed.len(), "ids": removed}), !removed.is_empty())
}

pub fn well_formed_id(id: &str) -> bool {
    (1..=MAX_ID_LENGTH).contains(&id.len()) && id.bytes().all(|byte| byte.is_ascii_graphic())
}

pub fn new_id(root: &str, key: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut hasher = Sha256::new();
    hasher.update(b"diff-comment\0");
    hasher.update(root.as_bytes());
    hasher.update(b"\0");
    hasher.update(key.as_bytes());
    let digest = hasher.finalize();
    let mut out = vec![0u8; 35];
    if let Some(prefix) = out.get_mut(..3) {
        prefix.copy_from_slice(b"dc_");
    }
    if let Some(hex_dst) = out.get_mut(3..) {
        for (pair, &byte) in hex_dst.chunks_exact_mut(2).zip(digest.iter().take(16)) {
            if let [hi, lo] = pair {
                *hi = HEX.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
                *lo = HEX.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
            }
        }
    }
    String::from_utf8(out).unwrap_or_default()
}
