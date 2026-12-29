//! Claude can enter a worktree without changing its parent shell's OSC 7 directory.
//! Keep that checkout for the tab tree only, through idle turns. The terminal resource
//! and its relaunch record still belong to the shell.

use super::*;

/// A tool's temporary cd inside a checkout should not move the sidebar. A linked
/// worktree has a .git file instead of a directory.
fn checkout(directory: &Path) -> Option<&Path> {
    directory.ancestors().find(|dir| dir.join(".git").exists())
}

/// Only a root directory report can supersede another one. Child tool activity
/// advances the presence sequence independently, even while a root path resolves.
pub(super) fn report(ingress: &crate::JournalIngress) -> Option<(&str, &str)> {
    let fields = ingress.payload.get("normalized")?;
    let text = |key: &str| fields.get(key).and_then(Value::as_str);
    let adapter = ingress.payload.pointer("/adapter/id").and_then(Value::as_str);
    if !matches!(adapter, Some("claude" | "claude-code"))
        || text("agent_relation") != Some("root")
        || fields.get("native_agent_id").is_some()
        || ingress.kind == "agent.session.ended"
    {
        return None;
    }
    let cwd = text("cwd")?;
    if !Path::new(cwd).is_absolute() || cwd.len() > 4096 || cwd.chars().any(char::is_control) {
        return None;
    }
    Some((text("agent_session_id")?, cwd))
}

impl Mux {
    pub(in crate::mux) fn tab_directory(&self, surface: &Surface) -> Option<String> {
        if let Some(id) = surface.terminal_public_id()
            && let Some(root) = self
                .agent_presence
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(id)
                .and_then(|slot| slot.checkout.clone())
        {
            return Some(root);
        }
        surface.presented_directory()
    }

    /// Also runs for tool hooks with no roster transition. Only the live root session
    /// can move its own tab. Resolve paths outside the projector and state locks, then
    /// recheck ownership before publishing — a later hook or a detected exit may win.
    pub(in crate::mux) fn follow_agent_checkout(
        &self,
        terminal: &TerminalPublicId,
        ingress: &crate::JournalIngress,
        sequence: u64,
    ) {
        let Some((session, cwd)) = report(ingress) else { return };
        let observed = crate::journal_reducers::hook_observed_at_ms(&ingress.payload);
        let owns = |fence: &HookFence| {
            !fence.ended
                && fence.session_id == session
                && fence.sequence <= sequence
                && observed.zip(fence.ended_at_ms).is_none_or(|(at, end)| at > end)
        };
        if !self
            .agent_hook_fences
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(terminal)
            .is_some_and(owns)
        {
            return;
        }
        // The common case, repeated reports from the same worktree, needs no file access.
        {
            let table = self.agent_presence.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(slot) = table.get(terminal) else { return };
            if slot.checkout_sequence != sequence || slot.checkout.as_deref() == Some(cwd) {
                return;
            }
        }
        let Some(shell) =
            self.with_state(|state| state.terminal_catalog.get(terminal)?.presented_directory())
        else {
            return;
        };
        let root = if cwd == shell {
            None
        } else {
            let Ok(path) = Path::new(cwd).canonicalize() else { return };
            if !path.is_dir() {
                return;
            }
            // A removed launch directory must not hide a live worktree.
            let launch = Path::new(&shell).canonicalize().unwrap_or_else(|_| shell.into());
            checkout(&path)
                .filter(|root| Some(*root) != checkout(&launch))
                .and_then(Path::to_str)
                .map(str::to_owned)
        };
        {
            let fences = self.agent_hook_fences.lock().unwrap_or_else(PoisonError::into_inner);
            if !fences.get(terminal).is_some_and(owns) {
                return;
            }
            let mut table = self.agent_presence.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(slot) = table.get_mut(terminal) else { return };
            if slot.checkout_sequence != sequence || slot.checkout == root {
                return;
            }
            slot.checkout = root;
        }
        self.emit_terminal_tabs_changed(terminal);
    }
}
