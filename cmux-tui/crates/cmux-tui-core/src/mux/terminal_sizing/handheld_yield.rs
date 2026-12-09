//! The Mac takes its grid back from a phone the moment the person uses it
//! (docs/shared-terminal-sizing.md, "Phone viewers"; I17, Aziz 2026-12-03:
//! "The Mac still shows the phone size despite me exiting the workspace on
//! phone a long while ago").
//!
//! A phone gives its size back when its terminal leaves the screen
//! (`release-surface-size`), and the size lease ends a claim it stops
//! refreshing. Both depend on the phone: a phone that keeps refreshing a claim
//! its person no longer looks at (a page the app still counts as shown, a
//! session that outlived its page) pinned the Mac's grid to the phone's for as
//! long as it stayed connected. So any input or focus click in one of this
//! Mac's own views of the terminal (and a Take over) ends every phone's claim
//! on it at once: the phone's view stays attached and stops counting. Its
//! same-size refreshes do not bring the claim back; the phone's own use of the
//! terminal (input, a focus), a new size (rotation) or a new claim after a
//! release does. A departed phone's grid hold ends too.
//!
//! Only a phone that shows a larger grid itself (`host-grid-view-v1`, every
//! current build) yields: an older one renders the PTY's output into its own
//! grid, so a wider grid would garble it, and its handheld ceiling stays.
//! The engine sees the yielded view without a viewport, so the published size
//! state stays its decision, as with an agent layout hold.

use super::*;

impl Mux {
    /// While `participant` (a view being mirrored into the engine) yielded its
    /// claim to this Mac and still reports the size it yielded, it does not
    /// count (no viewport). A new size, or no size, ends the yield.
    pub(in crate::mux) fn hold_handheld_yield(
        &self,
        sizing: &mut ClientSizingState,
        runtime: SurfaceId,
        participant: &mut TerminalSizingParticipant,
    ) {
        let Some(entry) = sizing.terminal_sizing.get_mut(&runtime) else { return };
        let Some(yielded) = entry.handheld_yields.get(participant.id.as_str()).copied() else {
            return;
        };
        match participant.viewport.map(TerminalGridSize::clamped) {
            Some(reported) if reported == yielded => participant.viewport = None,
            _ => {
                entry.handheld_yields.remove(participant.id.as_str());
            }
        }
    }

    /// `client`'s view of `placement` was used (input, a focus click, Take
    /// over). One of this Mac's own views: every phone that claims this
    /// terminal gives the claim back. A phone's own view: its yield ends and
    /// its report counts again. True when the engine changed.
    pub(in crate::mux) fn settle_handheld_yields_for_activity(
        &self,
        sizing: &mut ClientSizingState,
        runtime: SurfaceId,
        placement: SurfaceId,
        client: u64,
    ) -> bool {
        let id = view_participant_id(runtime, placement, client);
        let Some(entry) = sizing.terminal_sizing.get_mut(&runtime) else { return false };
        let Some(kind) = entry.engine.participant(&id).map(|participant| participant.device_kind)
        else {
            return false;
        };
        if kind.is_handheld() {
            return self.end_handheld_yield(sizing, runtime, placement, client);
        }
        // Most terminals have no phone claiming them: nothing to look up.
        let claimed = entry.engine.participant_ids().any(|other| {
            entry.engine.participant(other).is_some_and(|participant| {
                participant.device_kind.is_handheld() && participant.viewport.is_some()
            })
        });
        if !claimed && entry.hold.get().is_none() {
            return false;
        }
        if !(crate::server_hooks::server_hooks().is_this_mac_connection)(self, client) {
            return false;
        }
        self.yield_handhelds_to_mac(sizing, runtime)
    }

    /// Every phone view of `runtime` with a counted size that shows larger
    /// grids itself stops counting; a departed phone's hold ends. True when
    /// the engine changed.
    fn yield_handhelds_to_mac(&self, sizing: &mut ClientSizingState, runtime: SurfaceId) -> bool {
        let Some(entry) = sizing.terminal_sizing.get_mut(&runtime) else { return false };
        let mut changed = entry.hold.take().is_some();
        let yielding = entry
            .engine
            .participant_ids()
            .filter_map(|id| {
                let participant = entry.engine.participant(id)?;
                if !participant.device_kind.is_handheld()
                    || participant.counts_override == Some(false)
                {
                    return None;
                }
                let viewport = participant.viewport.map(TerminalGridSize::clamped)?;
                let member = entry.members.get(id).filter(|member| member.view.is_none())?;
                self.clients
                    .supports_capability(
                        member.client,
                        crate::server_protocol::HOST_GRID_VIEW_CAPABILITY,
                    )
                    .then(|| (id.to_owned(), viewport))
            })
            .collect::<Vec<_>>();
        for (id, viewport) in yielding {
            entry.handheld_yields.insert(id.clone(), viewport);
            changed |= entry.engine.clear_viewport(&id);
        }
        changed
    }

    /// The phone used its own view: its yielded claim counts again.
    fn end_handheld_yield(
        &self,
        sizing: &mut ClientSizingState,
        runtime: SurfaceId,
        placement: SurfaceId,
        client: u64,
    ) -> bool {
        let id = view_participant_id(runtime, placement, client);
        // Its latest report, as `view_participant` reads it (no host policy
        // refresh: the participants do not change, and a key never waits
        // for the session lock).
        let report = sizing
            .surfaces
            .get(&placement)
            .and_then(|viewers| viewers.get(&client))
            .map(|&(cols, rows)| TerminalGridSize::new(cols, rows).clamped());
        let Some(entry) = sizing.terminal_sizing.get_mut(&runtime) else { return false };
        if entry.handheld_yields.remove(&id).is_none() {
            return false;
        }
        report.is_some_and(|viewport| entry.engine.report(&id, viewport))
    }
}
