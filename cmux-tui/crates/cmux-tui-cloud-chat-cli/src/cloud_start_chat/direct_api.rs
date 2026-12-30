use super::*;

/// The real cmux API: wire ops for the machines, the client session (or exec route) for exec.
pub(crate) struct Api {
    pub(crate) runtime: tokio::runtime::Runtime,
    pub(crate) http: reqwest::Client,
    pub(crate) base: String,
    pub(crate) exec_client: reqwest::Client,
    pub(crate) scope: cmux_cloud_client::machine::Scope,
    pub(crate) credential: String,
    pub(crate) team: Option<String>,
    pub(crate) sessions: HashMap<String, (cmux_cloud_api::session::Session, Instant)>,
    /// Machines on a provider with no client sessions: the exec route.
    pub(crate) route_only: Vec<String>,
    /// The last create's [`spare_origin`].
    pub(crate) last_create: Option<Value>,
}

/// A client session is minted for this long and reused for most of it.
pub(crate) const SESSION_TTL_S: u64 = 900;
pub(crate) const SESSION_REUSE: Duration = Duration::from_secs(600);

pub(crate) fn api_error(error: cmux_cloud_client::ApiError) -> Value {
    json!({
        "code": error.code.unwrap_or_else(|| "cloud.unreachable".to_owned()),
        "message": format!("cmux: {}", error.message),
        "retryable": error.retryable,
    })
}

/// How a create's answer says its machine came (the platform's `spare_path` and `claim`, CloudCore withSpareAnswer):
/// `from` is `spare` (a warm spare: `path` running or resumed), `fresh` (made new: `fallback` says why no spare), or
/// `unknown` (the answer names no claim: a replayed create, or a caller the platform hands no spare).
pub fn spare_origin(answer: &Value) -> Value {
    let claim = answer.get("claim");
    let path = claim
        .and_then(|c| c.get("path"))
        .or_else(|| answer.get("spare_path"))
        .and_then(Value::as_str);
    let from = match path {
        Some("running" | "resumed") => "spare",
        Some("created") => "fresh",
        _ => "unknown",
    };
    let fallback = claim
        .and_then(|c| c.get("fallback"))
        .filter(|v| !v.is_null())
        .or_else(|| answer.get("spare_fallback").filter(|v| !v.is_null()));
    let mut origin = serde_json::Map::new();
    origin.insert("from".into(), json!(from));
    if let Some(path) = path {
        origin.insert("path".into(), json!(path));
    }
    if let Some(fallback) = fallback {
        origin.insert("fallback".into(), fallback.clone());
    }
    if let Some(ms) = claim.and_then(|c| c.get("ms")).filter(|v| v.is_number()) {
        origin.insert("claim_ms".into(), ms.clone());
    }
    Value::Object(origin)
}

/// cloud.machine.create read whole: the generated result keeps only `machine`, and the claim fields
/// ([`spare_origin`]) ride beside it.
pub(crate) struct CreateWhole;

impl cmux_cloud_wire::Op for CreateWhole {
    const NAME: &'static str = <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::NAME;
    const CLASS: cmux_cloud_wire::WireClass =
        <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::CLASS;
    const IDEMPOTENCY: cmux_cloud_wire::WireIdempotency =
        <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::IDEMPOTENCY;
    const OWNER: &'static str =
        <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::OWNER;
    const RISK: &'static str = <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::RISK;
    const PRINCIPALS: &'static [cmux_cloud_wire::WirePrincipal] =
        <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::PRINCIPALS;
    type Params = DirectCreateParams;
    type Result = Value;
    type Error = <cmux_cloud_wire::CloudMachineCreateOp as cmux_cloud_wire::Op>::Error;
}

/// The generated catalog predates the provider extension. Keep the wire shape local until the
/// catalog is regenerated; serde preserves the backend's optional field without changing the
/// shared generated protocol types.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DirectCreateParams {
    #[serde(flatten)]
    pub(crate) machine: cmux_cloud_wire::CloudMachineCreateParams,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) provider: Option<String>,
}

pub(super) fn row_of(machine: cmux_cloud_wire::CloudMachine) -> Row {
    Row {
        id: machine.id,
        name: machine.name,
        status: machine.status.as_str().to_owned(),
        host: machine.host,
        created_at: Some(machine.created_at),
        running_since: machine.running_since.flatten(),
        size: Some(json!({
            "cpu": machine.size.cpu,
            "memory_mb": machine.size.memory_mb,
            "disk_mb": machine.size.disk_mb,
        })),
    }
}

impl Api {
    /// From `CMUX_CLOUD_API_URL`, `CMUX_CLOUD_ACCESS_TOKEN` and `CMUX_CLOUD_TEAM` (`env`).
    pub(crate) fn from_env(env: impl Fn(&str) -> Option<String>) -> Result<Self, Value> {
        let set = |key: &str| env(key).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
        let usage = |message: String| error("usage.invalid", message);
        let api = set("CMUX_CLOUD_API_URL").ok_or_else(|| {
            usage(
                "CMUX_CLOUD_ACCESS_TOKEN is set: name its cmux API with CMUX_CLOUD_API_URL".into(),
            )
        })?;
        let api = cmux_cloud_api::session::secure_origin(&api).map_err(usage)?;
        let credential = crate::host::env_credential(&env)
            .ok_or_else(|| usage("no CMUX_CLOUD_ACCESS_TOKEN or CMUX_TOKEN".into()))?;
        let team = set("CMUX_CLOUD_TEAM");
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
        let ua = concat!("cmux/", env!("CARGO_PKG_VERSION"), " start-chat-direct");
        let (base, http) = cmux_cloud_client::http(
            &api,
            Some(&credential),
            team.as_deref(),
            ua,
            Duration::from_secs(60),
        )
        .map_err(|e| usage(e.to_string()))?;
        let exec_client = cmux_egress::client_builder("cmux_tui::cli::cloud_start_chat::direct")
            .default_headers(cmux_build_space::headers().map_err(|e| usage(e.to_string()))?)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(ua)
            .build()
            .map_err(|e| usage(e.to_string()))?;
        let scope = cmux_cloud_client::machine::Scope::new(&api, team.as_deref())
            .map_err(|e| usage(e.to_string()))?;
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| error("cloud.unreachable", e.to_string()))?;
        Ok(Self {
            runtime,
            http,
            base,
            exec_client,
            scope,
            credential,
            team,
            sessions: HashMap::new(),
            route_only: Vec::new(),
            last_create: None,
        })
    }

    pub(crate) fn call<O: cmux_cloud_wire::Op>(
        &self,
        params: O::Params,
        key: Option<&str>,
    ) -> Result<O::Result, Value> {
        // A same-key retry of an answer lost on the way never makes a second machine.
        for attempt in 0..3 {
            let answer = self.runtime.block_on_erased(cmux_cloud_client::ops::call::<O>(
                &self.http,
                &self.base,
                params.clone(),
                key,
                None,
            ));
            match answer.and_then(cmux_cloud_client::ops::Answer::into_result) {
                Ok(value) => return Ok(value),
                Err(e) if e.retryable && attempt < 2 => {
                    let wait = e.retry_after.unwrap_or(Duration::from_secs(3));
                    std::thread::sleep(wait.min(Duration::from_secs(20)));
                }
                Err(e) => return Err(api_error(e)),
            }
        }
        Err(error("cloud.unreachable", "cmux: the cmux API did not answer"))
    }
}

impl Cloud for Api {
    fn list(&mut self) -> Result<Vec<Row>, Value> {
        use cmux_cloud_wire::{CloudMachineListOp, CloudMachineListParams};
        let mut rows = Vec::new();
        let mut cursor = None;
        for _ in 0..20 {
            let page = self.call::<CloudMachineListOp>(
                CloudMachineListParams { cursor: cursor.take(), limit: Some(100) },
                None,
            )?;
            rows.extend(page.machines.into_iter().map(row_of));
            match page.next_cursor {
                Some(next) if !next.is_empty() => cursor = Some(next),
                _ => break,
            }
        }
        Ok(rows)
    }

    fn get(&mut self, machine: &str) -> Result<Row, Value> {
        use cmux_cloud_wire::{CloudMachineGetOp, CloudMachineGetParams};
        self.call::<CloudMachineGetOp>(CloudMachineGetParams { machine: machine.to_owned() }, None)
            .map(row_of)
    }

    fn create(&mut self, name: &str, key: &str, provider: Option<&str>) -> Result<Row, Value> {
        use cmux_cloud_wire::{CloudMachineCreateParams, CloudMachineSize};
        let (cpu, memory_mb, disk_mb) = crate::host::cloud_journey_start_size_from_env();
        let params = DirectCreateParams {
            machine: CloudMachineCreateParams {
                name: Some(name.to_owned()),
                size: CloudMachineSize {
                    cpu: Some(cpu),
                    memory_mb: Some(memory_mb),
                    disk_mb: Some(disk_mb),
                },
                image: None,
                from_snapshot: None,
                origin: None,
                ttl_seconds: None,
            },
            provider: provider.map(str::to_owned),
        };
        let whole = self.call::<CreateWhole>(params, Some(key))?;
        self.last_create = Some(spare_origin(&whole));
        let machine = whole.get("machine").cloned().unwrap_or(Value::Null);
        serde_json::from_value::<cmux_cloud_wire::CloudMachine>(machine).map(row_of).map_err(|e| {
            error("cloud.bad_answer", format!("cmux: the create's machine did not parse: {e}"))
        })
    }

    fn start(&mut self, machine: &str, key: &str) -> Result<Row, Value> {
        use cmux_cloud_wire::{CloudMachineStartOp, CloudMachineStartParams};
        self.call::<CloudMachineStartOp>(
            CloudMachineStartParams { machine: machine.to_owned() },
            Some(key),
        )
        .map(|started| row_of(started.machine))
    }

    fn pause(&mut self, machine: &str, key: &str) -> Result<Row, Value> {
        use cmux_cloud_wire::{CloudMachinePauseOp, CloudMachinePauseParams};
        self.call::<CloudMachinePauseOp>(
            CloudMachinePauseParams { machine: machine.to_owned() },
            Some(key),
        )
        .map(|paused| row_of(paused.machine))
    }

    fn delete(&mut self, machine: &str, key: &str) -> Result<(), Value> {
        use cmux_cloud_wire::{CloudMachineDeleteOp, CloudMachineDeleteParams};
        match self.call::<CloudMachineDeleteOp>(
            CloudMachineDeleteParams { machine: machine.to_owned() },
            Some(key),
        ) {
            Ok(_) => Ok(()),
            // A retry whose first delete landed, or a machine already gone: deleted either way.
            Err(e) if at(&e, "code") == "cloud.machine.not_found" => Ok(()),
            Err(e) => Err(e),
        }
    }

    fn exec(&mut self, machine: &str, command: &str, timeout_ms: u64) -> Result<Value, Value> {
        use cmux_cloud_api::session::{mint_session, redact};
        let handle =
            self.scope.machine(machine).map_err(|e| error("usage.invalid", e.to_string()))?;
        let fail = |message: String| error("cloud.exec_failed", format!("cmux: {message}"));
        let direct = self.route_only.iter().any(|id| id == machine);
        let stale = self.sessions.get(machine).is_none_or(|(_, at)| at.elapsed() > SESSION_REUSE);
        if !direct && stale {
            match self.runtime.block_on_erased(mint_session(
                &self.exec_client,
                &self.scope,
                &self.credential,
                &handle,
                Some(SESSION_TTL_S),
            )) {
                Ok(session) => {
                    self.sessions.insert(machine.to_owned(), (session, Instant::now()));
                }
                Err(refusal) if refusal.code == "cloud.provider.unsupported" => {
                    self.route_only.push(machine.to_owned());
                }
                Err(refusal) => {
                    return Err(
                        json!({"code": refusal.code, "message": format!("cmux: {}", refusal.message), "retryable": false}),
                    );
                }
            }
        }
        let route_only = self.route_only.iter().any(|id| id == machine);
        let session = self.sessions.get(machine).map(|(s, _)| s).filter(|_| !route_only);
        let answer = match session {
            Some(s) => crate::host::cloud_client_session_exec(
                &self.runtime,
                &self.exec_client,
                s,
                command,
                timeout_ms,
            ),
            _ => crate::host::cloud_client_session_exec_route(
                &self.runtime,
                &self.exec_client,
                &self.scope,
                &self.credential,
                &handle,
                command,
                timeout_ms,
            ),
        }
        .map_err(fail)?;
        let token = session.map(|s| s.token.as_str()).unwrap_or("");
        Ok(json!({
            "machine_id": machine,
            "exit_code": answer.exit_code,
            "stdout": redact(&answer.stdout, token, &self.credential),
            "stderr": redact(&answer.stderr, token, &self.credential),
        }))
    }

    fn last_create(&self) -> Option<Value> {
        self.last_create.clone()
    }
    fn team(&self) -> Option<String> {
        self.team.clone()
    }

    fn launch_credential(&self, agent: &str) -> Option<(String, String)> {
        let names: &[&str] = match agent {
            "claude" => &["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"],
            _ => return None,
        };
        names.iter().find_map(|name| {
            std::env::var(name)
                .ok()
                .map(|v| v.trim().to_owned())
                .filter(|v| !v.is_empty())
                .map(|v| ((*name).to_owned(), v))
        })
    }
}
