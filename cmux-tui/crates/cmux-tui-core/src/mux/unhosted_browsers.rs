//! A daemon-rendered browser tab that nothing will ever draw goes to the frontend.
//!
//! A browser tab the daemon makes without a frontend record waits for a cmux-browser provider's
//! CDP target. With no provider attached none ever comes, so the tab stays `starting` for good,
//! and the cmux app, which draws only frontend browser tabs (`browser_renderer: "frontend"`),
//! shows its pane empty: the tab strip, then nothing, no toolbar and no page. Such tabs came
//! from every creation path that does not take `route_to_frontend` (the private `new-browser-tab`,
//! `tab.create_browser` without an idempotency key, the receipted creations) and from any
//! creation made while the app was away (quitting, updating, relaunching) while agents kept
//! running in the session.
//!
//! So, while the cmux app is connected (a `main` connection, and one that renders browser tabs,
//! `frontend-browser-tabs-v1`) and no provider ever attached to this daemon:
//! - a browser tab the daemon makes is registered as a frontend browser before its tab commits
//!   ([`Mux::host_unhosted_browser_in_frontend`] from `spawn_browser_surface_with_resource_identity`),
//!   so its first `tab-added` already says `frontend`;
//! - when such a frontend declares the capability, every daemon browser still `starting` is
//!   handed to it ([`Mux::host_unhosted_browsers_in_frontend`]), each with a `tab-changed`.
//!
//! A tab with a provider's page (a source, or a status past `starting`) stays the daemon's, and
//! so does every tab of a daemon a provider ever attached to: a provider that went away may be
//! restarting, and its tabs then look unstarted (`prepare_provider_session_replacement`). A client
//! that declares the capability without being the app (Chief's short reads) hands nothing over.
//!
//! A creation that fails after its tab was registered here (its pane closed meanwhile) leaves a
//! `frontend_browser_tabs` row that no tab holds; nothing reads such a row (tabs are read through
//! their `tabs` rows).

use super::super::*;
use crate::browser::BrowserStatus;
use crate::server_protocol::FRONTEND_BROWSER_TABS_CAPABILITY;
use crate::workspace_registry::FrontendBrowserRecord;

impl Mux {
    /// No cmux-browser provider ever attached, and the app is here to draw browser tabs: a
    /// daemon-rendered browser tab would wait for good, and the app can draw it.
    fn frontend_takes_unhosted_browsers(&self) -> bool {
        !self.browser_providers.ever_registered()
            && self.clients.main_frontend_connected()
            && self.clients.any_client_supports(FRONTEND_BROWSER_TABS_CAPABILITY)
    }

    /// Registers `surface` as a frontend browser when it is a daemon-rendered browser that no
    /// engine will start ([`Self::frontend_takes_unhosted_browsers`], no source, still
    /// `starting`). Returns whether it did; the caller emits the tab's change if it is in the tree.
    pub(crate) fn host_unhosted_browser_in_frontend(
        self: &Arc<Self>,
        surface: &Surface,
    ) -> anyhow::Result<bool> {
        if surface.kind() != SurfaceKind::Browser
            || surface.browser_source().is_some()
            || !surface.browser_status().is_none_or(|status| status == BrowserStatus::Starting)
            || self.is_frontend_browser_surface(surface)
            || !self.frontend_takes_unhosted_browsers()
        {
            return Ok(false);
        }
        let Some(identity) = surface.resource_identity() else { return Ok(false) };
        let ContentPublicId::Browser(browser_id) = &identity.content_id else { return Ok(false) };
        let Some(url) = surface.browser_url().filter(|url| !url.is_empty()) else {
            return Ok(false);
        };
        let record = FrontendBrowserRecord {
            engine: crate::browser_profile_ops::default_engine_for(self, &url).to_string(),
            url,
            title: None,
            favicon_url: None,
            profile_id: None,
            owner: None,
        };
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        // Closed since it was listed: its rows are gone, and none may come back.
        if surface.is_dead() {
            return Ok(false);
        }
        let adopted = registry.adopt_frontend_browser(browser_id.as_str(), &record)?;
        if adopted {
            self.patch_frontend_browser_registered(browser_id.as_str(), &record, None);
            // Live like any frontend tab; its provider wait sees the record and ends.
            surface.mark_browser_frontend_rendered();
        }
        Ok(adopted)
    }

    /// Hands every daemon browser of the session that no engine will start to the frontend
    /// (a frontend that renders browser tabs just declared it), each with a `tab-changed`.
    /// Returns how many it handed over.
    pub(crate) fn host_unhosted_browsers_in_frontend(self: &Arc<Self>) -> usize {
        if !self.frontend_takes_unhosted_browsers() {
            return 0;
        }
        let browsers = self.with_state(|state| {
            state
                .surfaces
                .values()
                .filter(|surface| surface.kind() == SurfaceKind::Browser)
                .cloned()
                .collect::<Vec<_>>()
        });
        let mut adopted = 0;
        for surface in browsers {
            match self.host_unhosted_browser_in_frontend(&surface) {
                Ok(true) => {
                    adopted += 1;
                    self.emit_tab_changed(surface.id);
                }
                Ok(false) => {}
                Err(error) => {
                    eprintln!("cmux: a starting browser tab stays the daemon's: {error:#}");
                }
            }
        }
        if adopted > 0 {
            self.publish_journal_event();
        }
        adopted
    }
}
