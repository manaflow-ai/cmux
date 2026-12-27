//! Single-buffer direct JSON serializer for [`super::Health::write_snapshot_json`].

use super::{Health, Mode, Part};
use crate::ops::{OpError, push_json_str, push_u64_bytes};
use crate::{Kind, Outcome, PartView, RepairAction, State, policy};

impl Health {
    /// Serializes the snapshot directly to JSON bytes in a single pre-sized buffer without
    /// cloning strings or building intermediate `Value` trees. Field order matches
    /// `serde_json::to_value(self.snapshot())` byte-for-byte.
    pub(crate) fn write_snapshot_json(&self) -> Result<Vec<u8>, OpError> {
        if self.unhealthy.is_empty() && self.receipts.is_empty() && self.pending.is_empty() {
            return Ok(
                b"{\"parts\":[],\"pending\":[],\"pendingMore\":0,\"receipts\":[],\"worst\":\"healthy\"}"
                    .to_vec(),
            );
        }
        let pending_shown = self.pending.len().min(policy::PENDING_SHOWN);
        let cap = 96usize
            .saturating_add(self.unhealthy.len().saturating_mul(256))
            .saturating_add(self.receipts.len().saturating_mul(160))
            .saturating_add(pending_shown.saturating_mul(96));
        let mut out = Vec::with_capacity(cap);
        let mut worst = State::Healthy;

        out.extend_from_slice(b"{\"parts\":[");
        let mut first_part = true;
        for id in &self.unhealthy {
            let Some(p) =
                self.ids.get(id).and_then(|&slot| self.slots.get(slot)).and_then(Option::as_ref)
            else {
                continue;
            };
            if p.state > worst {
                worst = p.state;
            }
            if !first_part {
                out.push(b',');
            }
            first_part = false;
            let (action, max_attempts, next_at_ms, can_repair) = part_view_fields(p);
            out.extend_from_slice(b"{\"action\":\"");
            out.extend_from_slice(repair_action_str(action));
            out.extend_from_slice(b"\",\"attempt\":");
            push_u64_bytes(&mut out, u64::from(p.repair.attempt));
            out.extend_from_slice(if can_repair {
                b",\"canRepair\":true,\"detail\":"
            } else {
                b",\"canRepair\":false,\"detail\":"
            });
            push_json_str(&mut out, &p.detail)?;
            out.extend_from_slice(b",\"id\":");
            push_json_str(&mut out, &p.id)?;
            out.extend_from_slice(b",\"kind\":\"");
            out.extend_from_slice(kind_str(p.kind));
            out.extend_from_slice(b"\",\"label\":");
            push_json_str(&mut out, &p.label)?;
            out.extend_from_slice(b",\"maxAttempts\":");
            push_u64_bytes(&mut out, u64::from(max_attempts));
            out.extend_from_slice(b",\"nextAtMs\":");
            match next_at_ms {
                Some(ms) => push_u64_bytes(&mut out, ms),
                None => out.extend_from_slice(b"null"),
            }
            out.extend_from_slice(b",\"sinceMs\":");
            push_u64_bytes(&mut out, p.since_ms);
            out.extend_from_slice(b",\"state\":\"");
            out.extend_from_slice(state_str(p.state));
            out.extend_from_slice(b"\"}");
        }

        out.extend_from_slice(b"],\"pending\":[");
        for (idx, p) in self.pending.iter().take(policy::PENDING_SHOWN).enumerate() {
            if idx > 0 {
                out.push(b',');
            }
            out.extend_from_slice(b"{\"id\":");
            push_json_str(&mut out, &p.id)?;
            out.extend_from_slice(b",\"label\":");
            push_json_str(&mut out, &p.label)?;
            out.extend_from_slice(b",\"sinceMs\":");
            push_u64_bytes(&mut out, p.since_ms);
            out.push(b'}');
        }

        out.extend_from_slice(b"],\"pendingMore\":");
        push_u64_bytes(
            &mut out,
            u64::try_from(self.pending.len().saturating_sub(policy::PENDING_SHOWN))
                .unwrap_or(u64::MAX),
        );

        out.extend_from_slice(b",\"receipts\":[");
        for (idx, r) in self.receipts.iter().enumerate() {
            if idx > 0 {
                out.push(b',');
            }
            out.extend_from_slice(b"{\"action\":\"");
            out.extend_from_slice(repair_action_str(r.action));
            out.extend_from_slice(b"\",\"atMs\":");
            push_u64_bytes(&mut out, r.at_ms);
            out.extend_from_slice(b",\"detail\":");
            push_json_str(&mut out, &r.detail)?;
            out.extend_from_slice(b",\"id\":");
            push_json_str(&mut out, &r.id)?;
            out.extend_from_slice(b",\"outcome\":\"");
            out.extend_from_slice(outcome_str(r.outcome));
            out.extend_from_slice(b"\"}");
        }

        out.extend_from_slice(b"],\"worst\":\"");
        out.extend_from_slice(state_str(worst));
        out.extend_from_slice(b"\"}");
        Ok(out)
    }
}

#[inline]
const fn kind_str(kind: Kind) -> &'static [u8] {
    match kind {
        Kind::Page => b"page",
        Kind::Renderer => b"renderer",
        Kind::SessionDaemon => b"sessionDaemon",
        Kind::Acpmux => b"acpmux",
        Kind::PageHost => b"pageHost",
        Kind::Roster => b"roster",
    }
}

#[inline]
const fn state_str(state: State) -> &'static [u8] {
    match state {
        State::Healthy => b"healthy",
        State::Slow => b"slow",
        State::Repairing => b"repairing",
        State::Stuck => b"stuck",
        State::Failed => b"failed",
    }
}

#[inline]
const fn repair_action_str(action: RepairAction) -> &'static [u8] {
    match action {
        RepairAction::ProbePage => b"probePage",
        RepairAction::ReloadPage => b"reloadPage",
        RepairAction::RestartRenderer => b"restartRenderer",
        RepairAction::Reconnect => b"reconnect",
        RepairAction::RestartConnection => b"restartConnection",
        RepairAction::RestartPageHost => b"restartPageHost",
        RepairAction::HoldReplace => b"holdReplace",
        RepairAction::None => b"none",
    }
}

#[inline]
const fn outcome_str(outcome: Outcome) -> &'static [u8] {
    match outcome {
        Outcome::Started => b"started",
        Outcome::Ok => b"ok",
        Outcome::Failed => b"failed",
        Outcome::GaveUp => b"gaveUp",
    }
}

fn part_view_fields(p: &Part) -> (RepairAction, u32, Option<u64>, bool) {
    let action = match (p.state, p.mode) {
        (State::Repairing | State::Failed, _) => p.repair.action,
        (State::Stuck, Mode::Hold) => RepairAction::HoldReplace,
        _ => RepairAction::None,
    };
    let max_attempts =
        if matches!(p.mode, Mode::Ladder(_) | Mode::Shared) { policy::MAX_REPAIRS } else { 0 };
    let next_at_ms = if p.state == State::Repairing { p.repair.next_at } else { None };
    let can_repair = matches!(p.mode, Mode::Ladder(_) | Mode::Shared)
        && matches!(p.state, State::Stuck | State::Repairing | State::Failed);
    (action, max_attempts, next_at_ms, can_repair)
}

pub(super) fn part_view_owned(p: &Part) -> PartView {
    let (action, max_attempts, next_at_ms, can_repair) = part_view_fields(p);
    PartView {
        id: p.id.clone(),
        kind: p.kind,
        label: p.label.clone(),
        state: p.state,
        since_ms: p.since_ms,
        detail: p.detail.clone(),
        action,
        attempt: p.repair.attempt,
        max_attempts,
        next_at_ms,
        can_repair,
    }
}
