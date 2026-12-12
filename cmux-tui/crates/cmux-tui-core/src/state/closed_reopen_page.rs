//! A reopened screen's contents (`closed.reopen`): its first tab, then every other tab of its
//! record, in its splits when the record has them. A screen whose record holds no terminal (a
//! chat, a page) comes back from its own first tab in a new empty workspace, never beside a
//! terminal made to hold the place.

use super::closed_history::{Reopened, frontend_browser_record, note_created};
use crate::Actor;
use crate::mux::tab_strip;
use crate::mux::*;
use crate::state::conversation_tabs::ConversationTabTarget;
use crate::state::conversation_tabs_store::ConversationTabRecord;
use crate::state::prelude::*;

impl Mux {
    /// Fill a fresh screen whose first terminal tab `first` already exists.
    /// The first terminal record reuses it (it started in that record's
    /// directory); every other record becomes a new tab, in the splits the
    /// screen had when its record has them, else in order in one pane.
    /// Answers the pane the screen focuses.
    /// `first`: the screen's first surface, the record's first terminal (made by
    /// `first_terminal_spawn`), else its first tab (a screen with no terminal) or,
    /// for a record with no tab, a new terminal.
    pub(super) fn fill_screen(
        self: &Arc<Self>,
        actor: &Actor,
        first: SurfaceId,
        screen: &Value,
        reopened: &mut Reopened,
    ) -> anyhow::Result<PaneId> {
        let pane =
            self.with_state(|state| state.pane_of(first)).context("new screen has no pane")?;
        let (workspace, screen_id) = self.public_screen_of_pane(pane)?;
        reopened.note_workspace(workspace);
        reopened.screens.push(screen_id);
        if let Some(name) = screen["name"].as_str()
            && let Some(slot) = self.with_state(|state| {
                state
                    .screen_of(pane)
                    .map(|(workspace, screen)| state.workspaces[workspace].screens[screen].id)
            })
        {
            self.rename_screen_as(actor, slot, name.to_string());
        }
        let tabs = screen["tabs"].as_array().cloned().unwrap_or_default();
        let terminal = tabs.iter().position(|tab| tab["kind"] == "terminal");
        if let Some(terminal) = terminal {
            self.restore_tab_details(actor, first, &tabs[terminal])?;
        }
        let reused = terminal.or_else(|| Self::page_first(screen).then_some(0));
        // A record with its layout comes back in its splits.
        if let Some(shape) = super::closed_screen_layout::Shape::of(screen) {
            let (made, focus) = self.rebuild_screen(actor, first, reused, screen, &shape)?;
            for (tab, surface) in made {
                reopened.note_tab(&tabs[tab], self.public_tab_of(surface)?);
            }
            if reused.is_none() {
                reopened.tabs.push(self.public_tab_of(first)?);
            }
            return Ok(focus.unwrap_or(pane));
        }
        for (index, tab) in tabs.iter().enumerate() {
            let surface = if Some(index) == reused {
                first
            } else {
                self.reopen_tab_record(actor, pane, tab, false)?
            };
            reopened.note_tab(tab, self.public_tab_of(surface)?);
        }
        if reused.is_none() {
            reopened.tabs.push(self.public_tab_of(first)?);
        }
        Ok(pane)
    }

    /// How the first terminal of a reopened screen starts: as its first
    /// terminal record (directory, environment, archived screen), which
    /// `fill_screen` then reuses.
    pub(super) fn first_terminal_spawn(
        &self,
        screen: &Value,
    ) -> (TerminalSpawnOptions, Option<terminal_archive::SeedGuard<'_>>, Option<(u16, u16)>) {
        match screen["tabs"]
            .as_array()
            .and_then(|tabs| tabs.iter().find(|tab| tab["kind"] == "terminal"))
        {
            Some(tab) => {
                let (spawn, guard, size) = self.reopen_terminal_spawn(tab);
                (spawn, Some(guard), size)
            }
            None => (TerminalSpawnOptions::new(None, Vec::new()), None, None),
        }
    }

    /// Whether a closed screen record holds tabs and no terminal, its first tab a page that can
    /// be a new workspace's first tab: it comes back with no terminal of its own (a chat's Undo).
    pub(super) fn page_first(screen: &Value) -> bool {
        let Some(tabs) = screen["tabs"].as_array() else { return false };
        tabs.first().is_some_and(|tab| tab["kind"] == "browser" && tab["remote"].is_null())
            && !tabs.iter().any(|tab| tab["kind"] == "terminal")
    }

    /// An empty workspace named `name`, not shown yet, with the closed page `tab` as its first
    /// tab, under the tab's own id. Returns that tab's surface.
    pub(super) fn reopen_first_tab_in_new_workspace(
        self: &Arc<Self>,
        actor: &Actor,
        name: Option<String>,
        tab: &Value,
    ) -> anyhow::Result<SurfaceId> {
        let mutation = WorkspaceMutation::local("cmux-tui-closed-reopen", actor.clone());
        let created = self.resource_create_empty_workspace_selected(
            Self::ordinary_resource_selectors(),
            name,
            &format!("closed-reopen-{}", crate::workspace_registry::new_uuid_v4()),
            None,
            &mutation,
            crate::state::home_store::EmptyWorkspaceMark::None,
            false,
        )?;
        let public = created.result["workspace"]
            .as_str()
            .context("the reopened workspace's creation named no workspace")?
            .to_string();
        let workspace = self
            .with_state(|state| {
                state
                    .workspaces
                    .iter()
                    .find(|candidate| candidate.public_id.as_str() == public)
                    .map(|candidate| candidate.id)
            })
            .context("the reopened workspace is missing")?;
        let surface = tab_strip::reopen_identity::scoped(
            tab["tab_id"].as_str(),
            || -> anyhow::Result<SurfaceId> {
                if tab.get("conversation").is_some_and(|value| !value.is_null()) {
                    let record = ConversationTabRecord::from_wire(&tab["conversation"])
                        .context("the closed conversation tab has no valid record")?;
                    let target = ConversationTabTarget::Workspace(workspace);
                    return Ok(self
                        .new_conversation_tab_as(actor, target, record, None, None, None)?
                        .surface
                        .id);
                }
                Ok(match frontend_browser_record(tab) {
                    Some(record) => {
                        self.new_frontend_browser_tab_in_workspace_as(
                            actor,
                            workspace,
                            record,
                            Default::default(),
                        )?
                        .id
                    }
                    None => {
                        let url = tab["url"].as_str().unwrap_or("about:blank").to_string();
                        self.new_browser_tab_in_workspace_with_fields_as(
                            actor,
                            url,
                            workspace,
                            Default::default(),
                        )?
                        .id
                    }
                })
            },
        )?;
        if frontend_browser_record(tab).is_some() {
            self.restore_frontend_browser_history(surface, tab);
        }
        note_created(surface);
        self.restore_tab_details(actor, surface, tab)?;
        Ok(surface)
    }
}
