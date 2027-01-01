//! Which path the next datagram to one peer takes.
//!
//! A pure state machine, one per peer session. The engine feeds it probe
//! outcomes and network changes; it answers with the current path and
//! reports every switch. `current() == None` means no path is known to work
//! yet (a dial, or after every path died): the engine then sends on every
//! path at once, and the first answer decides.
//!
//! Rules (plans/cmux-next/transport.md section 4):
//! - Only an answered probe makes a path alive. A path that loses
//!   `dead_after_lost` probes in a row is dead until it answers again.
//! - Any alive direct path beats every relay, at once.
//! - Inside a class a better [`Medium`] wins at once: a Thunderbolt Bridge
//!   beats the office LAN, which beats a routed or tailnet address. The
//!   medium comes from this machine's own interface table, never from the
//!   peer, and only orders paths that already answered.
//! - Among paths of one class and medium the lower smoothed RTT wins, but
//!   only after the challenger beat the current path by the margin on
//!   `switch_streak` of its own consecutive answers (hysteresis), so
//!   neither jitter nor one lucky sample flaps the path.
//! - The current path that misses a probe, or that the engine reports
//!   silent ([`Selector::on_silence`]), is suspect: `current()` answers
//!   `None`, so the engine sends on every path until the suspect answers
//!   again or dies. A dropped fast path therefore costs one silence window,
//!   not the `dead_after_lost` probe timeouts it takes to declare it dead,
//!   and a false alarm costs only duplicates the peer's replay window drops.
//! - A local network change sends every path back to probing: direct
//!   mappings changed, the relay WebSocket died with the old interface, and
//!   the tunnel gateway learns the new source only from the next datagram.
//!   The engine sends on every path until the first answers.
//! - Path ids are never reused: a late answer for a removed path must not
//!   make a new path alive.
//! - Relay-first (`upgrade_streak > 0`, off by default): a session that
//!   opened on a relay stays there until a direct path has answered
//!   `upgrade_streak` probes in a row and is no slower than the relay; the
//!   streak doubles each time that path was dropped back to the relay (up
//!   to 8 times), so a flapping path never thrashes the session. A held
//!   direct path the relay beats by the RTT margin on `switch_streak`
//!   answers gives the session back to the relay. A direct path short of
//!   its streak is picked only while no other path qualifies, so the first
//!   path to answer carries and a dead relay never strands a session.
//!   [`Selector::on_opened`] says which path a dial opened, before any
//!   probe measured it.
//! - Regain (`regain_streak > 0`, off by default): a session that opened
//!   direct keeps today's rule (any alive direct path wins at once), but a
//!   held direct path that goes suspect while a relay answers hands the
//!   session to that relay at once instead of spraying, and a direct path
//!   the session left for a relay (suspect or dead) takes it back only
//!   after `regain_streak` answers in a row, doubling per drop back (up to
//!   8 times). Every direct path to the peer counts the drop (they share
//!   the network that failed), so a flap does not hop the session through
//!   each of the peer's addresses in turn. On a weak link a path that answers one probe in two stays
//!   on the relay instead of flapping between it and the direct path.

use crate::medium::Medium;
use crate::path::{PathClass, PathId, PathKind};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SelectorConfig {
    pub dead_after_lost: u8,
    pub switch_streak: u8,
    /// A challenger must be faster by at least this many microseconds...
    pub min_gain_us: u64,
    /// ...and by at least this share of the current RTT, in percent.
    pub min_gain_percent: u64,
    /// Relay-first: consecutive answers a direct path needs before it takes
    /// the session from a relay (doubling per drop back, see the rules
    /// above). 0 (the default): any alive direct path wins at once.
    pub upgrade_streak: u8,
    /// Regain: consecutive answers a direct path the session left for a
    /// relay needs before it takes the session back (doubling per further
    /// drop back, see the rules above). 0 (the default): off.
    pub regain_streak: u8,
}

impl Default for SelectorConfig {
    fn default() -> Self {
        Self {
            dead_after_lost: 3,
            switch_streak: 3,
            min_gain_us: 3_000,
            min_gain_percent: 10,
            upgrade_streak: 0,
            regain_streak: 0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PathState {
    /// Never answered since it was added or since the last network change.
    Probing,
    Alive,
    /// Answered before, but missed its latest probe or went silent; not yet
    /// dead. While the current path is suspect, datagrams go on every path.
    Suspect,
    Dead,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProbeOutcome {
    Answered { rtt_us: u64 },
    Lost,
}

/// A change of the current path. `to == None` means "send on every path".
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Switch {
    pub from: Option<PathId>,
    pub to: Option<PathId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PathView {
    pub id: PathId,
    pub kind: PathKind,
    /// What the path rides; ranks paths inside a class.
    pub medium: Medium,
    pub state: PathState,
    /// Smoothed RTT (EWMA, weight 1/4 for each new answer).
    pub rtt_us: Option<u64>,
}

impl PathView {
    /// The rank compared before any RTT: class, then medium.
    pub fn rank(&self) -> (PathClass, Medium) {
        (self.kind.class(), self.medium)
    }
}

/// The medium a path of `kind` rides when the engine does not know better.
pub fn default_medium(kind: PathKind) -> Medium {
    match kind {
        PathKind::DirectLan => Medium::Lan,
        _ => Medium::Routed,
    }
}

#[derive(Debug, Clone)]
struct Path {
    view: PathView,
    lost: u8,
    better_streak: u8,
    /// Answers in a row since its last loss (relay-first's upgrade streak).
    answered: u8,
    /// Times relay-first or regain took the session from this direct path
    /// back to a relay; each doubles the streak it needs to take it again.
    demotions: u8,
}

#[derive(Debug, Clone)]
pub struct Selector {
    config: SelectorConfig,
    paths: Vec<Path>,
    /// The held path (`chosen()`): `current()` is this path only while
    /// it is alive.
    held_id: Option<PathId>,
    /// Cached index of `held_id` in `paths` for O(1) lookups.
    held_index: Option<usize>,
    /// Cached `current()` result updated on every reselection for O(1) hot reads.
    cached_current: Option<PathId>,
    retired: Vec<PathId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SelectorError {
    DuplicatePath(PathId),
    UnknownPath(PathId),
}

impl Selector {
    pub fn new(config: SelectorConfig) -> Self {
        Self {
            config,
            paths: Vec::new(),
            held_id: None,
            held_index: None,
            cached_current: None,
            retired: Vec::new(),
        }
    }

    /// The path the next datagram takes; `None` means every path (a dial,
    /// every path dead, or the chosen path is suspect).
    #[inline]
    pub fn current(&self) -> Option<PathId> {
        self.cached_current
    }

    /// The path the selector holds to, even while it is suspect.
    pub fn chosen(&self) -> Option<PathId> {
        self.held_id
    }

    pub fn paths(&self) -> impl Iterator<Item = PathView> + '_ {
        self.paths.iter().map(|path| path.view)
    }

    pub fn path(&self, id: PathId) -> Option<PathView> {
        self.paths.iter().find(|path| path.view.id == id).map(|path| path.view)
    }

    /// An alive direct path that relay-first or regain still holds back
    /// (short of its answer streak): callers probe it often so it earns
    /// the session back in seconds, not at a standby's turn.
    pub fn held_back(&self, id: PathId) -> bool {
        self.paths.iter().find(|path| path.view.id == id).is_some_and(|path| {
            path.view.state == PathState::Alive
                && path.view.kind.class().is_direct()
                && !self.qualified(path)
        })
    }

    pub fn add_path(&mut self, id: PathId, kind: PathKind) -> Result<(), SelectorError> {
        self.add_path_on(id, kind, default_medium(kind))
    }

    /// Adds a path whose medium the engine read from its interface table.
    pub fn add_path_on(
        &mut self,
        id: PathId,
        kind: PathKind,
        medium: Medium,
    ) -> Result<(), SelectorError> {
        if self.find(id).is_some() || self.retired.contains(&id) {
            return Err(SelectorError::DuplicatePath(id));
        }
        // A direct path found after the session dropped back to a relay
        // shares the network that failed: it starts with the drops so far.
        let demotions = if kind.class().is_direct() {
            self.paths
                .iter()
                .filter(|path| path.view.kind.class().is_direct())
                .map(|path| path.demotions)
                .max()
                .unwrap_or(0)
        } else {
            0
        };
        self.paths.push(Path {
            view: PathView { id, kind, medium, state: PathState::Probing, rtt_us: None },
            lost: 0,
            better_streak: 0,
            answered: 0,
            demotions,
        });
        Ok(())
    }

    pub fn remove_path(&mut self, id: PathId) -> Result<Option<Switch>, SelectorError> {
        let index = self.find(id).ok_or(SelectorError::UnknownPath(id))?;
        let before = self.current();
        self.paths.remove(index);
        self.held_index = self.held_index.and_then(|hi| match hi.cmp(&index) {
            std::cmp::Ordering::Less => Some(hi),
            std::cmp::Ordering::Equal => None,
            std::cmp::Ordering::Greater => Some(hi.saturating_sub(1)),
        });
        self.retired.push(id);
        Ok(self.reselect(before))
    }

    pub fn on_probe(
        &mut self,
        id: PathId,
        outcome: ProbeOutcome,
    ) -> Result<Option<Switch>, SelectorError> {
        let dead_after = self.config.dead_after_lost;
        let before = self.current();
        let path = self
            .paths
            .iter_mut()
            .find(|path| path.view.id == id)
            .ok_or(SelectorError::UnknownPath(id))?;
        match outcome {
            ProbeOutcome::Answered { rtt_us } => {
                path.lost = 0;
                path.answered = path.answered.saturating_add(1);
                path.view.state = PathState::Alive;
                path.view.rtt_us = Some(match path.view.rtt_us {
                    Some(old) => (old.saturating_mul(3).saturating_add(rtt_us)) / 4,
                    None => rtt_us,
                });
                self.update_streaks(id);
            }
            ProbeOutcome::Lost => {
                path.lost = path.lost.saturating_add(1);
                path.better_streak = 0;
                path.answered = 0;
                if path.lost >= dead_after {
                    path.view.state = PathState::Dead;
                } else if path.view.state != PathState::Probing {
                    path.view.state = PathState::Suspect;
                }
            }
        }
        Ok(self.reselect(before))
    }

    /// A dial opened `id` (it carries a session now): it is alive, with no
    /// round trip measured yet and no answer counted toward an upgrade
    /// streak, so the path that opened first holds the session until probes
    /// measure the others.
    pub fn on_opened(&mut self, id: PathId) -> Result<Option<Switch>, SelectorError> {
        let before = self.current();
        let path = self
            .paths
            .iter_mut()
            .find(|path| path.view.id == id)
            .ok_or(SelectorError::UnknownPath(id))?;
        path.lost = 0;
        path.view.state = PathState::Alive;
        Ok(self.reselect(before))
    }

    /// The engine sent on `id` and heard nothing back from it for longer
    /// than the path's round trip allows: an alive path turns suspect at
    /// once, without waiting for a probe to time out. The next answer on it
    /// makes it alive again.
    pub fn on_silence(&mut self, id: PathId) -> Result<Option<Switch>, SelectorError> {
        let before = self.current();
        let path = self
            .paths
            .iter_mut()
            .find(|path| path.view.id == id)
            .ok_or(SelectorError::UnknownPath(id))?;
        if path.view.state == PathState::Alive {
            path.view.state = PathState::Suspect;
            path.better_streak = 0;
            path.answered = 0;
        }
        Ok(self.reselect(before))
    }

    /// A path's medium, read again from a changed interface table. Takes
    /// effect at the next reselection (the network change that follows).
    pub fn set_medium(&mut self, id: PathId, medium: Medium) -> Result<(), SelectorError> {
        let path = self
            .paths
            .iter_mut()
            .find(|path| path.view.id == id)
            .ok_or(SelectorError::UnknownPath(id))?;
        path.view.medium = medium;
        Ok(())
    }

    /// The local network changed (interface, address, or wake from sleep).
    pub fn on_network_change(&mut self) -> Option<Switch> {
        let before = self.current();
        for path in &mut self.paths {
            path.view.state = PathState::Probing;
            path.view.rtt_us = None;
            path.lost = 0;
            path.better_streak = 0;
            path.answered = 0;
            path.demotions = 0;
        }
        self.reselect(before)
    }

    fn find(&self, id: PathId) -> Option<usize> {
        self.paths.iter().position(|path| path.view.id == id)
    }

    /// After an answer on `answered`: a challenger's own answer advances its
    /// streak when it beats the current path by the margin and resets it
    /// otherwise; an answer of the current path can only reset streaks (a
    /// challenger that no longer beats it starts over), never advance them.
    fn update_streaks(&mut self, answered: PathId) {
        let Some(incumbent) = self
            .held_index
            .and_then(|idx| self.paths.get(idx))
            .filter(|path| path.view.state == PathState::Alive)
            .map(|path| path.view)
        else {
            return;
        };
        let config = self.config;
        for path in &mut self.paths {
            let view = path.view;
            // Relay-first: a relay counts a streak against a direct incumbent too
            // (the RTT that hands the session back to it).
            let relay_vs_direct = config.upgrade_streak > 0
                && view.kind.class() == PathClass::Relayed
                && incumbent.kind.class() == PathClass::Direct;
            if view.id == incumbent.id
                || view.state != PathState::Alive
                || (view.rank() != incumbent.rank() && !relay_vs_direct)
            {
                continue;
            }
            let beats = beats_by_margin(&config, &view, &incumbent);
            if view.id == answered {
                path.better_streak = if beats { path.better_streak.saturating_add(1) } else { 0 };
            } else if incumbent.id == answered && !beats {
                path.better_streak = 0;
            }
        }
    }

    fn relay_first(&self) -> bool {
        self.config.upgrade_streak > 0
    }

    fn regain(&self) -> bool {
        self.config.regain_streak > 0
    }

    /// Whether `path` may take the session: always, unless relay-first or
    /// regain holds a direct path back until its answer streak (doubled per
    /// drop back).
    fn qualified(&self, path: &Path) -> bool {
        if !path.view.kind.class().is_direct() {
            return true;
        }
        let first = if self.relay_first() {
            self.config.upgrade_streak.saturating_mul(1 << path.demotions.min(3))
        } else {
            0
        };
        let regain = match path.demotions {
            0 => 0,
            drops => self.config.regain_streak.saturating_mul(1 << drops.saturating_sub(1).min(3)),
        };
        path.answered >= first.max(regain)
    }

    /// Picks the chosen path in a single scan over `self.paths` and reports
    /// a change of what `current()` answers since `before`.
    fn reselect(&mut self, before: Option<PathId>) -> Option<Switch> {
        let chosen = self.held_id;
        let held_info = self.held_index.and_then(|idx| {
            let path = self.paths.get(idx)?;
            matches!(path.view.state, PathState::Alive | PathState::Suspect)
                .then_some((idx, path.view))
        });

        let relay_first = self.relay_first();
        let regain = self.regain();
        let check_challenger = held_info.is_some_and(|(_, v)| v.state == PathState::Alive);
        let check_relay_for_suspect = regain
            && held_info
                .is_some_and(|(_, v)| v.state == PathState::Suspect && v.kind.class().is_direct());
        let check_relay_takes_back = relay_first
            && held_info
                .is_some_and(|(_, v)| v.state == PathState::Alive && v.kind.class().is_direct());
        let held_rank = held_info.map(|(_, v)| v.rank());

        type RankKey = ((PathClass, Medium), u64, PathId);
        type BestCandidate = (usize, PathView, RankKey);
        type RttCandidate = (usize, PathView, (u64, PathId));

        let mut best_qualified: Option<BestCandidate> = None;
        let mut best_any: Option<BestCandidate> = None;
        let mut challenger: Option<RttCandidate> = None;
        let mut relay_for_suspect: Option<RttCandidate> = None;
        let mut relay_takes_back: Option<RttCandidate> = None;

        for (idx, path) in self.paths.iter().enumerate() {
            if path.view.state != PathState::Alive {
                continue;
            }
            let view = path.view;
            let rtt_key = (view.rtt_us.unwrap_or(u64::MAX), view.id);
            let full_key = (view.rank(), rtt_key.0, rtt_key.1);
            if best_any.is_none_or(|(_, _, k)| full_key < k) {
                best_any = Some((idx, view, full_key));
            }
            if self.qualified(path) && best_qualified.is_none_or(|(_, _, k)| full_key < k) {
                best_qualified = Some((idx, view, full_key));
            }
            if let Some((_, held_view)) = held_info {
                if check_challenger
                    && Some(view.rank()) == held_rank
                    && path.better_streak >= self.config.switch_streak
                    && beats_by_margin(&self.config, &view, &held_view)
                    && challenger.is_none_or(|(_, _, k)| rtt_key < k)
                {
                    challenger = Some((idx, view, rtt_key));
                }
                if !view.kind.class().is_direct() {
                    if check_relay_for_suspect
                        && relay_for_suspect.is_none_or(|(_, _, k)| rtt_key < k)
                    {
                        relay_for_suspect = Some((idx, view, rtt_key));
                    }
                    if check_relay_takes_back
                        && path.better_streak >= self.config.switch_streak
                        && beats_by_margin(&self.config, &view, &held_view)
                        && relay_takes_back.is_none_or(|(_, _, k)| rtt_key < k)
                    {
                        relay_takes_back = Some((idx, view, rtt_key));
                    }
                }
            }
        }

        let best_is_qualified = best_qualified.is_some();
        let best = best_qualified.or(best_any).map(|(idx, view, _)| (idx, view));

        let picked: Option<(usize, PathView)> = match (held_info, best) {
            (held, None) => held,
            (None, Some(best)) => Some(best),
            (Some((held_idx, held_view)), Some((best_idx, best_view))) => {
                let rank = held_view.rank();
                // Relay-first: a direct path slower than the alive relay it would
                // replace leaves the session there (it takes it at no worse an RTT).
                let slower_than_held_relay = relay_first
                    && held_view.state == PathState::Alive
                    && !held_view.kind.class().is_direct()
                    && best_view.kind.class().is_direct()
                    && matches!((best_view.rtt_us, held_view.rtt_us), (Some(new), Some(old)) if new > old);
                // Regain: a relay the session rides that lost one probe is
                // held while it is suspect, not handed to a direct path short
                // of its streak (the unqualified fallback is for when nothing
                // else carries). Otherwise each lost relay probe while a
                // flapping direct path answered once flipped the session
                // there and back, a few seconds apart (Leo's phone on lossy
                // cellular, 2026-11-27), whatever the streak.
                let relay_holds = !held_view.kind.class().is_direct() && !best_is_qualified;
                if best_view.rank() < rank && !slower_than_held_relay && !relay_holds {
                    Some((best_idx, best_view))
                } else if let Some((idx, view, _)) = relay_for_suspect {
                    Some((idx, view))
                } else if let Some((idx, view, _)) = relay_takes_back {
                    Some((idx, view))
                } else if let Some((idx, view, _)) = challenger {
                    Some((idx, view))
                } else {
                    Some((held_idx, held_view))
                }
            }
        };

        let to = picked.map(|(_, view)| view.id);
        let to_index = picked.map(|(idx, _)| idx);
        if to != chosen {
            // Relay-first and regain: a direct path the session left for a
            // relay needs a longer streak (from zero) to take it again, and
            // so does every other direct path to the peer. They share the
            // network that just failed (a Mac's LAN, loopback and tailnet
            // addresses all ride the phone's Wi-Fi), so each one's first
            // answer on a flapping link took the session at once and lost
            // it a second later: the session hopped from address to address,
            // the label flipping Direct/Turn and the echo stalling 2 s each
            // time (Leo's phone, 2026-11-27).
            let to_relay = picked.is_some_and(|(_, view)| !view.kind.class().is_direct());
            let track_demotions = relay_first || regain;
            let left_direct = self
                .held_index
                .and_then(|idx| self.paths.get(idx))
                .filter(|path| path.view.kind.class().is_direct())
                .map(|path| path.demotions.saturating_add(1));
            self.held_id = to;
            self.held_index = to_index;
            for path in &mut self.paths {
                path.better_streak = 0;
                if track_demotions
                    && to_relay
                    && let Some(demotions) = left_direct
                    && path.view.kind.class().is_direct()
                {
                    path.demotions = path.demotions.max(demotions);
                    path.answered = 0;
                }
            }
        } else {
            self.held_index = to_index;
        }
        let after =
            picked.filter(|(_, view)| view.state == PathState::Alive).map(|(_, view)| view.id);
        self.cached_current = after;
        // A held path that dies while it was being sprayed around changes
        // nothing visible (`current()` stays None) but is still news: it is
        // when callers learn the path is gone and what it lost.
        let held_died = chosen.is_some() && self.chosen().is_none();
        (after != before || held_died).then_some(Switch { from: before, to: after })
    }
}

/// Whether `challenger` beats `incumbent` by the hysteresis margin.
fn beats_by_margin(config: &SelectorConfig, challenger: &PathView, incumbent: &PathView) -> bool {
    let (Some(new), Some(old)) = (challenger.rtt_us, incumbent.rtt_us) else {
        return false;
    };
    let margin = config.min_gain_us.max(old.saturating_mul(config.min_gain_percent) / 100);
    new.saturating_add(margin) <= old
}

#[cfg(test)]
#[path = "selector_tests.rs"]
mod tests;
