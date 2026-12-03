//! What a red wait names: each failing check with the step that failed in it, so the agent
//! that waited opens the right log instead of reading every job to find it.
//!
//! A check run GitHub Actions made is a job, and its id is the job's
//! (`GET /repos/O/R/actions/jobs/ID` lists its steps); a workflow run lists its jobs
//! (`GET /repos/O/R/actions/runs/ID/jobs`). A check another app posted has no steps: its name
//! and link are what there is. The reads go through the wait's own reader (the same token, the
//! same conditional cache); one that fails leaves the check named without a step, never a
//! different verdict.

use serde_json::{Value, json};

/// The most failing checks a red wait reads the steps of (one read each).
pub const MAX_NAMED: usize = 5;

/// One failing check.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Failure {
    pub check: String,
    /// The first step that failed, when the check is a GitHub Actions job.
    pub step: Option<String>,
    pub url: Option<String>,
}

impl Failure {
    pub fn json(&self) -> Value {
        json!({"check": self.check, "step": self.step, "url": self.url})
    }

    /// `build › step "cargo test"`.
    pub fn line(&self) -> String {
        match &self.step {
            Some(step) => format!("{} › step {step:?}", self.check),
            None => self.check.clone(),
        }
    }
}

fn bad(conclusion: &Value) -> bool {
    matches!(conclusion.as_str(), Some("failure" | "timed_out" | "startup_failure"))
}

/// The first failing step of a job, else its first cancelled one (a job that timed out
/// cancels the step it was in).
pub fn failed_step(job: &Value) -> Option<String> {
    let steps = job["steps"].as_array()?;
    let named = |want: &dyn Fn(&Value) -> bool| {
        steps.iter().find(|s| want(&s["conclusion"])).and_then(|s| s["name"].as_str())
    };
    named(&bad).or_else(|| named(&|c| c.as_str() == Some("cancelled"))).map(str::to_owned)
}

/// A failing check run, before its steps are read.
pub fn of_check(run: &Value) -> Failure {
    Failure {
        check: run["name"].as_str().unwrap_or("check").to_owned(),
        step: None,
        url: run["html_url"].as_str().map(str::to_owned),
    }
}

/// The job id of a check run GitHub Actions made.
pub fn job_id(run: &Value) -> Option<u64> {
    (run.pointer("/app/slug").and_then(Value::as_str) == Some("github-actions"))
        .then(|| run["id"].as_u64())
        .flatten()
}

fn of_job(job: &Value) -> Failure {
    Failure {
        check: job["name"].as_str().unwrap_or("job").to_owned(),
        step: failed_step(job),
        url: job["html_url"].as_str().map(str::to_owned),
    }
}

/// A workflow run's failures from its job list: the jobs that failed, each with its step; a
/// run that was only cancelled names the cancelled ones.
pub fn of_run(jobs: &Value) -> Vec<Failure> {
    let list = jobs["jobs"].as_array().map_or(&[][..], Vec::as_slice);
    let pick = |want: &dyn Fn(&Value) -> bool| -> Vec<Failure> {
        list.iter().filter(|j| want(&j["conclusion"])).map(of_job).collect()
    };
    let failed = pick(&bad);
    if failed.is_empty() { pick(&|c| c.as_str() == Some("cancelled")) } else { failed }
}
