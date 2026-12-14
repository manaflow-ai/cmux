//! A part's condition from its signals at `now`: [`evaluate`], with the shared-stall rule and the
//! time a held page counts as hung ([`hung_at`]).

use super::*;

/// A page stuck by silence while another timed page has been silent at least
/// [`policy::PAGE_SLOW_SILENT_MS`]: one stall of what they share. `slow` and waited out; past
/// [`policy::PAGE_SHARED_STALL_MS`] from the oldest silence (and the backoff after the last renderer
/// restart, [`policy::shared_wait_after`]), the page silent longest alone restarts the renderer
/// (`Mode::Shared`; past the cap it is `failed` until the oldest restart leaves the window).
/// `None`: not a shared stall.
fn shared_stall(slot: usize, silent_ms: u64, siblings: Siblings, now: u64) -> Option<Cond> {
    let other = siblings.other_beat?;
    if other.saturating_add(policy::PAGE_SLOW_SILENT_MS) > now {
        return None;
    }
    let (since, leader) = siblings.oldest?;
    let cause = Cause::PagesStalled { ms: silent_ms };
    if siblings.restarts >= policy::MAX_REPAIRS {
        if leader == slot {
            let stuck = Cond::at(State::Stuck, cause, Mode::Shared);
            return Some(match siblings.restarts_free_at {
                Some(at) => stuck.until(at),
                None => stuck,
            });
        }
        let recheck = now.saturating_add(policy::PAGE_SHARED_RECHECK_MS);
        return Some(Cond::at(State::Slow, cause, Mode::Wait).until(recheck));
    }
    let after_restart = siblings
        .restarted_at
        .map_or(0, |at| at.saturating_add(policy::shared_wait_after(siblings.restarts)));
    let escalate_at = since.saturating_add(policy::PAGE_SHARED_STALL_MS).max(after_restart);
    if leader == slot && now >= escalate_at {
        return Some(Cond::at(State::Stuck, cause, Mode::Shared));
    }
    let recheck = now.saturating_add(policy::PAGE_SHARED_RECHECK_MS);
    let next = if escalate_at > now { escalate_at.min(recheck) } else { recheck };
    Some(Cond::at(State::Slow, cause, Mode::Wait).until(next))
}

/// When a page stuck by `cause` counts as hung: [`policy::PAGE_HUNG_MS`] after its last progress (a
/// beat or a `busy` line; for unhandled input, the input or a `busy` line: a page that beats but never
/// handles the person's typing is reloaded a minute on, not held for good). None for any other part
/// or cause.
pub(super) fn hung_at(part: &Part, cause: Cause) -> Option<u64> {
    let s = &part.signals;
    let since = match cause {
        Cause::PageSilent { .. } => s.last_beat,
        Cause::PageInput { .. } => s.input_since,
        _ => return None,
    };
    (part.kind == Kind::Page).then_some(())?;
    Some(since.max(s.busy_at)?.saturating_add(policy::PAGE_HUNG_MS))
}

/// The condition of `part` (in `slot`) at `now` (the daemon's start list is pruned).
pub(super) fn evaluate(part: &mut Part, slot: usize, siblings: Siblings, now: u64) -> Cond {
    let healthy = Cond::default();
    if !part.visible {
        return healthy;
    }
    let s = &mut part.signals;
    let stuck = |cause, mode| Cond::at(State::Stuck, cause, mode);
    let slow = |cause| Cond::at(State::Slow, cause, Mode::Wait);
    match part.kind {
        Kind::Page => {
            let ladder = Mode::Ladder(policy::PAGE_LADDER);
            if s.crashed {
                return stuck(Cause::PageCrashed, ladder);
            }
            // Its document loads: not hung, whatever the old document's silence or input says. A
            // page in a repair episode keeps the ladder's own boot wait (`policy::wait_after`).
            if let Some(since) = s.loading_since.filter(|_| part.repair.attempt == 0) {
                let ends = since.saturating_add(policy::PAGE_LOAD_MS);
                if now < ends {
                    let ms = now.saturating_sub(since);
                    let slow_at = since.saturating_add(policy::PAGE_SLOW_SILENT_MS);
                    let (level, next) = if now >= slow_at {
                        (State::Slow, ends)
                    } else {
                        (State::Healthy, slow_at)
                    };
                    return Cond::at(level, Cause::PageLoading { ms }, Mode::Wait).until(next);
                }
            }
            // Silent with its siblings: their shared renderer or the Mac stalls, not this page (its
            // unhandled input then waits for the same thread).
            let silent_ms = s.last_beat.filter(|_| !s.resting).map(|beat| now.saturating_sub(beat));
            let shared = silent_ms
                .filter(|&ms| ms >= policy::PAGE_STUCK_MS)
                .and_then(|ms| shared_stall(slot, ms, siblings, now));
            if let Some(shared) = shared {
                return shared;
            }
            // A resting page beats no more until something happens in it: silence is its normal state.
            let silence = s.last_beat.filter(|_| !s.resting).map_or(healthy, |beat| {
                let ms = now.saturating_sub(beat);
                if ms >= policy::PAGE_STUCK_MS {
                    stuck(Cause::PageSilent { ms }, ladder)
                } else if ms >= policy::PAGE_SLOW_SILENT_MS {
                    slow(Cause::PageSilent { ms }).until(beat + policy::PAGE_STUCK_MS)
                } else {
                    healthy.until(beat + policy::PAGE_SLOW_SILENT_MS)
                }
            });
            let input = s.input_since.map_or(healthy, |since| {
                let ms = now.saturating_sub(since);
                if ms >= policy::PAGE_STUCK_MS {
                    stuck(Cause::PageInput { ms }, ladder)
                } else if ms >= policy::PAGE_SLOW_INPUT_MS {
                    slow(Cause::PageInput { ms }).until(since + policy::PAGE_STUCK_MS)
                } else {
                    healthy.until(since + policy::PAGE_SLOW_INPUT_MS)
                }
            });
            silence.or(input)
        }
        Kind::Renderer => {
            let ladder = Mode::Ladder(policy::RENDERER_LADDER);
            if s.crashed {
                return stuck(Cause::RendererCrashed, ladder);
            }
            s.unresponsive_since.map_or(healthy, |since| {
                let ms = now.saturating_sub(since);
                if ms >= policy::RENDERER_STUCK_MS {
                    stuck(Cause::RendererUnresponsive { ms }, ladder)
                } else {
                    healthy.until(since + policy::RENDERER_STUCK_MS)
                }
            })
        }
        Kind::Acpmux => {
            let ladder = Mode::Ladder(policy::ACPMUX_LADDER);
            if s.disconnected {
                return stuck(Cause::AcpmuxDisconnected, ladder);
            }
            s.last_beat.map_or(healthy, |beat| {
                let ms = now.saturating_sub(beat);
                if ms >= policy::ACPMUX_SILENT_MS {
                    stuck(Cause::AcpmuxSilent { ms }, ladder)
                } else {
                    healthy.until(beat + policy::ACPMUX_SILENT_MS)
                }
            })
        }
        Kind::PageHost => {
            let ladder = Mode::Ladder(policy::PAGE_HOST_LADDER);
            if s.listener_missing {
                stuck(Cause::HostListenerMissing, ladder)
            } else if s.host_broken {
                stuck(Cause::HostLoadFailed, ladder)
            } else {
                healthy
            }
        }
        Kind::SessionDaemon => {
            prune(&mut s.starts, policy::DAEMON_LOOP_WINDOW_MS, now);
            let starts = s.starts.len();
            let loop_starts = starts.checked_sub(policy::DAEMON_LOOP_STARTS).and_then(|third| {
                Some((*s.starts.front()?, *s.starts.back()?, *s.starts.get(third)?))
            });
            let looping = if let Some((first, last, third)) = loop_starts {
                let span_ms = last - first;
                // Ends when the third newest start leaves the window.
                let ends = third + policy::DAEMON_LOOP_WINDOW_MS;
                stuck(Cause::DaemonLoop { starts, span_ms }, Mode::Hold).until(ends)
            } else {
                healthy
            };
            let restore = if s.restoring {
                let ms = now.saturating_sub(s.last_progress);
                let bytes = s.restore_bytes;
                if ms >= policy::DAEMON_STALL_MS {
                    stuck(Cause::DaemonStalled { bytes, ms }, Mode::Wait)
                } else {
                    slow(Cause::DaemonRestoring { bytes, total: s.size })
                        .until(s.last_progress + policy::DAEMON_STALL_MS)
                }
            } else {
                healthy
            };
            let size = if s.size > policy::DAEMON_OVERSIZE_BYTES {
                slow(Cause::DaemonOversize { bytes: s.size })
            } else {
                healthy
            };
            looping.or(restore).or(size)
        }
        Kind::Roster => s.roster_since.map_or(healthy, |since| {
            let ms = now.saturating_sub(since);
            if ms >= policy::ROSTER_STUCK_MS {
                stuck(Cause::RosterStuck { ms }, Mode::Wait)
            } else if ms >= policy::ROSTER_SLOW_MS {
                slow(Cause::RosterSlow { ms }).until(since + policy::ROSTER_STUCK_MS)
            } else {
                healthy.until(since + policy::ROSTER_SLOW_MS)
            }
        }),
    }
}
