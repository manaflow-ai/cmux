//! Who's here: people and agents, on which devices, active or not, in which scope.
//!
//! Chat-gateway presence, small: each device of each member sends a [`Beat`] every few seconds
//! (a heartbeat carrying its status), the table keeps the newest per (member, device), and a device
//! that stops beating is gone after [`Presence::ttl_ms`]. Nothing is persisted: a restart starts
//! empty and fills within one beat interval. A beat has a per-device sequence number, so the same
//! beat arriving twice (gossiped through two peers, or replayed on reconnect) counts once and an
//! older one never overwrites a newer one.
//!
//! Ages are measured on the receiver's clock from when a beat arrived, never from the sender's wall
//! time, so a phone whose clock is off cannot keep itself alive or vanish early.
//!
//! [`Presence::here`] folds the table into one [`Here`] per member: every device it is on, and its
//! best status across them (a person active on the phone is active, whatever the Mac says). That is
//! the sidebar's "who's here" and what agents read to know who can answer.
//!
//! It extends what acpmux keeps per chat (`acpmux/src/hub/presence.rs`: who views and types in one
//! chat) to agents and to scopes wider than a chat: a workspace, a machine, a team.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// A person or an agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Person,
    Agent,
}

/// Who a beat is for.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct Member {
    /// Stable id: `person:<login>` or `agent:<host>/<session name>`.
    pub id: String,
    pub name: String,
    pub kind: Kind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DeviceKind {
    Mac,
    Vm,
    Phone,
    Web,
    Other,
}

/// What the member is doing on that device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Activity {
    /// Present; [`Status`] then follows the time since the last input.
    Present,
    /// Typing (a person) or in a turn (an agent): active regardless of input age.
    Working,
    /// Stepped away on purpose (screen locked, app in the background).
    Away,
}

/// One heartbeat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Beat {
    pub member: Member,
    /// The device's stable id (an install id, a machine id).
    pub device: String,
    pub device_kind: DeviceKind,
    /// Per (member, device), increasing; an older or equal one is ignored.
    pub seq: u64,
    pub activity: Activity,
    /// Milliseconds since the last input on the device, as the device measured it at send time.
    pub idle_ms: u64,
    /// Where the member is: a chat id, a workspace id, a machine. Empty is "on the machine, nowhere
    /// in particular".
    pub scopes: Vec<String>,
}

/// A member's status, best first (the derived order is the ranking).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Status {
    Active,
    Idle,
    Away,
}

/// One device in a member's [`Here`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HereDevice {
    pub device: String,
    pub device_kind: DeviceKind,
    pub status: Status,
    pub working: bool,
    /// Milliseconds since this device's beat arrived.
    pub age_ms: u64,
}

/// One member who is here.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Here {
    pub member: Member,
    /// Best across devices.
    pub status: Status,
    /// Typing or in a turn on any device.
    pub working: bool,
    pub devices: Vec<HereDevice>,
}

#[derive(Debug, Clone)]
struct Seen {
    beat: Beat,
    at_ms: u64,
}

/// The presence table.
#[derive(Debug, Clone)]
pub struct Presence {
    /// A device with no beat for this long is gone.
    pub ttl_ms: u64,
    /// No input for this long: idle.
    pub idle_after_ms: u64,
    /// No input for this long: away.
    pub away_after_ms: u64,
    /// Outer key is `member.id`, inner key is `device` so steady-state beats
    /// and leaves look up by `&str` with zero key allocations.
    seen: BTreeMap<String, BTreeMap<String, Seen>>,
}

impl Default for Presence {
    fn default() -> Self {
        // Beats every 10 s; three missed is gone, as a chat gateway closes a session that misses
        // its heartbeat ack. Idle at 2 minutes and away at 10, as chat apps do.
        Self {
            ttl_ms: 30_000,
            idle_after_ms: 120_000,
            away_after_ms: 600_000,
            seen: BTreeMap::new(),
        }
    }
}

impl Presence {
    /// Take a beat that arrived at `now_ms`. Returns whether it changed what [`here`](Self::here)
    /// would say about its member's device set or status (a fresher beat with the same status
    /// returns false, so a host can fan out only real changes).
    pub fn beat(&mut self, beat: Beat, now_ms: u64) -> bool {
        let idle_after_ms = self.idle_after_ms;
        let away_after_ms = self.away_after_ms;
        if let Some(devices) = self.seen.get_mut(&beat.member.id) {
            if let Some(old) = devices.get_mut(&beat.device) {
                if old.beat.seq >= beat.seq {
                    return false;
                }
                let (before_status, before_working, _) =
                    Self::device_status(idle_after_ms, away_after_ms, old, now_ms);
                let scopes_changed = old.beat.scopes != beat.scopes;
                let seen = Seen { beat, at_ms: now_ms };
                let (after_status, after_working, _) =
                    Self::device_status(idle_after_ms, away_after_ms, &seen, now_ms);
                *old = seen;
                return scopes_changed
                    || (before_status, before_working) != (after_status, after_working);
            }
            let device_id = beat.device.clone();
            devices.insert(device_id, Seen { beat, at_ms: now_ms });
            return true;
        }
        let member_id = beat.member.id.clone();
        let device_id = beat.device.clone();
        let mut devices = BTreeMap::new();
        devices.insert(device_id, Seen { beat, at_ms: now_ms });
        self.seen.insert(member_id, devices);
        true
    }

    /// A device said goodbye (closed the app, ended the session). `seq` must be newer than its
    /// last beat, as a late beat must not bring it back.
    pub fn leave(&mut self, member: &str, device: &str, seq: u64) -> bool {
        let Some(devices) = self.seen.get_mut(member) else {
            return false;
        };
        if !devices.get(device).is_some_and(|s| s.beat.seq < seq) {
            return false;
        }
        devices.remove(device);
        if devices.is_empty() {
            self.seen.remove(member);
        }
        true
    }

    /// Drop devices past the time to live; returns the members that lost a device.
    pub fn expire(&mut self, now_ms: u64) -> Vec<String> {
        let ttl = self.ttl_ms;
        let mut gone: Vec<String> = Vec::new();
        self.seen.retain(|member, devices| {
            let before = devices.len();
            devices.retain(|_, s| now_ms.saturating_sub(s.at_ms) < ttl);
            if devices.len() < before {
                gone.push(member.clone());
            }
            !devices.is_empty()
        });
        gone
    }

    #[inline]
    fn device_status(
        idle_after_ms: u64,
        away_after_ms: u64,
        s: &Seen,
        now_ms: u64,
    ) -> (Status, bool, u64) {
        let age_ms = now_ms.saturating_sub(s.at_ms);
        let idle = s.beat.idle_ms.saturating_add(age_ms);
        let working = s.beat.activity == Activity::Working;
        let status = match s.beat.activity {
            Activity::Away => Status::Away,
            Activity::Working => Status::Active,
            Activity::Present if idle >= away_after_ms => Status::Away,
            Activity::Present if idle >= idle_after_ms => Status::Idle,
            Activity::Present => Status::Active,
        };
        (status, working, age_ms)
    }

    fn device_view(&self, s: &Seen, now_ms: u64) -> HereDevice {
        let (status, working, age_ms) =
            Self::device_status(self.idle_after_ms, self.away_after_ms, s, now_ms);
        HereDevice {
            device: s.beat.device.clone(),
            device_kind: s.beat.device_kind,
            status,
            working,
            age_ms,
        }
    }

    /// Who's here in `scope` (`None`: anywhere), at `now_ms`: active first, then idle, then away,
    /// people before agents, then by name. Devices past the time to live are left out even before
    /// [`expire`](Self::expire) runs.
    pub fn here(&self, scope: Option<&str>, now_ms: u64) -> Vec<Here> {
        let mut out: Vec<Here> = Vec::with_capacity(self.seen.len());
        for devices in self.seen.values() {
            let mut entry: Option<Here> = None;
            for s in devices.values() {
                if now_ms.saturating_sub(s.at_ms) >= self.ttl_ms {
                    continue;
                }
                if let Some(scope) = scope
                    && !s.beat.scopes.iter().any(|x| x == scope)
                {
                    continue;
                }
                let device = self.device_view(s, now_ms);
                if let Some(here) = entry.as_mut() {
                    here.status = here.status.min(device.status);
                    here.working |= device.working;
                    here.devices.push(device);
                } else {
                    entry = Some(Here {
                        member: s.beat.member.clone(),
                        status: device.status,
                        working: device.working,
                        devices: vec![device],
                    });
                }
            }
            if let Some(mut here) = entry {
                if here.devices.len() > 1 {
                    here.devices
                        .sort_by(|a, b| a.status.cmp(&b.status).then(a.age_ms.cmp(&b.age_ms)));
                }
                out.push(here);
            }
        }
        out.sort_by(|a, b| {
            (a.status, a.member.kind, &a.member.name).cmp(&(
                b.status,
                b.member.kind,
                &b.member.name,
            ))
        });
        out
    }

    /// Every beat still alive, to hand a peer that just connected (its catch-up, like a gateway's
    /// READY payload), with each one's `idle_ms` advanced by its age here.
    pub fn live_beats(&self, now_ms: u64) -> Vec<Beat> {
        self.seen
            .values()
            .flat_map(BTreeMap::values)
            .filter(|s| now_ms.saturating_sub(s.at_ms) < self.ttl_ms)
            .map(|s| {
                let mut b = s.beat.clone();
                b.idle_ms = b.idle_ms.saturating_add(now_ms.saturating_sub(s.at_ms));
                b
            })
            .collect()
    }
}

#[cfg(test)]
#[path = "presence_tests.rs"]
mod tests;
