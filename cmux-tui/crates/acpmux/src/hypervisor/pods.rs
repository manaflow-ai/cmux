//! The plain-pod driver: each slot is a pod on this host, a systemd slice whose init runs in
//! `bwrap`, instead of a KVM guest. For a host that cannot run VMs, or many small lanes on one
//! VM. Pods have no RAM image to save, so a disk pause stops the init and keeps the root: it
//! reports `Stopped`, never `Saved`.
//!
//! The pods themselves are the `cmux-pool-pod` program's (from PATH, or `$CMUX_POOL_POD_BIN`):
//! each verb is one run of it, one JSON request on stdin and one JSON reply on stdout. A join
//! token goes to its environment by name, never into an argv or the request. Without the
//! program every verb fails and says so.

use super::{HypervisorDriver, PauseMode, Slot, SlotName, SlotSpec, SlotState};
use anyhow::{Context as _, Result, anyhow, bail};
use serde_json::{Value, json};

/// Runs the program once: the request, the environment pairs it is handed, and its reply.
pub type Program = Box<dyn Fn(&Value, &[(&str, &str)]) -> Result<Value> + Send + Sync>;

pub struct PodsDriver {
    /// The pods dir, the init and the variables and paths every pod gets: sent with each verb.
    base: Value,
    program: Program,
}

/// Where the pods live and what each one boots.
#[derive(Clone, Debug, Default)]
pub struct PodsConfig {
    pub dir: String,
    /// The program each pod's holder runs, and its arguments (`sleep infinity` when unset).
    pub init: Option<(String, Vec<String>)>,
    /// Variables of this process's environment handed to each pod's init by name.
    pub pass_env: Vec<String>,
    /// Host paths every pod sees read-only at their own path.
    pub binds: Vec<String>,
}

impl PodsDriver {
    pub fn new(config: PodsConfig) -> Self {
        Self::with_program(config, Box::new(run_program))
    }

    pub fn with_program(config: PodsConfig, program: Program) -> Self {
        let mut base = json!({
            "dir": config.dir.trim_end_matches('/'),
            "passEnv": config.pass_env,
            "binds": config.binds,
        });
        if let Some((program, args)) = config.init {
            base["init"] = json!({ "program": program, "args": args });
        }
        Self { base, program }
    }

    fn ask(
        &self,
        verb: &str,
        slot: Option<&SlotName>,
        extra: Value,
        env: &[(&str, &str)],
    ) -> Result<Value> {
        let mut request = self.base.clone();
        request["verb"] = json!(verb);
        if let Some(slot) = slot {
            request["slot"] = json!(slot.as_str());
        }
        if let (Some(r), Value::Object(more)) = (request.as_object_mut(), extra) {
            r.extend(more);
        }
        let reply = (self.program)(&request, env)?;
        if let Some(error) = reply.get("error").and_then(Value::as_str) {
            bail!("{error}");
        }
        Ok(reply)
    }

    fn state_of(reply: &Value) -> Result<SlotState> {
        state(reply.get("state").and_then(Value::as_str).unwrap_or_default())
    }
}

fn state(s: &str) -> Result<SlotState> {
    match s {
        "running" => Ok(SlotState::Running),
        "paused" => Ok(SlotState::Paused),
        "stopped" => Ok(SlotState::Stopped),
        other => Err(anyhow!("cmux-pool-pod answered state {other:?}")),
    }
}

impl HypervisorDriver for PodsDriver {
    fn create(&self, name: &SlotName, spec: &SlotSpec) -> Result<SlotState> {
        // A pod's disk is the host's; `disk_gib` has nothing to size.
        // A hub-minted join token goes to the program's environment by name, never an argv: the
        // pod's init redeems it (`acpmux machine join` on stdin) and the pod joins as its own machine.
        let join = spec.join.as_ref().map(|j| j.env());
        let env: &[(&str, &str)] = match &join {
            Some(pairs) => pairs,
            None => &[],
        };
        let names: Vec<&str> = env.iter().map(|(k, _)| *k).collect();
        let extra = json!({ "vcpus": spec.vcpus, "memoryMib": spec.memory_mib, "env": names });
        Self::state_of(&self.ask("create", Some(name), extra, env)?)
    }

    fn pause(&self, name: &SlotName, mode: PauseMode) -> Result<SlotState> {
        let mode = match mode {
            PauseMode::Memory => "memory",
            PauseMode::Disk => "disk",
        };
        Self::state_of(&self.ask("pause", Some(name), json!({ "mode": mode }), &[])?)
    }

    fn resume(&self, name: &SlotName) -> Result<SlotState> {
        Self::state_of(&self.ask("resume", Some(name), json!({}), &[])?)
    }

    fn destroy(&self, name: &SlotName) -> Result<()> {
        self.ask("destroy", Some(name), json!({}), &[]).map(drop)
    }

    fn list(&self) -> Result<Vec<Slot>> {
        let reply = self.ask("list", None, json!({}), &[])?;
        let slots =
            reply.get("slots").and_then(Value::as_array).context("cmux-pool-pod list: no slots")?;
        let mut out = Vec::new();
        for s in slots {
            // A pod name the host agent cannot address is not one of its slots.
            let Some(name) =
                s.get("name").and_then(Value::as_str).and_then(|n| SlotName::parse(n).ok())
            else {
                continue;
            };
            out.push(Slot {
                name,
                state: state(s.get("state").and_then(Value::as_str).unwrap_or_default())?,
            });
        }
        Ok(out)
    }
}

fn run_program(request: &Value, env: &[(&str, &str)]) -> Result<Value> {
    let path = std::env::var_os("CMUX_POOL_POD_BIN").unwrap_or_else(|| "cmux-pool-pod".into());
    run_program_at(&path, request, env)
}

/// One run of the program; the host agent's loop is synchronous, so this waits for it.
fn run_program_at(
    path: impl AsRef<std::ffi::OsStr>,
    request: &Value,
    env: &[(&str, &str)],
) -> Result<Value> {
    use std::io::Write as _;
    let path = path.as_ref();
    let mut child = cmux_process::Command::new(&path)
        .envs(env.iter().copied())
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::piped())
        .spawn()
        .with_context(|| {
            format!("run {} (the plain-pod driver's program)", path.to_string_lossy())
        })?;
    if let Some(mut input) = child.stdin.take() {
        input.write_all(request.to_string().as_bytes()).context("cmux-pool-pod stdin")?;
    }
    let out = child.wait_with_output().context("cmux-pool-pod")?;
    match serde_json::from_slice::<Value>(&out.stdout) {
        Ok(reply) => Ok(reply),
        Err(_) => bail!(
            "cmux-pool-pod exited {}: {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        ),
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "pods_tests.rs"]
mod tests;
