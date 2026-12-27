//! Exact BEFORE reference `Selector` for state-machine differential parity
//! and paired release benchmarks.

use crate::medium::Medium;
use crate::path::{PathClass, PathId, PathKind};
use crate::selector::{PathState, PathView, ProbeOutcome, SelectorConfig, Switch};

/// Exact BEFORE reference `Selector` for state-machine differential parity + benchmarks.
#[derive(Clone)]
struct RefSelectorPath {
    view: PathView,
    lost: u8,
    better_streak: u8,
    answered: u8,
    demotions: u8,
}

#[derive(Clone)]
pub(crate) struct RefSelector {
    config: SelectorConfig,
    paths: Vec<RefSelectorPath>,
    pub(crate) held_id: Option<PathId>,
    retired: Vec<PathId>,
}

impl RefSelector {
    pub(crate) fn new(config: SelectorConfig) -> Self {
        Self { config, paths: Vec::new(), held_id: None, retired: Vec::new() }
    }

    pub(crate) fn current(&self) -> Option<PathId> {
        let id = self.held_id?;
        let p = self.paths.iter().find(|p| p.view.id == id)?;
        (p.view.state == PathState::Alive).then_some(id)
    }

    pub(crate) fn add_path_on(&mut self, id: PathId, kind: PathKind, medium: Medium) -> bool {
        if self.paths.iter().any(|p| p.view.id == id) || self.retired.contains(&id) {
            return false;
        }
        let demotions = if kind.class().is_direct() {
            self.paths
                .iter()
                .filter(|p| p.view.kind.class().is_direct())
                .map(|p| p.demotions)
                .max()
                .unwrap_or(0)
        } else {
            0
        };
        self.paths.push(RefSelectorPath {
            view: PathView { id, kind, medium, state: PathState::Probing, rtt_us: None },
            lost: 0,
            better_streak: 0,
            answered: 0,
            demotions,
        });
        true
    }

    pub(crate) fn remove_path(&mut self, id: PathId) -> Option<Option<Switch>> {
        let idx = self.paths.iter().position(|p| p.view.id == id)?;
        let before = self.current();
        self.paths.remove(idx);
        self.retired.push(id);
        Some(self.reselect(before))
    }

    pub(crate) fn on_probe(&mut self, id: PathId, outcome: ProbeOutcome) -> Option<Option<Switch>> {
        let before = self.current();
        let dead_after = self.config.dead_after_lost;
        let p = self.paths.iter_mut().find(|p| p.view.id == id)?;
        match outcome {
            ProbeOutcome::Answered { rtt_us } => {
                p.lost = 0;
                p.answered = p.answered.saturating_add(1);
                p.view.state = PathState::Alive;
                p.view.rtt_us = Some(match p.view.rtt_us {
                    Some(old) => (old.saturating_mul(3).saturating_add(rtt_us)) / 4,
                    None => rtt_us,
                });
                self.update_streaks(id);
            }
            ProbeOutcome::Lost => {
                p.lost = p.lost.saturating_add(1);
                p.better_streak = 0;
                p.answered = 0;
                if p.lost >= dead_after {
                    p.view.state = PathState::Dead;
                } else if p.view.state != PathState::Probing {
                    p.view.state = PathState::Suspect;
                }
            }
        }
        Some(self.reselect(before))
    }

    pub(crate) fn on_opened(&mut self, id: PathId) -> Option<Option<Switch>> {
        let before = self.current();
        let p = self.paths.iter_mut().find(|p| p.view.id == id)?;
        p.lost = 0;
        p.view.state = PathState::Alive;
        Some(self.reselect(before))
    }

    pub(crate) fn on_silence(&mut self, id: PathId) -> Option<Option<Switch>> {
        let before = self.current();
        let p = self.paths.iter_mut().find(|p| p.view.id == id)?;
        if p.view.state == PathState::Alive {
            p.view.state = PathState::Suspect;
            p.better_streak = 0;
            p.answered = 0;
        }
        Some(self.reselect(before))
    }

    pub(crate) fn set_medium(&mut self, id: PathId, medium: Medium) -> bool {
        let Some(p) = self.paths.iter_mut().find(|p| p.view.id == id) else { return false };
        p.view.medium = medium;
        true
    }

    pub(crate) fn on_network_change(&mut self) -> Option<Switch> {
        let before = self.current();
        for p in &mut self.paths {
            p.view.state = PathState::Probing;
            p.view.rtt_us = None;
            p.lost = 0;
            p.better_streak = 0;
            p.answered = 0;
            p.demotions = 0;
        }
        self.reselect(before)
    }

    fn beats(&self, c: &PathView, i: &PathView) -> bool {
        let (Some(new), Some(old)) = (c.rtt_us, i.rtt_us) else { return false };
        let margin =
            self.config.min_gain_us.max(old.saturating_mul(self.config.min_gain_percent) / 100);
        new.saturating_add(margin) <= old
    }

    fn update_streaks(&mut self, answered: PathId) {
        let Some(incumbent) = self
            .held_id
            .and_then(|id| self.paths.iter().find(|p| p.view.id == id))
            .filter(|p| p.view.state == PathState::Alive)
            .map(|p| p.view)
        else {
            return;
        };
        let cfg = self.config;
        for p in &mut self.paths {
            let v = p.view;
            let relay_vs_direct = cfg.upgrade_streak > 0
                && v.kind.class() == PathClass::Relayed
                && incumbent.kind.class() == PathClass::Direct;
            if v.id == incumbent.id
                || v.state != PathState::Alive
                || (v.rank() != incumbent.rank() && !relay_vs_direct)
            {
                continue;
            }
            let (Some(new), Some(old)) = (v.rtt_us, incumbent.rtt_us) else {
                if v.id == answered || incumbent.id == answered {
                    p.better_streak = 0;
                }
                continue;
            };
            let margin = cfg.min_gain_us.max(old.saturating_mul(cfg.min_gain_percent) / 100);
            let beats = new.saturating_add(margin) <= old;
            if v.id == answered {
                p.better_streak = if beats { p.better_streak.saturating_add(1) } else { 0 };
            } else if incumbent.id == answered && !beats {
                p.better_streak = 0;
            }
        }
    }

    fn qualified(&self, p: &RefSelectorPath) -> bool {
        if !p.view.kind.class().is_direct() {
            return true;
        }
        let first = if self.config.upgrade_streak > 0 {
            self.config.upgrade_streak.saturating_mul(1 << p.demotions.min(3))
        } else {
            0
        };
        let regain = match p.demotions {
            0 => 0,
            drops => self.config.regain_streak.saturating_mul(1 << (drops - 1).min(3)),
        };
        p.answered >= first.max(regain)
    }

    fn reselect(&mut self, before: Option<PathId>) -> Option<Switch> {
        let chosen = self.held_id;
        let held = self.held_id.and_then(|id| {
            self.paths.iter().find(|p| {
                p.view.id == id && matches!(p.view.state, PathState::Alive | PathState::Suspect)
            })
        });
        let key =
            |p: &&RefSelectorPath| (p.view.rank(), p.view.rtt_us.unwrap_or(u64::MAX), p.view.id);
        let alive = || self.paths.iter().filter(|p| p.view.state == PathState::Alive);
        let best = alive()
            .filter(|p| self.qualified(p))
            .min_by_key(key)
            .or_else(|| alive().min_by_key(key));
        let to = match (held, best) {
            (held, None) => held.map(|p| p.view.id),
            (None, Some(best)) => Some(best.view.id),
            (Some(held), Some(best)) => {
                let rank = held.view.rank();
                let challenger = self
                    .paths
                    .iter()
                    .filter(|p| {
                        held.view.state == PathState::Alive
                            && p.view.state == PathState::Alive
                            && p.view.rank() == rank
                            && p.better_streak >= self.config.switch_streak
                            && self.beats(&p.view, &held.view)
                    })
                    .min_by_key(|p| (p.view.rtt_us.unwrap_or(u64::MAX), p.view.id));
                let slower = self.config.upgrade_streak > 0
                    && held.view.state == PathState::Alive
                    && !held.view.kind.class().is_direct()
                    && best.view.kind.class().is_direct()
                    && matches!((best.view.rtt_us, held.view.rtt_us), (Some(n), Some(o)) if n > o);
                let relay_holds = !held.view.kind.class().is_direct() && !self.qualified(best);
                let relay_for_suspect = if self.config.regain_streak > 0
                    && held.view.state == PathState::Suspect
                    && held.view.kind.class().is_direct()
                {
                    self.paths
                        .iter()
                        .filter(|p| {
                            p.view.state == PathState::Alive && !p.view.kind.class().is_direct()
                        })
                        .min_by_key(|p| (p.view.rtt_us.unwrap_or(u64::MAX), p.view.id))
                } else {
                    None
                };
                let relay_takes_back = if self.config.upgrade_streak > 0
                    && held.view.state == PathState::Alive
                    && held.view.kind.class().is_direct()
                {
                    self.paths
                        .iter()
                        .filter(|p| {
                            p.view.state == PathState::Alive
                                && !p.view.kind.class().is_direct()
                                && p.better_streak >= self.config.switch_streak
                                && self.beats(&p.view, &held.view)
                        })
                        .min_by_key(|p| (p.view.rtt_us.unwrap_or(u64::MAX), p.view.id))
                } else {
                    None
                };
                if best.view.rank() < rank && !slower && !relay_holds {
                    Some(best.view.id)
                } else if let Some(r) = relay_for_suspect {
                    Some(r.view.id)
                } else if let Some(r) = relay_takes_back {
                    Some(r.view.id)
                } else if let Some(c) = challenger {
                    Some(c.view.id)
                } else {
                    Some(held.view.id)
                }
            }
        };
        if to != chosen {
            let to_relay = to
                .and_then(|id| self.paths.iter().find(|p| p.view.id == id))
                .is_some_and(|p| !p.view.kind.class().is_direct());
            let track = self.config.upgrade_streak > 0 || self.config.regain_streak > 0;
            let left_direct = chosen
                .and_then(|id| self.paths.iter().find(|p| p.view.id == id))
                .filter(|p| p.view.kind.class().is_direct())
                .map(|p| p.demotions.saturating_add(1));
            self.held_id = to;
            for p in &mut self.paths {
                p.better_streak = 0;
                if track
                    && to_relay
                    && let Some(d) = left_direct
                    && p.view.kind.class().is_direct()
                {
                    p.demotions = p.demotions.max(d);
                    p.answered = 0;
                }
            }
        }
        let after = self.current();
        let held_died = chosen.is_some() && self.held_id.is_none();
        (after != before || held_died).then_some(Switch { from: before, to: after })
    }
}
