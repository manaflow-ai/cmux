//! What each ACP probe last ran and saw, for a harness it left with no list
//! (`Hub::probe_stamps`). A list carries its own fingerprint; a probe that failed or listed nothing
//! has only these, so an update or a sign-in after it still probes again at once
//! (`changed_acp_fingerprints`), not 15 min later.

use crate::harness_health::agent_files::AuthFingerprint;
use crate::hub::Hub;
use crate::live_models::CacheKey;
use std::collections::HashMap;
use std::sync::{Mutex as StdMutex, PoisonError};

#[derive(Default)]
pub(in crate::hub) struct ProbeStamps {
    /// The binary each ACP probe last ran (`probe_one_at`): an `agy` older than 1.5.0 has no
    /// `agy acp`, so its probe fails and records no fingerprint with a list.
    pub(in crate::hub) binaries: StdMutex<HashMap<String, CacheKey>>,
    /// The auth files each ACP probe saw before it ran: a signed-out Grok lists nothing, so its
    /// `grok login` (an `auth.json` written) probes it again on the next read, not only after Refresh.
    pub(in crate::hub) auths: StdMutex<HashMap<String, AuthFingerprint>>,
    /// The sign-in refusals a daemon start skips while nothing changed (`probe_start_skip.rs`).
    pub(in crate::hub) signed_out: super::probe_start_skip::SignedOutState,
}

impl Hub {
    /// Kept whether or not this probe lists anything: a probe that fails records no list, and so no
    /// fingerprint to compare an update or a sign-in against (`changed_acp_fingerprints`).
    pub(super) fn remember_probe_stamps(
        &self,
        name: &str,
        binary: Option<&CacheKey>,
        auth: Option<&AuthFingerprint>,
    ) {
        let stamps = &self.probe_stamps;
        if let Some(b) = binary {
            stamps
                .binaries
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(name.to_owned(), b.clone());
        }
        if let Some(a) = auth {
            stamps
                .auths
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(name.to_owned(), a.clone());
        }
    }

    /// The binary and auth files the last probe of `name` ran and saw.
    pub(super) fn probed_stamps(&self, name: &str) -> (Option<CacheKey>, Option<AuthFingerprint>) {
        let stamps = &self.probe_stamps;
        (
            stamps.binaries.lock().unwrap_or_else(PoisonError::into_inner).get(name).cloned(),
            stamps.auths.lock().unwrap_or_else(PoisonError::into_inner).get(name).cloned(),
        )
    }

    /// For a harness with no list to mark stale: claims a new binary (an update) or new auth files
    /// (a sign-in) here, once per change. True when either changed since its last probe.
    pub(super) fn claim_unlisted_change(
        &self,
        harness: &str,
        (read_binary, current_binary): (Option<CacheKey>, Option<CacheKey>),
        (read_auth, current_auth): (Option<AuthFingerprint>, Option<AuthFingerprint>),
    ) -> bool {
        let mut changed = false;
        if current_binary.is_some() && current_binary != read_binary {
            let mut probed =
                self.probe_stamps.binaries.lock().unwrap_or_else(PoisonError::into_inner);
            if probed.get(harness) == read_binary.as_ref() {
                if let Some(current) = current_binary {
                    probed.insert(harness.to_owned(), current);
                }
                changed = true;
            }
        }
        if read_auth.is_some() && current_auth != read_auth {
            let mut probed = self.probe_stamps.auths.lock().unwrap_or_else(PoisonError::into_inner);
            if probed.get(harness) == read_auth.as_ref() {
                if let Some(current) = current_auth {
                    probed.insert(harness.to_owned(), current);
                } else {
                    probed.remove(harness);
                }
                changed = true;
            }
        }
        changed
    }

    /// A model probe whose `session/new` listed the harness's own models proves its sign-in, as a
    /// chat's `session/new` does (`lifecycle_cold_start.rs`): a health row an earlier refusal left
    /// on signed out reads signed in again once the person signs in, in our terminal or their own
    /// (Kiro after `kiro-cli login`, 2026-12-14). Not for harnesses that list models with no
    /// sign-in: OpenCode's free models, and the providers routed through it.
    pub(super) fn record_probe_sign_in(&self, name: &str, family: &str, reported_models: usize) {
        if reported_models == 0
            || matches!(family, "opencode" | "opencode-v2" | "github-copilot" | "openrouter")
        {
            return;
        }
        self.health
            .record_acp_auth_success(name, "the model probe's session/new listed its models");
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "probe_auth_success_tests.rs"]
mod probe_auth_success_tests;
