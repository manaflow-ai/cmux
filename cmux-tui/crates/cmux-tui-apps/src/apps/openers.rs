//! Link handlers (`cmux.opener/1`): a link the person clicks goes to the
//! installed app whose opener matches it, before cmux opens it itself.
//!
//! An app declares the links it takes on its implementation:
//! `options.urls` holds URL patterns where `*` is any run of characters
//! (`https://jira.example/browse/*`), and `schemes` takes every link of a
//! scheme (`jira`). The match is case-insensitive. When several apps match,
//! the most specific pattern wins: the one with the most literal
//! characters; a scheme alone counts as no literal text. A tie goes to the
//! lowest app id, so the choice never depends on install order.
//!
//! Only installed, enabled and visible apps with a script are asked. The
//! lookup reads the supervisor's catalog on every click, so a saved
//! manifest (`local_reload.rs`, which emits `apps-changed`) changes where
//! links go with no relaunch. The opener's export runs on the `apps-run`
//! path (`runs.rs`) with `{url}`; `apps-open-link` answers
//! `{handled: true, app}`, or `{handled: false}` (with `app` and `error`
//! when the opener failed) so the caller opens the link the usual way.

use serde_json::{Value, json};

use super::mirror::Origin;
use super::supervisor::{HostKey, Inner, Out, Responder, Supervisor};

pub(super) const INTERFACE: &str = "cmux.opener/1";

fn lowercase_cow(text: &str) -> std::borrow::Cow<'_, str> {
    if text.bytes().all(|b| b.is_ascii() && !b.is_ascii_uppercase()) {
        std::borrow::Cow::Borrowed(text)
    } else {
        std::borrow::Cow::Owned(text.to_lowercase())
    }
}

#[cfg(test)]
fn pattern_score(pattern: &str, text: &str) -> Option<usize> {
    let lower = lowercase_cow(text);
    pattern_score_lower(pattern, &lower)
}

/// How specific a match of `pattern` on already-lowercased `text_lower` is
/// (its literal characters), or `None` when it does not match. `*` matches any
/// run of characters.
fn pattern_score_lower(pattern: &str, text_lower: &str) -> Option<usize> {
    let pattern = lowercase_cow(pattern);
    let mut parts = pattern.split('*');
    let mut rest = text_lower.strip_prefix(parts.next().unwrap_or_default())?;
    let mut prev = match parts.next() {
        None => {
            if !rest.is_empty() {
                return None;
            }
            return Some(pattern.chars().count());
        }
        Some(next) => next,
    };
    for next in parts {
        rest = rest.split_once(prev)?.1;
        prev = next;
    }
    if !rest.ends_with(prev) {
        return None;
    }
    Some(pattern.chars().filter(|c| *c != '*').count())
}

#[cfg(test)]
fn implementation_score(entry: &Value, url: &str) -> Option<usize> {
    let lower = lowercase_cow(url);
    implementation_score_lower(entry, url, &lower)
}

/// The score of an opener implementation for `url`: its best URL pattern,
/// else 0 when its `schemes` list the link's scheme.
fn implementation_score_lower(entry: &Value, url: &str, url_lower: &str) -> Option<usize> {
    let by_pattern = entry
        .pointer("/options/urls")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter_map(|pattern| pattern_score_lower(pattern, url_lower))
        .max();
    if by_pattern.is_some() {
        return by_pattern;
    }
    let (scheme, _) = url.split_once(':')?;
    entry
        .get("schemes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .any(|s| {
            s.len() == scheme.len()
                && s.bytes().zip(scheme.bytes()).all(|(sb, ub)| sb == ub.to_ascii_lowercase())
        })
        .then_some(0)
}

/// The opener for `url` as `(app, export)`: the most specific match among
/// installed, enabled, visible apps with a script, ties to the lowest id.
pub(super) fn opener_locked(inner: &Inner, url: &str) -> Option<(String, String)> {
    let url_lower = lowercase_cow(url);
    inner
        .mirror
        .apps
        .iter()
        .filter(|(_, record)| record.installed && record.enabled && !record.hidden)
        .filter_map(|(app, _)| {
            let package = inner.catalog.packages.get(app).filter(|p| p.has_runtime())?;
            let entry = package.manifest.get("implements")?.get(INTERFACE)?;
            let export = entry.get("export")?.as_str()?.to_string();
            Some((implementation_score_lower(entry, url, &url_lower)?, app.clone(), export))
        })
        .min_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)))
        .map(|(_, app, export)| (app, export))
}

impl Supervisor {
    /// The app and export a click on `url` goes to now, if any (tests read the choice without running it).
    #[cfg(test)]
    pub(super) fn opener_for(&self, url: &str) -> Option<(String, String)> {
        let inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        opener_locked(&inner, url)
    }

    /// `apps-open-link`: runs the matching opener's export with `{url}` on
    /// the `apps-run` path. Answers `{handled: false}` at once when no app
    /// takes the link, safe mode is on or there is no app host.
    pub fn open_link(&self, url: String, _origin: Origin, respond: Responder) {
        let outs = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            match opener_locked(&inner, &url) {
                Some((app, export))
                    if !super::safe_mode_bisect::held_off(&inner, &app)
                        && self.config.host_binary.is_some() =>
                {
                    let answered = app.clone();
                    let respond: Responder = Box::new(move |result| {
                        respond(Ok(match result {
                            Ok(_) => json!({ "handled": true, "app": answered }),
                            Err(error) => {
                                json!({ "handled": false, "app": answered, "error": error.message })
                            }
                        }));
                    });
                    let key = HostKey { app, preview: false };
                    self.start_run_locked(
                        &mut inner,
                        &key,
                        export,
                        json!({ "url": url }),
                        None,
                        respond,
                    )
                }
                _ => vec![Out::Respond(respond, Ok(json!({ "handled": false })))],
            }
        };
        self.emit(outs);
    }
}

#[cfg(test)]
#[path = "openers_tests.rs"]
mod tests;
