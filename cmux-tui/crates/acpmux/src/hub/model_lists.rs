//! Part of `Hub`; see `hub/mod.rs`. Every harness's model lists in one tagged cache
//! (`cmux_tag_cache::TagCache`, hq#13932): the ACP lists agents report or a probe reads
//! (`model_probe.rs`) and the live lists of Claude Code's and Codex's own CLIs (`live_models.rs`).
//!
//! Each list is keyed by its harness profile and tagged by what it was read from: the profile
//! (`ListTag::Profile`), the program a live list came from (`ListTag::Binary`, its real path, size
//! and modification time), and whether it came from disk (`ListTag::Disk`). A refresh never
//! clears a list. The picker's Refresh models invalidates `ListTag::Every`, a profile changed by a
//! config reload invalidates its `Profile` (and drops its ACP list, never served under another
//! profile), a CLI that changed on disk invalidates its `Binary`: each is one write, and every
//! list it covers turns stale. A stale list is still served, so a picker opened meanwhile draws
//! it at once and never waits on a probe; the probe that answers writes the fresh one
//! (stale-while-revalidate). A probe takes a [`Stamp`] before it reads, so an invalidation that
//! lands while it runs leaves what it read stale.

use crate::harness_health::agent_files::AuthFingerprint;
use crate::live_models::{AcpModelList, CacheKey, LiveModel};
use cmux_tag_cache::{Lookup, Stamp, TagCache};
use std::collections::HashSet;
use std::sync::{Mutex, MutexGuard, PoisonError};

/// Far more than any machine's harness profiles: one ACP and one live list each.
const LIST_ENTRIES: usize = 512;

/// Which list of a harness.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum ListKey {
    /// What the agent reports in `session/new` (ACP) or a session's config options.
    Acp(String),
    /// The CLI's own list (`live_models`).
    Live(String),
}

/// What a list was read from (module docs).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) enum ListTag {
    /// Every list: the picker's Refresh models (`refresh_models`).
    Every,
    /// A harness profile, by name: a config reload changed it.
    Profile(String),
    /// The program a live list was read from: the CLI was updated.
    Binary(CacheKey),
    /// A list a restarted daemon read from disk: stale from the start, so its probe still runs.
    Disk,
}

#[derive(Debug, Clone)]
enum Listed {
    Acp(AcpModelList),
    Live { models: Vec<LiveModel>, binary: Option<CacheKey> },
}

/// The binary and sign-in state of one ACP harness.
pub(super) type AcpFingerprint = (Option<CacheKey>, Option<AuthFingerprint>);

/// The cache: see the module docs.
pub(crate) struct ModelLists {
    lists: Mutex<TagCache<ListKey, Listed, ListTag>>,
    /// Per harness, the program identity a changed-binary probe last ran for
    /// ([`ModelLists::claim_binary_change`]): a CLI whose probe fails after an update is probed
    /// once for that update, not on every read.
    binary_probes: Mutex<std::collections::HashMap<String, Option<CacheKey>>>,
    /// Per ACP harness, the `(binary, auth)` state a change-triggered probe last ran for
    /// ([`ModelLists::claim_acp_change`]): probed once per upgrade or sign-in change.
    acp_change_probes: Mutex<std::collections::HashMap<String, AcpFingerprint>>,
    /// Ollama harnesses last seen not signed in ([`ModelLists::claim_ollama_sign_in`]).
    ollama_signed_out: Mutex<HashSet<String>>,
    /// Harnesses already logged for a fallback that would replace a model option list.
    logged_fallbacks: Mutex<HashSet<String>>,
}

impl Default for ModelLists {
    fn default() -> Self {
        Self {
            lists: Mutex::new(TagCache::new(LIST_ENTRIES)),
            binary_probes: Mutex::default(),
            acp_change_probes: Mutex::default(),
            ollama_signed_out: Mutex::default(),
            logged_fallbacks: Mutex::default(),
        }
    }
}

/// Whether a lookup found a list, and whether it is fresh.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Freshness {
    Fresh,
    Stale,
    Missing,
}

pub(super) struct AcpListUpdate {
    pub(super) changed: bool,
    pub(super) upgraded: bool,
}

fn freshness<V>(lookup: &Lookup<'_, V>) -> Freshness {
    match lookup {
        Lookup::Fresh(_) => Freshness::Fresh,
        Lookup::Stale(_) => Freshness::Stale,
        Lookup::Miss => Freshness::Missing,
    }
}

impl ModelLists {
    fn lock(&self) -> MutexGuard<'_, TagCache<ListKey, Listed, ListTag>> {
        self.lists.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The live list of `harness` was read from `read_from`, and its program is `current` now.
    /// When they differ, the list's program tag is invalidated (it turns stale) and true is
    /// returned once per `current`, so the caller probes it once for this update.
    pub(crate) fn claim_binary_change(
        &self,
        harness: &str,
        read_from: &CacheKey,
        current: Option<CacheKey>,
    ) -> bool {
        if current.as_ref() == Some(read_from) {
            return false;
        }
        self.invalidate(ListTag::Binary(read_from.clone()));
        let mut probes = self.binary_probes.lock().unwrap_or_else(PoisonError::into_inner);
        probes.insert(harness.to_owned(), current.clone()) != Some(current)
    }

    /// Whether `harness` signed in since it was last seen not signed in: true once per sign-in.
    /// Ollama lists its local models signed out too, so having a list does not say that the cloud
    /// models a sign-in adds are in it.
    pub(crate) fn claim_ollama_sign_in(&self, harness: &str, signed_in: bool) -> bool {
        let mut out = self.ollama_signed_out.lock().unwrap_or_else(PoisonError::into_inner);
        if signed_in {
            return out.remove(harness);
        }
        out.insert(harness.to_owned());
        false
    }

    /// The ACP list of `harness` was read under `(read_binary, read_auth)`, and the current on-disk
    /// state is `(current_binary, current_auth)`. When either tracked dimension changed, the list
    /// turns stale (still served while revalidating) and `true` is returned once per new state.
    pub(crate) fn claim_acp_change(
        &self,
        harness: &str,
        read_binary: Option<&CacheKey>,
        current_binary: Option<CacheKey>,
        read_auth: Option<&AuthFingerprint>,
        current_auth: Option<AuthFingerprint>,
    ) -> bool {
        let binary_changed = read_binary.is_some() && current_binary.as_ref() != read_binary;
        let auth_changed = read_auth.is_some() && current_auth.as_ref() != read_auth;
        if !binary_changed && !auth_changed {
            return false;
        }
        if let Some(bin) = read_binary.filter(|_| binary_changed) {
            self.invalidate(ListTag::Binary(bin.clone()));
        }
        if auth_changed {
            self.invalidate(ListTag::Profile(harness.to_owned()));
        }
        let state = (current_binary, current_auth);
        let mut probes = self.acp_change_probes.lock().unwrap_or_else(PoisonError::into_inner);
        probes.insert(harness.to_owned(), state.clone()) != Some(state)
    }

    /// The clock now: a probe takes it before it reads, then writes at it.
    pub(crate) fn stamp(&self) -> Stamp {
        self.lock().stamp()
    }

    /// Marks every list `tag` covers stale: one write, however many are cached.
    pub(crate) fn invalidate(&self, tag: ListTag) {
        self.lock().invalidate(tag);
    }

    /// A config reload changed or removed the profile `harness`: its ACP list, read under the old
    /// profile, is never served under the new one (as `AcpCache` keys its disk copy by profile),
    /// and its live list turns stale until the reload's probe answers.
    pub(crate) fn profile_changed(&self, harness: &str) {
        let mut cache = self.lock();
        cache.remove(&ListKey::Acp(harness.to_owned()));
        cache.invalidate(ListTag::Profile(harness.to_owned()));
        self.logged_fallbacks.lock().unwrap_or_else(PoisonError::into_inner).remove(harness);
    }

    /// The ACP list of `harness`, fresh or stale.
    pub(crate) fn acp(&self, harness: &str) -> Option<Vec<(String, String)>> {
        match self.lock().get(&ListKey::Acp(harness.to_owned())).value() {
            Some(Listed::Acp(list)) => Some(list.models.clone()),
            _ => None,
        }
    }

    pub(super) fn acp_list(&self, harness: &str) -> Option<AcpModelList> {
        match self.lock().get(&ListKey::Acp(harness.to_owned())).value() {
            Some(Listed::Acp(list)) => Some(list.clone()),
            _ => None,
        }
    }

    /// The `(binary, auth)` fingerprint the ACP list of `harness` was read under, when it has a list.
    pub(super) fn acp_fingerprint(&self, harness: &str) -> Option<AcpFingerprint> {
        match self.lock().get(&ListKey::Acp(harness.to_owned())).value() {
            Some(Listed::Acp(list)) => Some((list.binary.clone(), list.auth.clone())),
            _ => None,
        }
    }

    /// Whether `harness` has an ACP list, and whether a probe has confirmed it since its tags
    /// last changed.
    pub(crate) fn acp_freshness(&self, harness: &str) -> Freshness {
        freshness(&self.lock().get(&ListKey::Acp(harness.to_owned())))
    }

    /// Writes the ACP list `harness` reported, read since `written`. True when it differs from
    /// the list served before (none, the disk copy, an earlier report).
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn put_acp(
        &self,
        harness: &str,
        list: Vec<(String, String)>,
        written: Stamp,
    ) -> bool {
        let reported = list.len();
        self.put_acp_with(
            harness,
            AcpModelList { models: list, ..Default::default() },
            None,
            reported,
            true,
            written,
        )
        .is_some_and(|update| update.changed)
    }

    /// Writes an ACP answer at the clock it was requested. Chats inherit the kept fingerprint
    /// under this lock. Returns no update if rejected.
    pub(super) fn put_acp_with(
        &self,
        harness: &str,
        mut list: AcpModelList,
        fingerprint: Option<AcpFingerprint>,
        reported: usize,
        replace_efforts: bool,
        written: Stamp,
    ) -> Option<AcpListUpdate> {
        let key = ListKey::Acp(harness.to_owned());
        let mut cache = self.lock();
        let old = match cache.get(&key).value() {
            Some(Listed::Acp(list)) => Some(list),
            _ => None,
        };
        if let Some((binary, auth)) = fingerprint {
            list.binary = binary;
            list.auth = auth;
        } else if let Some(old) = old {
            list.binary = old.binary.clone();
            list.auth = old.auth.clone();
        }
        let kept_model_option = old.is_some_and(|old| old.from_model_option);
        // A session that failed to load its model can still list `availableModels`.
        // Keep the model option's list while the binary and sign-in state match.
        if !list.from_model_option
            && let Some(old) = old.filter(|old| {
                old.from_model_option && old.binary == list.binary && old.auth == list.auth
            })
        {
            let kept = old.models.len();
            let first_refusal = self
                .logged_fallbacks
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(harness.to_owned());
            drop(cache);
            if first_refusal {
                tracing::warn!(agent = %harness, reported, kept, "kept ACP model list over availableModels fallback");
            }
            return None;
        }
        // Only a report that lists `availableModels` says what the levels are: a resumed chat's
        // answer without them keeps the known ones as they are, so a full report and a resumed
        // one never swap a model's levels back and forth. It still adds the levels of a model the
        // kept list has none for, and a report from another binary (the harness was updated)
        // says them itself: the kept ones only fill in what it did not report. Replacing them
        // whole left an updated Antigravity's new levels unseen until a restart (Leo, 2026-12-10:
        // "it seemed to cache a previous version of the agy harness and didnt show reasoning
        // levels").
        if let Some(old) = old {
            // A report that named no Speed switch (a resumed chat's answer without
            // `availableModels`) keeps the marks the last full one gave (`meta_fast.rs`).
            if list.fast.is_empty() {
                list.fast = old.fast.clone();
            }
            if !replace_efforts {
                list.efforts = merge_efforts(&old.efforts, list.efforts, old.binary == list.binary);
            } else if old.binary == list.binary {
                // `availableModels` can omit level suffixes for models whose levels were learned
                // via `option_efforts` on another session of the same binary (e.g. `gemini-pro-agent`).
                // Keep previously learned levels for models still listed when the new report named none.
                let listed: HashSet<&str> = list.models.iter().map(|(id, _)| id.as_str()).collect();
                for (model, levels) in &old.efforts {
                    if !levels.is_empty()
                        && listed.contains(model.as_str())
                        && list.efforts.get(model).is_none_or(Vec::is_empty)
                    {
                        list.efforts.insert(model.clone(), levels.clone());
                    }
                }
            }
        }
        let changed = old.is_none_or(|old| {
            old.models != list.models || old.efforts != list.efforts || old.fast != list.fast
        });
        let upgraded = list.from_model_option && !kept_model_option;
        let tags = tags(harness, list.binary.clone());
        cache.insert_at(key, Listed::Acp(list), tags, written);
        Some(AcpListUpdate { changed, upgraded })
    }

    /// Serves `lists` read from disk (`AcpCache`) for each harness with no list yet, stale.
    /// The harnesses served.
    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn serve_acp_from_disk(
        &self,
        lists: impl IntoIterator<Item = (String, Vec<(String, String)>)>,
    ) -> Vec<String> {
        self.serve_acp_from_disk_with(
            lists.into_iter().map(|(h, models)| (h, AcpModelList { models, ..Default::default() })),
        )
    }

    /// Serves `lists` read from disk (`AcpCache`) for each harness with no list yet, stale.
    pub(super) fn serve_acp_from_disk_with(
        &self,
        lists: impl IntoIterator<Item = (String, AcpModelList)>,
    ) -> Vec<String> {
        let mut cache = self.lock();
        let mut served = Vec::new();
        for (harness, list) in lists {
            let key = ListKey::Acp(harness.clone());
            if !matches!(cache.get(&key), Lookup::Miss) {
                continue;
            }
            let mut tags = tags(&harness, list.binary.clone());
            tags.push(ListTag::Disk);
            cache.insert(key, Listed::Acp(list), tags);
            served.push(harness);
        }
        if !served.is_empty() {
            cache.invalidate(ListTag::Disk);
        }
        served
    }

    /// The live list of `harness`, fresh or stale.
    pub(crate) fn live(&self, harness: &str) -> Option<Vec<LiveModel>> {
        match self.lock().get(&ListKey::Live(harness.to_owned())).value() {
            Some(Listed::Live { models, .. }) => Some(models.clone()),
            _ => None,
        }
    }

    /// Whether `harness` has a live list, and whether it is fresh.
    #[cfg(test)]
    pub(crate) fn live_freshness(&self, harness: &str) -> Freshness {
        freshness(&self.lock().get(&ListKey::Live(harness.to_owned())))
    }

    /// The program identity the live list of `harness` was read under, when it has a list.
    pub(crate) fn live_binary(&self, harness: &str) -> Option<Option<CacheKey>> {
        match self.lock().get(&ListKey::Live(harness.to_owned())).value() {
            Some(Listed::Live { binary, .. }) => Some(binary.clone()),
            _ => None,
        }
    }

    /// Writes the live list of `harness` read from `binary` since `written`. True when it
    /// differs from the list served before.
    pub(crate) fn put_live(
        &self,
        harness: &str,
        models: Vec<LiveModel>,
        binary: Option<CacheKey>,
        written: Stamp,
    ) -> bool {
        let key = ListKey::Live(harness.to_owned());
        let mut cache = self.lock();
        let changed = !matches!(
            cache.get(&key).value(),
            Some(Listed::Live { models: old, .. }) if *old == models
        );
        let tags = tags(harness, binary.clone());
        cache.insert_at(key, Listed::Live { models, binary }, tags, written);
        changed
    }

    /// Serves live lists read from disk (`live_models::Cache`, already matched to their
    /// programs) for each harness with none yet, stale until their probes answer.
    pub(crate) fn serve_live_from_disk(
        &self,
        lists: impl IntoIterator<Item = (String, Vec<LiveModel>, Option<CacheKey>)>,
    ) {
        let mut cache = self.lock();
        let mut any = false;
        for (harness, models, binary) in lists {
            let key = ListKey::Live(harness.clone());
            if !matches!(cache.get(&key), Lookup::Miss) {
                continue;
            }
            let mut tags = tags(&harness, binary.clone());
            tags.push(ListTag::Disk);
            cache.insert(key, Listed::Live { models, binary }, tags);
            any = true;
        }
        if any {
            cache.invalidate(ListTag::Disk);
        }
    }
}

/// The levels a report without `availableModels` leaves: with the same binary, the kept ones
/// win and the report adds only models the kept list has no levels for; from another binary,
/// the report's win and the kept ones fill in only the models it named none for.
pub(crate) fn merge_efforts(
    kept: &std::collections::HashMap<String, Vec<String>>,
    reported: std::collections::HashMap<String, Vec<String>>,
    same_binary: bool,
) -> std::collections::HashMap<String, Vec<String>> {
    let (mut out, other) =
        if same_binary { (kept.clone(), reported) } else { (reported, kept.clone()) };
    for (model, levels) in other {
        match out.get(&model) {
            Some(have) if !have.is_empty() => {}
            _ if levels.is_empty() => {}
            _ => {
                out.insert(model, levels);
            }
        }
    }
    out
}

fn tags(harness: &str, binary: Option<CacheKey>) -> Vec<ListTag> {
    let mut tags = vec![ListTag::Every, ListTag::Profile(harness.to_owned())];
    tags.extend(binary.map(ListTag::Binary));
    tags
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "model_lists_tests.rs"]
mod tests;
