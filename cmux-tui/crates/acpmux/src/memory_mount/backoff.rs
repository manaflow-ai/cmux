//! Retry backoff and log deduplication for [`super::engine::Engine::run`].

use std::time::Duration;

use super::Scope;
use super::client::NotDeployed;
use super::engine::Report;

/// Initial retry wait after a failed sync pass.
pub(crate) const INITIAL_BACKOFF: Duration = Duration::from_secs(1);
/// Maximum exponential backoff wait after consecutive sync failures.
pub(crate) const MAX_BACKOFF: Duration = Duration::from_secs(300);
/// Wait before retrying a store that has not deployed the memory sync route.
pub(crate) const NOT_DEPLOYED_BACKOFF: Duration = Duration::from_secs(600);

/// Tracks exponential retry backoff and deduplicates repeated identical failure warnings so an
/// offline or unreachable store warns once on transition and logs recovery when reachable again.
#[derive(Debug, Clone)]
pub(crate) struct FailureState {
    next_wait: Duration,
    failures: u32,
    last_error: Option<String>,
}

impl Default for FailureState {
    fn default() -> Self {
        Self { next_wait: INITIAL_BACKOFF, failures: 0, last_error: None }
    }
}

impl FailureState {
    pub(crate) fn on_ok(&mut self, scope: Scope, report: &Report) {
        if self.failures > 0 {
            tracing::info!(failures = self.failures, "memory sync {}: recovered", scope.as_str());
        }
        if *report != Report::default() {
            tracing::info!("memory sync {}: {report:?}", scope.as_str());
        }
        *self = Self::default();
    }

    pub(crate) fn on_err(&mut self, scope: Scope, error: &anyhow::Error) -> Duration {
        if error.is::<NotDeployed>() {
            self.failures = self.failures.saturating_add(1);
            tracing::debug!(
                failures = self.failures,
                wait_s = NOT_DEPLOYED_BACKOFF.as_secs(),
                "memory sync {}: route not deployed",
                scope.as_str()
            );
            return NOT_DEPLOYED_BACKOFF;
        }
        let text = format!("{error:#}");
        let wait = self.next_wait;
        self.next_wait = self.next_wait.saturating_mul(2).min(MAX_BACKOFF);
        self.failures = self.failures.saturating_add(1);
        if self.last_error.as_deref() == Some(text.as_str()) {
            tracing::debug!(
                failures = self.failures,
                wait_s = wait.as_secs(),
                "memory sync {}: {text}",
                scope.as_str()
            );
        } else {
            self.last_error = Some(text.clone());
            tracing::warn!(
                failures = self.failures,
                wait_s = wait.as_secs(),
                "memory sync {}: {text}",
                scope.as_str()
            );
        }
        wait
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "backoff_tests.rs"]
mod tests;
