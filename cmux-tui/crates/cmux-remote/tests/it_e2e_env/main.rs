//! Consolidated env/global-mutating unrun end-to-end integration test harness for `cmux-remote`.
//!
//! All tests here serialize through `env_guard::lock().await` and restore any
//! environment variables or process-wide test overrides on drop (including on panic).
//! `direct_wss_e2e` and `relay_wss_diagnostic` stay standalone because
//! `provider::websocket::platform_tls_config` caches `SSL_CERT_FILE` once per process
//! in a `OnceLock` (and `no_dead_view_mux_e2e` also initializes `DirectWebSocketProvider`).

#[cfg(unix)]
pub(crate) mod env_guard;

#[cfg(unix)]
#[path = "../no_dead_view_mux_e2e.rs"]
mod no_dead_view_mux_e2e;
#[cfg(unix)]
#[path = "../switch_duplicate_e2e.rs"]
mod switch_duplicate_e2e;
