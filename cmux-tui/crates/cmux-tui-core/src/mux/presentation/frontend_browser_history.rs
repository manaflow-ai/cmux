//! Frontend-rendered browser tabs after creation: the location and
//! presentation they report (`update-frontend-browser-tab`) and their opaque
//! session history (`frontend-browser-history-v1`). The history is not
//! presentation state: it is never journaled, emitted, or serialized into
//! the tree.

use super::*;

impl Mux {
    /// Record the URL, title, or favicon a frontend-rendered browser
    /// reports. `favicon_url: Some(None)` clears the favicon.
    pub fn update_frontend_browser_tab(
        &self,
        surface: SurfaceId,
        url: Option<String>,
        title: Option<String>,
        favicon_url: Option<Option<String>>,
    ) -> anyhow::Result<(FrontendBrowserRecord, bool)> {
        let owner = None;
        self.update_frontend_browser_tab_with_owner_as(
            &Actor::Daemon,
            surface,
            url,
            title,
            favicon_url,
            owner,
        )
    }

    /// Record a frontend-rendered browser's location and optional hosting app
    /// owner; `actor` sets the owner.
    pub fn update_frontend_browser_tab_with_owner_as(
        &self,
        actor: &Actor,
        surface: SurfaceId,
        url: Option<String>,
        title: Option<String>,
        favicon_url: Option<Option<String>>,
        owner: Option<String>,
    ) -> anyhow::Result<(FrontendBrowserRecord, bool)> {
        self.update_frontend_browser_tab_with_owner_and_profile_as(
            actor,
            surface,
            url,
            title,
            favicon_url,
            None,
            owner,
        )
    }

    /// Record a frontend-rendered browser's location, optional hosting app
    /// owner, and browser profile assignment. A profile is addressed by its
    /// stable id or exact display name and `Some(None)` clears it.
    #[allow(clippy::too_many_arguments)]
    pub fn update_frontend_browser_tab_with_owner_and_profile_as(
        &self,
        actor: &Actor,
        surface: SurfaceId,
        url: Option<String>,
        title: Option<String>,
        favicon_url: Option<Option<String>>,
        profile_id: Option<Option<String>>,
        owner: Option<String>,
    ) -> anyhow::Result<(FrontendBrowserRecord, bool)> {
        let runtime =
            self.surface(surface).ok_or_else(|| anyhow::anyhow!("unknown surface {surface}"))?;
        let browser_id = self.frontend_browser_id(&runtime).ok_or_else(|| {
            anyhow::anyhow!("surface {surface} is not a frontend-rendered browser")
        })?;
        self.refuse_conversation_tab(&runtime)?;
        if let Some(owner) = &owner {
            crate::state::window_record_store::validate_key("owner", owner)?;
        }
        let previous_url = runtime.browser_url();
        let (mut record, mut changed) = {
            let mut registry = self.workspace_registry.lock().unwrap();
            let result = registry.update_frontend_browser(
                browser_id.as_str(),
                url.as_deref(),
                title.as_deref(),
                favicon_url.as_ref().map(Option::as_deref),
                profile_id.as_ref().map(|value| value.as_deref()),
            )?;
            if result.1 {
                self.reload_presentation(&registry)?;
            }
            result
        };
        if let Some(owner) = owner
            && record.owner.as_deref() != Some(owner.as_str())
        {
            let tab = runtime
                .resource_identity()
                .map(|identity| identity.tab_id.to_string())
                .ok_or_else(|| anyhow::anyhow!("surface {surface} has no public tab id"))?;
            self.commit_browser_owner(actor, &tab, &owner)?;
            record.owner = Some(owner);
            changed = true;
        }
        // tab-attention-v1: the page the agent asked the person to act on is gone.
        let navigated_to = url.clone().filter(|url| previous_url.as_ref() != Some(url));
        if navigated_to.is_some() {
            // An agent's tab that navigates is in use (`agent_browser_tabs.rs`).
            self.touch_agent_browser_tab(surface);
        }
        if changed {
            if let Some(browser) = runtime.as_browser() {
                browser.set_frontend_location(url, title.clone());
            }
            self.publish_journal_event();
            if let Some(title) = title {
                self.emit(MuxEvent::page_title(surface, Arc::from(title)));
            }
            self.emit_tab_changed(surface);
        }
        if let Some(page) = &navigated_to {
            self.clear_attention_after_navigation(actor, surface, page);
        }
        Ok((record, changed))
    }

    /// Move a frontend-rendered browser to another engine (`webkit` or
    /// `cef`) in place (`frontend-browser-tab-engine-v1`): the surface, tab
    /// id, position, URL and profile stay; `tab-changed` carries the new
    /// `browser_engine`, and the hosting app re-makes the page on it (a
    /// Chromium tab whose protected media cannot play moves to WebKit).
    pub fn set_frontend_browser_engine(
        &self,
        surface: SurfaceId,
        engine: &str,
    ) -> anyhow::Result<(FrontendBrowserRecord, bool)> {
        let runtime =
            self.surface(surface).ok_or_else(|| anyhow::anyhow!("unknown surface {surface}"))?;
        let browser_id = self.frontend_browser_id(&runtime).ok_or_else(|| {
            anyhow::anyhow!("surface {surface} is not a frontend-rendered browser")
        })?;
        self.refuse_conversation_tab(&runtime)?;
        let (record, changed) = {
            let mut registry =
                self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
            let result = registry.set_frontend_browser_engine(browser_id.as_str(), engine)?;
            if result.1 {
                self.reload_presentation(&registry)?;
            }
            result
        };
        if changed {
            self.publish_journal_event();
            self.emit_tab_changed(surface);
        }
        Ok((record, changed))
    }

    /// The frontend browser id behind a surface, with the errors
    /// `update_frontend_browser_tab` reports.
    fn require_frontend_browser_id(&self, surface: SurfaceId) -> anyhow::Result<BrowserPublicId> {
        let runtime =
            self.surface(surface).ok_or_else(|| anyhow::anyhow!("unknown surface {surface}"))?;
        self.frontend_browser_id(&runtime)
            .ok_or_else(|| anyhow::anyhow!("surface {surface} is not a frontend-rendered browser"))
    }

    /// Store (`Some`) or clear (`None`) the opaque session history (back and
    /// forward entries, scroll) a frontend keeps for a frontend-rendered
    /// browser.
    pub fn set_frontend_browser_history(
        &self,
        surface: SurfaceId,
        history: Option<String>,
    ) -> anyhow::Result<()> {
        let browser_id = self.require_frontend_browser_id(surface)?;
        let mut registry = self.workspace_registry.lock().unwrap();
        registry.set_frontend_browser_history(browser_id.as_str(), history.as_deref())
    }

    /// The session history last stored for a frontend-rendered browser.
    pub fn frontend_browser_history(&self, surface: SurfaceId) -> anyhow::Result<Option<String>> {
        let browser_id = self.require_frontend_browser_id(surface)?;
        let registry = self.workspace_registry.lock().unwrap();
        registry.frontend_browser_history(browser_id.as_str())
    }
}

#[cfg(test)]
#[path = "frontend_browser_history_tests.rs"]
mod tests;
