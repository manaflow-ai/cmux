//! The contract's one entry point, [`Service::call`]: authorize, check the idempotency key,
//! reserve budget, act through the executor, write the receipt, answer.

use std::collections::HashMap;
use std::io;
use std::path::Path;

use serde_json::{Value, json};

use crate::ledger::{Ledger, Record};
use crate::{Call, Caller, Grant, MAX_OUTPUT_PAGE, Refusal, authorize, op_id};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum JobState {
    Running,
    Exited(i32),
    Cancelled,
}

impl JobState {
    fn label(self) -> String {
        match self {
            Self::Running => "running".to_owned(),
            Self::Exited(code) => format!("exited:{code}"),
            Self::Cancelled => "cancelled".to_owned(),
        }
    }
}

/// Where computers come from. Every effect is keyed by the operation id, so a call repeated after
/// a crash (effect done, receipt not written) returns the first effect's id and does nothing new.
pub trait Executor {
    fn provision(&mut self, op_id: &str, repo: &str, vcpu: u32) -> Result<String, String>;
    fn exec(&mut self, op_id: &str, compute: &str, argv: &[String]) -> Result<String, String>;
    fn cancel(&mut self, job: &str) -> Result<(), String>;
    fn destroy(&mut self, compute: &str) -> Result<(), String>;
    fn job_state(&self, job: &str) -> Option<JobState>;
    /// Output bytes from `cursor`, at most `limit` of them.
    fn output(&self, job: &str, cursor: u64, limit: usize) -> Option<(String, u64)>;
}

#[derive(Clone, Debug)]
struct Computer {
    grant_id: String,
    repo: String,
    vcpu: u32,
    retain: bool,
    released: bool,
}

pub struct Service<E: Executor> {
    executor: E,
    ledger: Ledger,
    grants: HashMap<String, Grant>,
    receipts: HashMap<String, (Call, Value)>,
    computers: HashMap<String, Computer>,
    jobs: HashMap<String, String>,
    spent: HashMap<String, u64>,
}

impl<E: Executor> Service<E> {
    /// Open the service on its receipt ledger, rebuilding every computer, job and spend from it.
    pub fn open(executor: E, ledger_path: &Path) -> io::Result<Self> {
        let (ledger, records) = Ledger::open(ledger_path)?;
        let mut service = Self {
            executor,
            ledger,
            grants: HashMap::new(),
            receipts: HashMap::new(),
            computers: HashMap::new(),
            jobs: HashMap::new(),
            spent: HashMap::new(),
        };
        for record in records {
            service.apply(&record);
        }
        Ok(service)
    }

    /// Add a grant or replace it (a new epoch after a move, a revocation, a new expiry).
    pub fn set_grant(&mut self, grant: Grant) {
        self.grants.insert(grant.grant_id.clone(), grant);
    }

    pub fn executor(&self) -> &E {
        &self.executor
    }

    pub fn executor_mut(&mut self) -> &mut E {
        &mut self.executor
    }

    /// vCPU-minutes left on a grant.
    pub fn budget_left(&self, grant_id: &str) -> Option<u64> {
        let grant = self.grants.get(grant_id)?;
        Some(grant.budget.saturating_sub(self.spent.get(grant_id).copied().unwrap_or(0)))
    }

    /// The computers of the caller's grant, released ones included, by id. A read: it needs a
    /// live grant for the caller but not a current epoch.
    pub fn list(&self, caller: &Caller, now_ms: u64) -> Result<Value, Refusal> {
        let grant = self.grants.get(&caller.grant_id).ok_or(Refusal::UnknownGrant)?;
        authorize(grant, caller, false, now_ms)?;
        let mut computers: Vec<Value> = self
            .computers
            .iter()
            .filter(|(_, c)| c.grant_id == grant.grant_id)
            .map(|(id, c)| {
                json!({"compute": id, "repo": c.repo, "vcpu": c.vcpu, "retain": c.retain, "released": c.released})
            })
            .collect();
        computers.sort_by(|a, b| a["compute"].as_str().cmp(&b["compute"].as_str()));
        Ok(json!({"computers": computers, "budget_left": self.budget_left(&grant.grant_id)}))
    }

    /// One tool call. Writes need `key`; the same key with the same call answers the same.
    pub fn call(
        &mut self,
        caller: &Caller,
        call: &Call,
        key: Option<&str>,
        now_ms: u64,
    ) -> Result<Value, Refusal> {
        let grant = self.grants.get(&caller.grant_id).ok_or(Refusal::UnknownGrant)?.clone();
        authorize(&grant, caller, !call.is_read(), now_ms)?;
        if call.is_read() {
            return self.read(&grant, call);
        }
        let key = key.filter(|k| !k.is_empty()).ok_or(Refusal::NeedsIdempotencyKey)?;
        let op = op_id(&caller.principal, &grant.grant_id, key);
        if let Some((first, outcome)) = self.receipts.get(&op) {
            return if first == call {
                Ok(outcome.clone())
            } else {
                Err(Refusal::IdempotencyConflict)
            };
        }
        let outcome = self.write(&grant, call, &op)?;
        let record = Record::Receipt {
            op_id: op,
            principal: caller.principal.clone(),
            grant_id: grant.grant_id.clone(),
            call: call.clone(),
            outcome: outcome.clone(),
        };
        self.ledger.append(&record).map_err(|e| Refusal::Ledger(e.to_string()))?;
        self.apply(&record);
        Ok(outcome)
    }

    /// Destroy every disposable computer whose grant lapsed or was revoked; a computer created
    /// with `retain` keeps its data. Returns the computers destroyed.
    pub fn sweep(&mut self, now_ms: u64) -> Vec<String> {
        let mut lapsed: Vec<(String, String)> = self
            .computers
            .iter()
            .filter(|(_, c)| !c.released && !c.retain)
            .filter(|(_, c)| {
                self.grants.get(&c.grant_id).is_none_or(|g| g.revoked || now_ms >= g.expires_at_ms)
            })
            .map(|(id, c)| (id.clone(), c.grant_id.clone()))
            .collect();
        lapsed.sort();
        let mut swept = Vec::new();
        for (compute, grant_id) in lapsed {
            if self.executor.destroy(&compute).is_err() {
                continue;
            }
            let record = Record::Swept { compute: compute.clone(), grant_id };
            if self.ledger.append(&record).is_ok() {
                self.apply(&record);
                swept.push(compute);
            }
        }
        swept
    }

    fn owned(&self, grant: &Grant, compute: &str) -> Result<&Computer, Refusal> {
        // A computer of another grant is unknown here, never "forbidden": no existence leak.
        let computer = self
            .computers
            .get(compute)
            .filter(|c| c.grant_id == grant.grant_id)
            .ok_or(Refusal::UnknownCompute)?;
        if computer.released {
            return Err(Refusal::Released);
        }
        Ok(computer)
    }

    fn job_compute(&self, grant: &Grant, job: &str) -> Result<String, Refusal> {
        let compute = self.jobs.get(job).ok_or(Refusal::UnknownJob)?;
        match self.computers.get(compute) {
            Some(c) if c.grant_id == grant.grant_id => Ok(compute.clone()),
            _ => Err(Refusal::UnknownJob),
        }
    }

    fn read(&self, grant: &Grant, call: &Call) -> Result<Value, Refusal> {
        match call {
            Call::Status { compute } => {
                let c = self
                    .computers
                    .get(compute)
                    .filter(|c| c.grant_id == grant.grant_id)
                    .ok_or(Refusal::UnknownCompute)?;
                let mut jobs: Vec<Value> = self
                    .jobs
                    .iter()
                    .filter(|(_, owner)| *owner == compute)
                    .map(|(job, _)| {
                        let state = self.executor.job_state(job).map(JobState::label);
                        json!({"job": job, "state": state})
                    })
                    .collect();
                jobs.sort_by(|a, b| a["job"].as_str().cmp(&b["job"].as_str()));
                Ok(json!({
                    "compute": compute,
                    "repo": c.repo,
                    "vcpu": c.vcpu,
                    "retain": c.retain,
                    "released": c.released,
                    "jobs": jobs,
                }))
            }
            Call::Output { job, cursor, limit } => {
                self.job_compute(grant, job)?;
                let limit = limit.map_or(MAX_OUTPUT_PAGE, |l| (l as usize).min(MAX_OUTPUT_PAGE));
                let (text, next) =
                    self.executor.output(job, *cursor, limit).ok_or(Refusal::UnknownJob)?;
                let state = self.executor.job_state(job).unwrap_or(JobState::Running);
                let done = state != JobState::Running
                    && self.executor.output(job, next, 1).is_none_or(|(t, _)| t.is_empty());
                Ok(
                    json!({"job": job, "text": text, "next_cursor": next, "state": state.label(), "done": done}),
                )
            }
            Call::Create { .. }
            | Call::Exec { .. }
            | Call::Cancel { .. }
            | Call::Release { .. } => Err(Refusal::BadArguments(
                "a write needs an idempotency key and a current epoch".to_owned(),
            )),
        }
    }

    fn write(&mut self, grant: &Grant, call: &Call, op: &str) -> Result<Value, Refusal> {
        match call {
            Call::Create { repo, vcpu, minutes, retain } => {
                if !grant.repos.iter().any(|r| r == repo) {
                    return Err(Refusal::RepoOutOfScope(repo.clone()));
                }
                if *vcpu == 0 || *minutes == 0 {
                    return Err(Refusal::BadArguments(
                        "vcpu and minutes are at least 1".to_owned(),
                    ));
                }
                let asked = u64::from(*vcpu) * u64::from(*minutes);
                let left = self.budget_left(&grant.grant_id).unwrap_or(0);
                if asked > left {
                    return Err(Refusal::OverBudget { left, asked });
                }
                let compute =
                    self.executor.provision(op, repo, *vcpu).map_err(Refusal::Executor)?;
                Ok(json!({"op_id": op, "compute": compute, "reserved": asked, "retain": retain}))
            }
            Call::Exec { compute, argv } => {
                self.owned(grant, compute)?;
                if argv.is_empty() {
                    return Err(Refusal::BadArguments("argv is empty".to_owned()));
                }
                let job = self.executor.exec(op, compute, argv).map_err(Refusal::Executor)?;
                Ok(json!({"op_id": op, "compute": compute, "job": job}))
            }
            Call::Cancel { job } => {
                let compute = self.job_compute(grant, job)?;
                self.owned(grant, &compute)?;
                self.executor.cancel(job).map_err(Refusal::Executor)?;
                Ok(json!({"op_id": op, "job": job, "state": "cancelled"}))
            }
            Call::Release { compute } => {
                self.owned(grant, compute)?;
                self.executor.destroy(compute).map_err(Refusal::Executor)?;
                Ok(json!({"op_id": op, "compute": compute, "released": true}))
            }
            Call::Status { .. } | Call::Output { .. } => {
                Err(Refusal::BadArguments("a read writes no receipt".to_owned()))
            }
        }
    }

    fn apply(&mut self, record: &Record) {
        match record {
            Record::Receipt { op_id, grant_id, call, outcome, .. } => {
                self.receipts.insert(op_id.clone(), (call.clone(), outcome.clone()));
                match call {
                    Call::Create { repo, vcpu, minutes, retain } => {
                        if let Some(id) = outcome["compute"].as_str() {
                            self.computers.insert(
                                id.to_owned(),
                                Computer {
                                    grant_id: grant_id.clone(),
                                    repo: repo.clone(),
                                    vcpu: *vcpu,
                                    retain: *retain,
                                    released: false,
                                },
                            );
                            *self.spent.entry(grant_id.clone()).or_default() +=
                                u64::from(*vcpu) * u64::from(*minutes);
                        }
                    }
                    Call::Exec { compute, .. } => {
                        if let Some(job) = outcome["job"].as_str() {
                            self.jobs.insert(job.to_owned(), compute.clone());
                        }
                    }
                    Call::Release { compute } => {
                        if let Some(c) = self.computers.get_mut(compute) {
                            c.released = true;
                        }
                    }
                    Call::Cancel { .. } | Call::Status { .. } | Call::Output { .. } => {}
                }
            }
            Record::Swept { compute, .. } => {
                if let Some(c) = self.computers.get_mut(compute) {
                    c.released = true;
                }
            }
        }
    }
}
