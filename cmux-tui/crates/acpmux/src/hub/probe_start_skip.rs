//! Model probes a daemon start does not run again: a harness whose last probe was refused for a
//! sign-in only the person can give (`recovery::probe_needs_person`: oh-my-pi's "Authentication
//! required", "Connect OpenRouter in Models"), and the legacy Gemini CLI (`gemini`), which Google
//! refuses as a client ("This client is no longer supported for Gemini Code Assist").
//!
//! Each such probe answered the same way at every launch, and each took the one background CLI
//! slot (`background_cli`) ahead of the lists the person waited on. A refusal is kept on disk
//! beside the kept lists (`$ACPMUX_HOME/acp-models/<harness>.signedout`), with the profile, the
//! binary and the sign-in files it was refused under. A whole-catalog sweep nobody waits on (a
//! daemon start, a catalog reload) skips the harness while all three are unchanged; it serves the
//! refusal from the file instead (the picker offers Sign In, as after a probe), and the probe
//! stamps take the file's binary and sign-in, so `changed_acp_fingerprints` probes it again as
//! soon as either changes. A harness with no sign-in file to watch is never skipped: nothing
//! would notice its sign-in. Refresh models, a person's probe and every targeted probe (a
//! changed fingerprint, a health check that reads signed in, a retry) run as before; any answer
//! from the harness (a probe that lists, a chat that starts) deletes the file.

use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::PoisonError;

use serde::{Deserialize, Serialize};

use crate::config::HarnessProfile;
use crate::harness_health::agent_files::AuthFingerprint;
use crate::hub::Hub;
use crate::live_models::{AcpCache, CacheKey};

/// The legacy Gemini CLI's harness: never probed in the background.
pub(crate) const LEGACY_GEMINI: &str = "gemini";

/// The file's extension: not `.json`, so `AcpCache::load_all` never reads it as a list.
const EXTENSION: &str = "signedout";

/// A probe refused for a sign-in, and what it ran under.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SignedOut {
    /// `AcpCache::profile_key` of the profile it was probed under.
    pub(crate) profile: String,
    pub(crate) binary: Option<CacheKey>,
    pub(crate) auth: Option<AuthFingerprint>,
    /// The refusal, as the picker shows it.
    pub(crate) reason: String,
}

impl SignedOut {
    /// Whether a sweep may skip the harness: the same profile, binary and sign-in files as when
    /// it was refused, and a sign-in file to watch at all.
    pub(crate) fn still_holds(
        &self,
        profile: &str,
        binary: Option<&CacheKey>,
        auth: Option<&AuthFingerprint>,
    ) -> bool {
        self.auth.is_some()
            && self.profile == profile
            && self.binary.as_ref() == binary
            && self.auth.as_ref() == auth
    }
}

/// The refusals kept in `dir`, by harness.
pub(crate) fn load(dir: &Path) -> HashMap<String, SignedOut> {
    let mut out = HashMap::new();
    let Ok(entries) = std::fs::read_dir(dir) else { return out };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().is_none_or(|e| e != EXTENSION) {
            continue;
        }
        let Some(harness) = path.file_stem().and_then(|s| s.to_str()) else { continue };
        if let Some(record) = std::fs::read(&path)
            .ok()
            .and_then(|body| serde_json::from_slice::<SignedOut>(&body).ok())
        {
            out.insert(harness.to_owned(), record);
        }
    }
    out
}

/// `<dir>/<harness>.signedout`; anything but `[A-Za-z0-9-]` is kept out of the path.
fn path(dir: &Path, harness: &str) -> PathBuf {
    let safe: String = harness
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' })
        .collect();
    dir.join(format!("{safe}.{EXTENSION}"))
}

fn store(dir: &Path, harness: &str, record: &SignedOut) -> std::io::Result<()> {
    crate::config::refuse_lost_home(dir).map_err(std::io::Error::other)?;
    crate::home_fs::create_dir_all(dir, 0o777)?;
    let path = path(dir, harness);
    let tmp = path.with_extension(format!("{EXTENSION}.tmp"));
    crate::home_fs::write_synced(&tmp, &serde_json::to_vec(record)?)?;
    crate::home_fs::rename(&tmp, &path)
}

fn remove(dir: &Path, harness: &str) {
    let _ = crate::home_fs::remove_file(path(dir, harness));
}

/// The refusals this daemon knows, and where they are kept (`Hub::probe_stamps`).
#[derive(Default)]
pub(in crate::hub) struct SignedOutState {
    /// Set when the kept lists are read (`load_acp_cache_from`); unset, nothing is written.
    dir: std::sync::OnceLock<PathBuf>,
    records: std::sync::Mutex<HashMap<String, SignedOut>>,
}

impl Hub {
    /// Reads the refusals kept in `dir`, beside the kept lists (`load_acp_cache_from`), and keeps
    /// later ones there.
    pub(in crate::hub) async fn load_signed_out(&self, dir: PathBuf) {
        let read = dir.clone();
        let records = tokio::task::spawn_blocking(move || load(&read)).await.unwrap_or_default();
        let state = &self.probe_stamps.signed_out;
        let _ = state.dir.set(dir);
        *state.records.lock().unwrap_or_else(PoisonError::into_inner) = records;
    }

    /// The binary `profile` runs and its sign-in files now, as `changed_acp_fingerprints` reads
    /// them.
    async fn probe_fingerprint_now(
        &self,
        name: &str,
        profile: &HarnessProfile,
    ) -> (Option<CacheKey>, Option<AuthFingerprint>) {
        let (routes_dir, routes_state) = crate::routes::places(&*self.config.read().await);
        let program = self.resolved_launcher_argv(profile.argv.clone()).first().map(PathBuf::from);
        let family = crate::config::derive_family(name, profile);
        let env = profile.env.clone();
        tokio::task::spawn_blocking(move || {
            (
                program.as_deref().and_then(CacheKey::of),
                super::early_options::probe_auth_fingerprint(
                    &family,
                    routes_dir.as_deref(),
                    &routes_state,
                    &env,
                ),
            )
        })
        .await
        .unwrap_or((None, None))
    }

    /// An ACP probe of `harness` was refused for a sign-in only the person can give (its failure
    /// stands, `probe_failed_after`): kept, so the next daemon start skips it while nothing changed.
    pub(in crate::hub) async fn note_probe_signed_out(&self, harness: &str, reason: &str) {
        if !crate::recovery::probe_needs_person(reason) {
            return;
        }
        let Some(profile) = self.config.read().await.harnesses.get(harness).cloned() else {
            return;
        };
        let (binary, auth) = self.probe_fingerprint_now(harness, &profile).await;
        let record = SignedOut {
            profile: AcpCache::profile_key(&profile),
            binary,
            auth,
            reason: reason.to_owned(),
        };
        let state = &self.probe_stamps.signed_out;
        let unchanged = state
            .records
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(harness.to_owned(), record.clone())
            .is_some_and(|old| old == record);
        if let (false, Some(dir)) = (unchanged, state.dir.get().cloned()) {
            let harness = harness.to_owned();
            let stored = tokio::task::spawn_blocking(move || store(&dir, &harness, &record)).await;
            if let Ok(Err(e)) = stored {
                tracing::warn!(error = %e, "model probe sign-in refusal not kept");
            }
        }
    }

    /// `harness` answered (a probe listed, a chat started): its kept refusal goes.
    pub(in crate::hub) fn forget_probe_signed_out(&self, harness: &str) {
        let state = &self.probe_stamps.signed_out;
        let known =
            state.records.lock().unwrap_or_else(PoisonError::into_inner).remove(harness).is_some();
        if known && let Some(dir) = state.dir.get() {
            remove(dir, harness);
        }
    }

    /// The probes a sweep nobody waits on leaves out: the legacy Gemini CLI always, and each
    /// harness whose kept refusal still holds (`all`: a whole-catalog sweep, a daemon start's or
    /// a catalog reload's). A skipped refusal is served as the probe's own failure would be, and
    /// its binary and sign-in become the probe stamps a later change is read against.
    pub(in crate::hub) async fn skip_hopeless_probes(
        &self,
        agents: &[(String, HarnessProfile)],
        all: bool,
    ) -> BTreeSet<String> {
        let mut skip = BTreeSet::new();
        for (name, profile) in agents {
            if name == LEGACY_GEMINI {
                skip.insert(name.clone());
                continue;
            }
            if !all {
                continue;
            }
            let record = self
                .probe_stamps
                .signed_out
                .records
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(name)
                .cloned();
            let Some(record) = record else { continue };
            let (binary, auth) = self.probe_fingerprint_now(name, profile).await;
            if !record.still_holds(&AcpCache::profile_key(profile), binary.as_ref(), auth.as_ref())
            {
                continue;
            }
            self.remember_probe_stamps(name, record.binary.as_ref(), record.auth.as_ref());
            // A sign-in refusal stands at once, as the probe's own would (`ProbeState::failed`).
            let _ = self.probe_state().failed(
                name,
                crate::hub::probe_retry::ProbeKind::Acp,
                &record.reason,
            );
            skip.insert(name.clone());
        }
        if !skip.is_empty() {
            tracing::info!(agents = ?skip, "model probes skipped: refused before, nothing changed since");
        }
        skip
    }
}

/// A test's view of the kept refusals.
#[cfg(all(test, acpmux_tests_hub))]
impl Hub {
    pub(in crate::hub) fn signed_out_harnesses(&self) -> BTreeSet<String> {
        let state = &self.probe_stamps.signed_out;
        state.records.lock().unwrap_or_else(PoisonError::into_inner).keys().cloned().collect()
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "probe_start_skip_tests.rs"]
mod tests;
