//! The first tab of a reopened workspace. A workspace is made with a
//! terminal, which stands for the closed workspace's first terminal. A closed
//! workspace with no terminal (a full-window helper, an agent chat alone)
//! starts with its page instead: made with a terminal, it came back with a
//! shell it never had.

use std::sync::Arc;

use anyhow::Context;
use serde_json::Value;

use super::closed_history::note_created;
use super::conversation_tabs::ConversationTabTarget;
use super::conversation_tabs_store::ConversationTabRecord;
use crate::mux::*;
use crate::user_settings::NewWorkspacePlacement;
use crate::{Actor, SurfaceId, WorkspaceMutation};

/// The record in closed screen `screen`'s tabs that the screen's first tab
/// stands for: its first terminal, else none.
pub(super) fn first_terminal(screen: &Value) -> Option<usize> {
    screen["tabs"].as_array()?.iter().position(|tab| tab["kind"] == "terminal")
}

/// The page tab a closed workspace starts with again: its first screen's first
/// page tab, when that screen has no terminal.
fn first_page(screen: &Value) -> Option<(usize, ConversationTabRecord)> {
    if first_terminal(screen).is_some() {
        return None;
    }
    screen["tabs"].as_array()?.iter().enumerate().find_map(|(index, tab)| {
        ConversationTabRecord::from_wire(&tab["conversation"]).map(|record| (index, record))
    })
}

impl Mux {
    /// Make the workspace a closed one reopens as, with the first tab of its
    /// first screen. Answers that tab and the record in the screen's tabs it
    /// stands for (none: a terminal the closed screen did not have). `known`:
    /// the closed workspace's place was kept, so this one is created last and
    /// the commit gives it that place.
    pub(super) fn reopened_workspace_start(
        self: &Arc<Self>,
        actor: &Actor,
        name: Option<String>,
        first_screen: Option<&Value>,
        known: bool,
    ) -> anyhow::Result<(SurfaceId, Option<usize>)> {
        if let Some(screen) = first_screen
            && let Some((index, record)) = first_page(screen)
        {
            let create = || {
                let mutation = WorkspaceMutation::local("cmux-tui-closed-reopen", actor.clone());
                self.create_empty_workspace_with_mutation(name, None, None, None, &mutation, false)
            };
            let workspace =
                if known { NewWorkspacePlacement::Bottom.scoped(create)? } else { create()? }
                    .workspace;
            let tab = &screen["tabs"][index];
            let target = ConversationTabTarget::Workspace(workspace);
            let made = tab_strip::reopen_identity::scoped(tab["tab_id"].as_str(), || {
                self.new_conversation_tab_as(actor, target, record, None, None, None)
            });
            let surface = match made {
                Ok(made) => made.surface.id,
                Err(error) => {
                    // Nothing holds the empty workspace: it goes again.
                    self.close_workspace_as(actor, workspace);
                    return Err(error).context("the closed page tab could not reopen");
                }
            };
            note_created(surface);
            return Ok((surface, Some(index)));
        }
        let (spawn, _seed, size) = first_screen
            .map_or((TerminalSpawnOptions::new(None, Vec::new()), None, None), |screen| {
                self.first_terminal_spawn(screen)
            });
        let create = || self.new_workspace_with_spawn_as(actor, name, spawn, size);
        let first = if known { NewWorkspacePlacement::Bottom.scoped(create)? } else { create()? };
        Ok((first.id, first_screen.and_then(first_terminal)))
    }
}
