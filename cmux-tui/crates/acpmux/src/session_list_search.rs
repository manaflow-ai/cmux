//! `_acpmux/sessions {query?, archived?}` (CHATS-SEARCH, capability `session-list-query-v1`): a
//! list read narrowed to the chats a person searched for, before it is paged, so a phone's Chats
//! search says "No Results" after one round trip instead of paging through every chat to find
//! none, and a match far down the list is on the first page.
//!
//! - `query`: every word of it (any case and order, `chats::search::Needle`) in the chat's title,
//!   last prompt, folder or harness, as the phone's own filter of the rows it held read them.
//! - `archived`: `true` only the chats archived on this machine (the `archived` tag), `false` only
//!   the others; absent, both.
//!
//! The list keeps its order (newest first) and its cursor: a search page's `nextCursor` reads the
//! next matches, and `fields` (`["sessionId"]`) makes a read of matching ids only.

use serde_json::Value;

use crate::chats::search::Needle;
use crate::hub::plan_build::ARCHIVED_TAG;
use crate::rpc::RpcError;
use crate::store::SessionMeta;

/// What a list read searches for: its words, its archived scope, or both.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ListSearch {
    needle: Option<Needle>,
    archived: Option<bool>,
}

impl ListSearch {
    /// The search `params` asks for; None when it asks for none (no `query` words, no `archived`).
    pub(crate) fn of(params: &Value) -> Result<Option<Self>, RpcError> {
        let needle = match params.get("query") {
            None | Some(Value::Null) => None,
            Some(Value::String(text)) if text.trim().is_empty() => None,
            Some(Value::String(text)) => {
                Some(Needle::parse(text).map_err(RpcError::invalid_params)?)
            }
            Some(_) => return Err(RpcError::invalid_params("query must be a string")),
        };
        let archived = match params.get("archived") {
            None | Some(Value::Null) => None,
            Some(Value::Bool(archived)) => Some(*archived),
            Some(_) => return Err(RpcError::invalid_params("archived must be a boolean")),
        };
        Ok((needle.is_some() || archived.is_some()).then_some(Self { needle, archived }))
    }

    /// Whether a chat with these fields is one the search finds.
    pub(crate) fn admits(
        &self,
        archived: bool,
        title: Option<&str>,
        last_prompt: Option<&str>,
        cwd: &str,
        harness: &str,
    ) -> bool {
        if self.archived.is_some_and(|wanted| wanted != archived) {
            return false;
        }
        let Some(needle) = &self.needle else { return true };
        // Joined by newlines: a word never holds whitespace (`Needle::parse`), so no word matches
        // across two fields, and `may_match` is exact for it.
        let text =
            [title.unwrap_or_default(), last_prompt.unwrap_or_default(), cwd, harness].join("\n");
        needle.may_match(&text)
    }

    /// [`Self::admits`] for a list row (a built summary, a peer's or an evicted chat's kept row).
    pub(crate) fn admits_summary(&self, summary: &Value) -> bool {
        let text = |key: &str| summary.get(key).and_then(Value::as_str);
        self.admits(
            summary_archived(summary, crate::store::now_ms()),
            text("title"),
            text("lastPrompt"),
            text("cwd").unwrap_or_default(),
            text("harness").unwrap_or_default(),
        )
    }

    /// [`Self::admits`] for this daemon's chat, from its metadata (no row built): an archive in
    /// force at `now` counts.
    pub(crate) fn admits_meta(&self, meta: &SessionMeta, now: u64) -> bool {
        // As [`summary_archived`] reads the row this chat lists as.
        let archived = meta.tags.get(ARCHIVED_TAG).is_some_and(|tag| {
            tag.expires_at.is_none_or(|at| at > now)
                && !tag.value.is_empty()
                && tag.value != "false"
        });
        self.admits(
            archived,
            meta.title.as_deref(),
            meta.last_prompt.as_deref(),
            &meta.cwd.to_string_lossy(),
            &meta.harness,
        )
    }
}

/// Whether a list row says its chat is archived at `now`, as [`ListSearch::admits_meta`] reads this
/// daemon's chats and the phone reads a row (`LiveAgentChats.listing`): an `archived` tag valued
/// anything but empty or `false` (a string, or a listed tag's `value`; `acpmux ls --archived` reads
/// it so too), and not past its `expires_at`; or `archived: true`.
pub(crate) fn summary_archived(summary: &Value, now: u64) -> bool {
    if summary.get("archived") == Some(&Value::Bool(true)) {
        return true;
    }
    let Some(tag) = summary.get("tags").and_then(|tags| tags.get(ARCHIVED_TAG)) else {
        return false;
    };
    let expired = tag.get("expires_at").and_then(Value::as_u64).is_some_and(|at| at <= now);
    let value = match tag {
        Value::Null => return false,
        Value::Bool(archived) => return *archived,
        Value::Object(_) => tag.get("value").and_then(Value::as_str),
        other => other.as_str(),
    };
    !expired && value.is_none_or(|value| !value.is_empty() && value != "false")
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "session_list_search_tests.rs"]
mod tests;
