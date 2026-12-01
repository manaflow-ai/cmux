//! The order of the app's machine record reads (`CloudService`'s machine list, Machine Status's one record, an
//! omitted machine's own record): which answer may change a machine, and when a list's omission is asked of the
//! machine's own record. Served over the app FFI as `cloud_record_reads`; the app keeps the ledger between calls
//! (opaque JSON) and acts on each answer.
//!
//! Rules:
//! - Every read takes a ticket before it is sent ([`Ledger::begin`]); tickets only grow, a reset keeps the counter.
//! - A record lands only when its ticket is newer than the one its machine holds ([`Ledger::admit`]), so answers
//!   that arrive out of order run no stale transition, and a machine removed by a newer read is not brought back.
//! - A list that leaves out a held machine defers its removal ([`Ledger::omit`]). The omission is retired once a
//!   later read saw the machine; it waits while a newer one-record read of that same machine is in flight (a status
//!   read of another machine never delays it); then the app asks the machine's own record (`confirm`).
//! - A list ticket is ordering only: it never becomes an outstanding one-record read.
//! - While Cloud is turned off by policy no omission is confirmed (the app connects and removes nothing then).

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// The app's read ledger between calls.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Ledger {
    /// The last ticket handed out.
    pub reads: i64,
    /// Per machine, the ticket of the read whose record it holds.
    pub applied: BTreeMap<String, i64>,
    /// One-record reads in flight: ticket to machine.
    pub outstanding: BTreeMap<i64, String>,
    /// Omitted machines waiting on a newer read: machine to the omitting list's ticket.
    pub deferred: BTreeMap<String, i64>,
}

/// One step the app asks of the ledger.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(tag = "event", rename_all = "camelCase")]
pub enum Event {
    /// A read is about to be sent; `machine` names a one-record read, none a list.
    #[serde(rename_all = "camelCase")]
    Begin { machine: Option<String> },
    /// A read finished (or was superseded).
    #[serde(rename_all = "camelCase")]
    Finish {
        read: i64,
        #[serde(default)]
        policy_disabled: bool,
    },
    /// A record from `read` for `machine` would land: admitted only when newer than the one it holds.
    #[serde(rename_all = "camelCase")]
    Admit { machine: String, read: i64 },
    /// The list `read` left out these held machines.
    #[serde(rename_all = "camelCase")]
    Omit {
        read: i64,
        machines: Vec<String>,
        #[serde(default)]
        policy_disabled: bool,
    },
    /// The app removed `machine` (its own record confirmed it, or it was destroyed).
    #[serde(rename_all = "camelCase")]
    Removed { machine: String },
    /// The account's machines were dropped: every record, read and omission is forgotten; tickets keep growing.
    Reset,
}

/// The answer to one [`Event`].
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    /// `Begin`'s ticket.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub read: Option<i64>,
    /// `Admit`: whether the record lands.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub admitted: Option<bool>,
    /// Omitted machines whose own record the app now asks (in id order).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub confirm: Vec<String>,
    /// One-record reads still in flight.
    pub outstanding: usize,
}

impl Ledger {
    /// Takes a ticket; a one-record read names its machine.
    pub fn begin(&mut self, machine: Option<String>) -> i64 {
        self.reads += 1;
        if let Some(machine) = machine {
            self.outstanding.insert(self.reads, machine);
        }
        self.reads
    }

    /// Retires `read`; a list ticket (never outstanding) changes nothing.
    pub fn finish(&mut self, read: i64, policy_disabled: bool) -> Vec<String> {
        if self.outstanding.remove(&read).is_none() {
            return Vec::new();
        }
        self.process(policy_disabled)
    }

    /// Whether a record from `read` lands on `machine`; it then holds `read`.
    pub fn admit(&mut self, machine: &str, read: i64) -> bool {
        let held = self.applied.get(machine).copied().unwrap_or(0);
        if read <= held {
            return false;
        }
        self.applied.insert(machine.to_owned(), read);
        true
    }

    /// The list `read` left out `machines`: each waits on a newer read, the latest omission kept.
    pub fn omit(&mut self, read: i64, machines: &[String], policy_disabled: bool) -> Vec<String> {
        for machine in machines {
            let entry = self.deferred.entry(machine.clone()).or_insert(read);
            *entry = (*entry).max(read);
        }
        self.process(policy_disabled)
    }

    /// The machines whose omission is now asked of their own record; retired and confirmed ones leave the ledger.
    fn process(&mut self, policy_disabled: bool) -> Vec<String> {
        if policy_disabled {
            return Vec::new();
        }
        let mut confirm = Vec::new();
        let deferred = std::mem::take(&mut self.deferred);
        for (machine, read) in deferred {
            // A later successful read saw this machine, superseding the omission.
            if self.applied.get(&machine).copied().unwrap_or(0) >= read {
                continue;
            }
            // A newer one-record read of this machine is in flight: it decides first.
            if self.outstanding.iter().any(|(ticket, id)| *ticket > read && *id == machine) {
                self.deferred.insert(machine, read);
                continue;
            }
            confirm.push(machine);
        }
        confirm
    }

    /// Runs one event.
    pub fn step(&mut self, event: Event) -> Answer {
        let mut answer = Answer::default();
        match event {
            Event::Begin { machine } => answer.read = Some(self.begin(machine)),
            Event::Finish { read, policy_disabled } => {
                answer.confirm = self.finish(read, policy_disabled)
            }
            Event::Admit { machine, read } => answer.admitted = Some(self.admit(&machine, read)),
            Event::Omit { read, machines, policy_disabled } => {
                answer.confirm = self.omit(read, &machines, policy_disabled);
            }
            Event::Removed { machine } => {
                self.deferred.remove(&machine);
            }
            Event::Reset => {
                *self = Self { reads: self.reads, ..Self::default() };
            }
        }
        answer.outstanding = self.outstanding.len();
        answer
    }
}

/// The FFI request: the ledger the app holds and one event.
#[derive(Debug, Deserialize)]
pub struct Request {
    #[serde(default)]
    pub state: Ledger,
    pub event: Event,
}

/// The FFI reply: the next ledger and the event's answer.
#[derive(Debug, Serialize)]
pub struct Reply {
    pub state: Ledger,
    #[serde(flatten)]
    pub answer: Answer,
}

/// One `cloud_record_reads` call.
pub fn respond(request: Request) -> Reply {
    let mut state = request.state;
    let answer = state.step(request.event);
    Reply { state, answer }
}

#[cfg(test)]
mod tests;
