//! `cmux inference setup --machine vm_…`: how a Cloud machine's Codex reaches a model, chosen and checked.
//!
//! Leo, 2026-11-07: "we want to be able to have you do that AUTOMATICALLY. that's our cloud product. [...] an
//! alternate, slightly less ergo route but still ok is just like... well we just help the user go through the
//! login and they enter the confirmation on their own computer and such."
//!
//! Two paths, in that order:
//! - **gateway** (automatic): the team's `cmux inference gateway` serves the machine's model calls; the machine
//!   holds no login. Setup reads the team's gateway state and checks the path with one real call from the machine
//!   (`GET https://coderouter.cmux.internal/v1/models`, which the edge sends to the gateway and the gateway to the
//!   provider).
//! - **device** (the fallback, offered when the gateway path is not ready, or chosen with `--path device`): the
//!   machine runs the provider's own sign-in, `codex login --device-auth`. Setup shows its link and one-time code;
//!   the person approves on their own computer, and the machine then holds its own login, made on it. No token is
//!   copied, and Codex refreshes it there. Owner machines only, as the image's own-login rule (`agent-auth.sh`).
//!
//! Every step on the machine is one exec as its work user through the cmux API (`cloud machine-io`'s route).
//! Nothing here prints or logs a token; the device code is the provider's one-time code, shown to the person.

use crate::block_on::BlockOnErased as _;
use std::io::Write as _;
use std::time::Duration;

use serde_json::Value;

use super::cloud_client_session::secure_origin;
use super::inference_gateway::{TokenSource, backend_token};
use cmux_cloud_api::machine_io::{Op, Request, RouteChoice, perform};
use cmux_cloud_api::session::valid_machine;

const PLACEHOLDER: &str = "cmux-vm-edge-placeholder";
/// How long the person has to approve the device login (Codex's code lives 15 minutes).
const DEVICE_WAIT: Duration = Duration::from_secs(15 * 60);
// timeout: not a deadline: the pace of polls over exec (no push); each loop has its deadline.
const POLL: Duration = Duration::from_secs(3);
/// A path in the Cloud machine's own cache folder (its work user's, on the machine: no state root of this computer).
macro_rules! guest_cache {
    ($name:literal) => {
        concat!("$HOME/.cache/cmux/", $name)
    };
}
const LOG: &str = guest_cache!("inference-login-codex.log");

const HELP: &str = "\
cmux inference setup: choose and check how a Cloud machine's Codex reaches a model.

Usage:
  cmux inference setup --machine vm_... [--path auto|gateway|device]
                       [--gateway-machine vm_... --upstream URL [--upstream-key-file PATH]]
                       [--api URL] [--team TEAM] [--token-file PATH | --token-command CMD]

  --gateway-machine, --upstream
                  first make that machine the team's gateway machine, in front of
                  your own subscription proxy at URL (CLIProxyAPI or your own router,
                  reachable from that machine). Running the proxy is yours.

  --path auto     (default) use the team's gateway when it answers; otherwise
                  offer a device login on the machine
  --path gateway  only check the gateway path (the machine holds no login)
  --path device   sign in on the machine itself: it runs `codex login --device-auth`,
                  you approve on your own computer, and the machine keeps its own login
";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum PathChoice {
    Auto,
    Gateway,
    Device,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Options {
    pub api: String,
    pub team: Option<String>,
    pub machine: String,
    pub path: PathChoice,
    pub token: TokenSource,
    /// Make this machine the team's gateway machine first, in front of the person's own proxy.
    pub gateway: Option<GatewayMachine>,
}

/// `--gateway-machine vm_… --upstream URL [--upstream-key-file PATH]`: the person's proxy runs on (or is reachable
/// from) that machine; it is theirs to run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct GatewayMachine {
    pub machine: String,
    pub upstream: String,
    pub key_file: Option<String>,
}

/// `Some(exit code)` when `args` is `inference setup …`.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let rest = setup_args(args)?;
    let rest = rest.as_slice();
    if rest.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return Some(0);
    }
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
    match parse(rest, &env) {
        Ok(options) => Some(run(options)),
        Err(error) => {
            eprintln!("cmux inference setup: {error}\n\n{HELP}");
            Some(2)
        }
    }
}

/// The arguments after `inference setup`, or None for another command. `--machine` here is setup's own (the chat
/// machine), not the global option that routes a command to a daemon, so the action form of the global scan keeps it.
fn setup_args(args: &[String]) -> Option<Vec<String>> {
    let (_global, command_args) = super::parse_action_globals(args).ok()?;
    match command_args.as_slice() {
        [a, b, rest @ ..] if a == "inference" && b == "setup" => Some(rest.to_vec()),
        _ => None,
    }
}

pub(super) fn parse(
    rest: &[String],
    env: &dyn Fn(&str) -> Option<String>,
) -> Result<Options, String> {
    let (mut api, mut team, mut machine, mut path, mut token) =
        (None, None, None, PathChoice::Auto, None);
    let (mut gateway_machine, mut upstream, mut key_file): (
        Option<String>,
        Option<String>,
        Option<String>,
    ) = (None, None, None);
    let mut args = rest.iter();
    while let Some(arg) = args.next() {
        let (flag, inline) = match arg.split_once('=') {
            Some((f, v)) if f.starts_with("--") => (f, Some(v.to_owned())),
            _ => (arg.as_str(), None),
        };
        let mut value = || {
            inline
                .clone()
                .or_else(|| args.next().cloned())
                .filter(|v| !v.is_empty())
                .ok_or_else(|| format!("{flag} needs a value"))
        };
        match flag {
            "--api" => api = Some(value()?),
            "--team" => team = Some(value()?),
            "--machine" => machine = Some(value()?),
            "--gateway-machine" => gateway_machine = Some(value()?),
            "--upstream" => upstream = Some(value()?),
            "--upstream-key-file" => key_file = Some(value()?),
            "--path" => {
                path = match value()?.as_str() {
                    "auto" => PathChoice::Auto,
                    "gateway" => PathChoice::Gateway,
                    "device" => PathChoice::Device,
                    other => return Err(format!("--path {other}: one of auto, gateway, device")),
                }
            }
            "--token-file" | "--token-command" => {
                let v = value()?;
                let source = if flag == "--token-file" {
                    TokenSource::File(v.into())
                } else {
                    TokenSource::Command(v)
                };
                if token.replace(source).is_some() {
                    return Err("--token-file and --token-command: pick one".into());
                }
            }
            _ => return Err(format!("unexpected argument {arg}")),
        }
    }
    // The team goes into the gateway machine's command line (make_gateway), so it is an id and nothing else.
    if team.as_deref().is_some_and(|t| {
        t.is_empty() || !t.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    }) {
        return Err("--team must be a team id (letters, digits, _ and -)".into());
    }
    let machine = machine.ok_or("--machine names the Cloud machine (vm_...)")?;
    if !valid_machine(&machine) {
        return Err("--machine must be a machine id (vm_ and 20 letters or digits)".into());
    }
    let api = api
        .or_else(|| env("CMUX_CLOUD_API_URL"))
        .ok_or("--api (or CMUX_CLOUD_API_URL) names the cmux API")?;
    let api = secure_origin(&api)?;
    // The person named this API (--api or CMUX_CLOUD_API_URL); a redirect off it is still checked.
    cmux_egress::allow_named(&api);
    let token = token.unwrap_or_else(|| {
        if super::api_tokens::env_credential(env).is_some() {
            TokenSource::Env
        } else {
            TokenSource::App
        }
    });
    let gateway = match (gateway_machine, upstream) {
        (None, None) if key_file.is_none() => None,
        (Some(m), Some(u)) => {
            if !valid_machine(&m) {
                return Err("--gateway-machine must be a machine id".into());
            }
            let url = reqwest::Url::parse(&u).map_err(|_| "--upstream is not a URL".to_owned())?;
            if !matches!(url.scheme(), "http" | "https") || url.query().is_some() || u.contains(['\'', '"', ' ']) {
                return Err("--upstream must be an http(s) URL with no query".into());
            }
            if !url.username().is_empty() || url.password().is_some() {
                return Err("--upstream takes no user or password; put the key in --upstream-key-file".into());
            }
            if key_file.as_deref().is_some_and(|k| !k.starts_with('/') || k.contains(['\'', '"', ' '])) {
                return Err("--upstream-key-file must be an absolute path on the gateway machine".into());
            }
            Some(GatewayMachine { machine: m, upstream: u, key_file })
        }
        _ => return Err("--gateway-machine and --upstream go together (your proxy, reachable from that machine)".into()),
    };
    Ok(Options { api, team, machine, path, token, gateway })
}

fn say(line: &str) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}

fn run(options: Options) -> i32 {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(r) => r,
        Err(e) => {
            eprintln!("cmux inference setup: {e}");
            return 1;
        }
    };
    runtime.block_on_erased(async {
        match setup(&options).await {
            Ok(()) => 0,
            Err(error) => {
                eprintln!("cmux inference setup: {error}");
                1
            }
        }
    })
}

struct Machine<'a> {
    http: reqwest::Client,
    options: &'a Options,
    /// The cmux API token, read again from its source when the API answers 401: a device login can wait 15 minutes,
    /// longer than a short-lived token lives (review follow-up on #37434, I37612-1).
    token: std::sync::Mutex<String>,
}

impl Machine<'_> {
    fn bearer(&self) -> String {
        self.token.lock().map(|t| t.clone()).unwrap_or_default()
    }

    /// Reads the token again from its source; false when the source cannot give another (stdin is read once) or
    /// gives the same one.
    async fn renew(&self) -> bool {
        if matches!(self.options.token, TokenSource::Stdin) {
            return false;
        }
        let Ok(fresh) = backend_token(&self.options.token, self.options.team.as_deref()).await
        else {
            return false;
        };
        let Ok(mut token) = self.token.lock() else { return false };
        let changed = *token != fresh;
        *token = fresh;
        changed
    }

    /// One cmux API call (`build` given the bearer token), with the team header and a 20 s bound; a 401 renews the
    /// token and sends it once more.
    async fn api(
        &self,
        build: impl Fn(&str) -> reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, String> {
        let send = |token: String| {
            let mut request = build(&token);
            if let Some(team) = &self.options.team {
                request = request.header("x-cmux-team", team);
            }
            // timeout: an API call that never answers fails setup with an error (or one failed check of a wait).
            request.timeout(Duration::from_secs(20)).send()
        };
        let response =
            send(self.bearer()).await.map_err(|_| "the cmux API did not answer".to_owned())?;
        if response.status() != reqwest::StatusCode::UNAUTHORIZED || !self.renew().await {
            return Ok(response);
        }
        send(self.bearer()).await.map_err(|_| "the cmux API did not answer".to_owned())
    }

    /// One command on the machine as its work user: its exit code and output.
    async fn exec(&self, command: &str, timeout_ms: u64) -> Result<(i64, String), String> {
        self.exec_on(&self.options.machine, command, timeout_ms).await
    }

    /// One command on `machine` (the chat machine, or the gateway machine) as its work user.
    async fn exec_on(
        &self,
        machine: &str,
        command: &str,
        timeout_ms: u64,
    ) -> Result<(i64, String), String> {
        let mut request = Request {
            api: self.options.api.clone(),
            credential: self.bearer(),
            team: self.options.team.clone(),
            machine: machine.to_owned(),
            op: Op::Exec,
            path: None,
            data_base64: None,
            mode: None,
            command: Some(command.to_owned()),
            timeout_ms: Some(timeout_ms),
            cache_dir: None,
            route: RouteChoice::Auto,
            app_version: None,
            local_only: false,
            max_bytes: None,
            answer_within_ms: None,
            cloud_backend: None,
        };
        let (_, mut answer) = perform(&self.http, &request, now_ms).await;
        if answer.status == 401 && self.renew().await {
            request.credential = self.bearer();
            answer = perform(&self.http, &request, now_ms).await.1;
        }
        if !(200..300).contains(&answer.status) {
            // Only the error's code: its message is the server's (or a proxy's) text and could echo a credential.
            let code: String = answer
                .body
                .pointer("/error/code")
                .and_then(Value::as_str)
                .unwrap_or("no answer")
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || "._-".contains(*c))
                .take(80)
                .collect();
            return Err(format!(
                "the machine did not run the step (HTTP {}: {code})",
                answer.status
            ));
        }
        let code = answer.body.get("exitCode").and_then(Value::as_i64).unwrap_or(-1);
        let stdout = answer.body.get("stdout").and_then(Value::as_str).unwrap_or_default();
        Ok((code, stdout.to_owned()))
    }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// The client setup's own cmux API calls go out on.
fn http_client() -> Result<reqwest::Client, String> {
    cmux_egress::client_builder("cmux_tui::cli::inference_setup")
        .default_headers(cmux_build_space::headers().map_err(|e| e.to_string())?)
        .redirect(reqwest::redirect::Policy::none())
        .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| e.to_string())
}

async fn setup(options: &Options) -> Result<(), String> {
    let token = backend_token(&options.token, options.team.as_deref()).await?;
    let http = http_client()?;
    let machine = Machine { http, options, token: std::sync::Mutex::new(token) };
    if let Some(gw) = &options.gateway {
        // Naming a gateway machine asks for the gateway path: it either works end to end or the team's routing goes
        // back to what it was. No device login is offered in its place.
        let before = make_gateway(&machine, gw).await?;
        let checked = gateway(&machine).await;
        if checked.is_err() {
            undo_gateway(&machine, gw, &before).await;
        }
        return checked;
    }
    if options.path != PathChoice::Device {
        match gateway(&machine).await {
            Ok(()) => return Ok(()),
            Err(reason) if options.path == PathChoice::Gateway => return Err(reason),
            Err(reason) => say(&format!(
                "The gateway path is not ready: {reason}\nOffering a device login instead."
            )),
        }
    }
    device(&machine).await
}

/// Names `gw.machine` as the team's gateway machine and starts `cmux inference gateway` there, in front of the
/// person's own proxy, on the machine's own short-lived token (cmux-host `gateway_token.rs`). Then waits for it.
/// On any failure after the naming, the team's earlier mode and machine come back and the gateway machine's opt-in
/// marker goes, so no machine is left routed to a gateway that never came up.
async fn make_gateway(machine: &Machine<'_>, gw: &GatewayMachine) -> Result<Before, String> {
    let state = gateway_state(machine).await?;
    let before = Before {
        mode: state.get("mode").and_then(Value::as_str).unwrap_or("off").to_owned(),
        machine: state.get("machine").and_then(Value::as_str).map(str::to_owned),
    };
    // The running gateway's command line is kept on its machine first: naming another machine retires its socket
    // ("unnamed", and it exits), and a new one on the same machine replaces it, so a failed setup starts it again.
    if before.mode == "gateway"
        && let Some(earlier) = &before.machine
    {
        let _ = machine.exec_on(earlier, KEEP_EARLIER, 30_000).await;
    }
    put_gateway(machine, "gateway", Some(&gw.machine)).await?;
    match start_gateway(machine, gw).await {
        Ok(()) => Ok(before),
        Err(e) => {
            undo_gateway(machine, gw, &before).await;
            Err(e)
        }
    }
}

/// The team's gateway mode and machine before setup named a new one.
struct Before {
    mode: String,
    machine: Option<String>,
}

/// The running gateway's pid file, its command line kept by setup (NUL-separated, as /proc gives it), and the pid
/// file of the one setup is starting until it comes online.
const GATEWAY_PID: &str = guest_cache!("inference-gateway.pid");
const GATEWAY_EARLIER: &str = guest_cache!("inference-gateway.earlier");
const GATEWAY_NEW_PID: &str = guest_cache!("inference-gateway.pid.new");
const GATEWAY_LOG: &str = guest_cache!("inference-gateway.log");
const GATEWAY_MARKER: &str = "$HOME/.config/cmux/inference-gateway/enabled";

/// Run on the earlier gateway machine before setup names another: keeps the running gateway's command line.
const KEEP_EARLIER: &str = concat!(
    "p=\"",
    guest_cache!("inference-gateway.pid"),
    "\"; e=\"",
    guest_cache!("inference-gateway.earlier"),
    "\"; rm -f \"$e\"; [ -f \"$p\" ] && q=$(cat \"$p\") && kill -0 \"$q\" 2>/dev/null && cp \"/proc/$q/cmdline\" \"$e\"; true"
);

/// Stops the gateway setup started on `gw.machine`, gives the team its earlier mode and machine, and starts the
/// earlier gateway again from its kept command line when it is no longer running (it was replaced or retired). The
/// opt-in marker stays on a machine that was already the gateway machine, which keeps its gateway token coming.
async fn undo_gateway(machine: &Machine<'_>, gw: &GatewayMachine, before: &Before) {
    let earlier = before.machine.as_deref().filter(|_| before.mode == "gateway");
    let marker = if earlier == Some(gw.machine.as_str()) {
        String::new()
    } else {
        format!(" \"{GATEWAY_MARKER}\"")
    };
    let undo = format!(
        "n=\"{GATEWAY_NEW_PID}\"; [ -f \"$n\" ] && kill \"$(cat \"$n\")\" 2>/dev/null; rm -f \"$n\"{marker}"
    );
    let _ = machine.exec_on(&gw.machine, &undo, 30_000).await;
    if put_gateway(machine, &before.mode, before.machine.as_deref()).await.is_err() {
        say(&format!(
            "Could not set the team's gateway back to {}; run `cmux inference setup` again.",
            before.mode
        ));
        return;
    }
    if let Some(earlier) = earlier {
        match machine.exec_on(earlier, &restart_earlier(), 30_000).await {
            Ok((0, out)) if out.contains("restarted") => {
                say(&format!("Started the earlier inference gateway on {earlier} again."));
            }
            Ok((0, _)) => {}
            _ => say(&format!(
                "Could not start the earlier inference gateway on {earlier} again; run `cmux inference setup` again."
            )),
        }
    }
}

/// Run on the earlier gateway machine after a failed setup: its gateway, when it no longer runs, starts again from
/// the kept command line, with its marker (bash execs into it, so the pid file names the gateway itself; the kept file
/// stays until the next setup, as the start reads it after this returns). Prints `restarted` when it did.
fn restart_earlier() -> String {
    format!(
        "p=\"{GATEWAY_PID}\"; e=\"{GATEWAY_EARLIER}\"; [ -s \"$e\" ] || exit 0; \
         if [ -f \"$p\" ] && kill -0 \"$(cat \"$p\")\" 2>/dev/null; then rm -f \"$e\"; exit 0; fi; \
         mkdir -p \"$(dirname \"{GATEWAY_MARKER}\")\" && touch \"{GATEWAY_MARKER}\" || exit 1; \
         nohup bash -c 'mapfile -d \"\" -t a < \"$1\"; exec \"${{a[@]}}\"' sh \"$e\" \
           >> \"{GATEWAY_LOG}\" 2>&1 < /dev/null & \
         echo $! > \"$p\"; echo restarted"
    )
}

/// The team's gateway state (`gateway` in GET /v1/cloud/inference-gateway).
async fn gateway_state(machine: &Machine<'_>) -> Result<Value, String> {
    let url = format!("{}/v1/cloud/inference-gateway", machine.options.api);
    let v: Value = machine
        .api(|token| machine.http.get(&url).bearer_auth(token))
        .await?
        .json()
        .await
        .map_err(|_| "the cmux API's answer was not JSON".to_owned())?;
    Ok(v.get("gateway").cloned().unwrap_or(Value::Null))
}

async fn put_gateway(machine: &Machine<'_>, mode: &str, gw: Option<&str>) -> Result<(), String> {
    let url = format!("{}/v1/cloud/inference-gateway", machine.options.api);
    let body = serde_json::json!({"mode": mode, "machine": gw});
    let status =
        machine.api(|token| machine.http.put(&url).bearer_auth(token).json(&body)).await?.status();
    if !status.is_success() {
        return Err(format!(
            "the cmux API refused to set the team's gateway (HTTP {})",
            status.as_u16()
        ));
    }
    Ok(())
}

async fn start_gateway(machine: &Machine<'_>, gw: &GatewayMachine) -> Result<(), String> {
    let o = machine.options;
    let mut key =
        gw.key_file.as_deref().map(|k| format!(" --upstream-key-file '{k}'")).unwrap_or_default();
    // The gateway serves the team setup named, not the token's default one (an id: parse).
    if let Some(team) = &o.team {
        key.push_str(&format!(" --team '{team}'"));
    }
    // The values were checked to hold no quote or space (parse).
    let start = format!(
        "set -e; d=\"$HOME/.config/cmux/inference-gateway\"; mkdir -p \"$d\" \"$HOME/.cache/cmux\"; chmod 700 \"$d\"; \
         touch \"$d/enabled\"; for i in $(seq 1 90); do [ -s {TOKEN_FILE} ] && break; sleep 1; done; \
         [ -s {TOKEN_FILE} ] || {{ echo no-token; exit 4; }}; \
         c=$(command -v cmux || command -v cmux-tui); \
         nohup \"$c\" inference gateway --api '{api}' --upstream '{up}'{key} --token-file {TOKEN_FILE} \
           > \"{GATEWAY_LOG}\" 2>&1 < /dev/null & echo $! > \"{GATEWAY_NEW_PID}\"",
        api = o.api,
        up = gw.upstream,
    );
    let (code, out) = machine.exec_on(&gw.machine, &start, 120_000).await?;
    if code != 0 {
        return Err(if out.contains("no-token") {
            "the gateway machine did not get its gateway token (its cmux-host may be too old)"
                .into()
        } else {
            format!("the gateway machine could not start the gateway (exit {code})")
        });
    }
    say(&format!("Started the inference gateway on {} in front of {}.", gw.machine, gw.upstream));
    // Wait until the gateway's socket is up.
    for _ in 0..30 {
        tokio::time::sleep(Duration::from_secs(2)).await;
        if gateway_state(machine).await.is_ok_and(|g| g.get("online") == Some(&Value::Bool(true))) {
            // Online: the new gateway is the machine's gateway. One that ran there before was replaced on the socket
            // ("replaced") and has stopped; it is stopped here too, should it not have.
            let promote = format!(
                "p=\"{GATEWAY_PID}\"; [ -f \"$p\" ] && kill \"$(cat \"$p\")\" 2>/dev/null; mv -f \"{GATEWAY_NEW_PID}\" \"$p\"; \
                 rm -f \"{GATEWAY_EARLIER}\""
            );
            let _ = machine.exec_on(&gw.machine, &promote, 30_000).await;
            return Ok(());
        }
    }
    let (_, log) = machine
        .exec_on(
            &gw.machine,
            "tail -n 5 \"$HOME/.cache/cmux/inference-gateway.log\" 2>/dev/null",
            30_000,
        )
        .await
        .unwrap_or((0, String::new()));
    Err(format!("the gateway did not come online; its last lines:\n{log}"))
}

const TOKEN_FILE: &str = "/run/cmux-inference-gateway/token";

/// The gateway path: the team's state, then one real call from the machine through it.
async fn gateway(machine: &Machine<'_>) -> Result<(), String> {
    let state = gateway_state(machine).await?;
    let field = |name: &str| state.get(name);
    if field("mode").and_then(Value::as_str) != Some("gateway") {
        return Err("this team is not in gateway mode (PUT /v1/cloud/inference-gateway {\"mode\":\"gateway\"})".into());
    }
    if field("online").and_then(Value::as_bool) != Some(true) {
        return Err("no `cmux inference gateway` is online for this team".into());
    }
    let kind = field("kind").and_then(Value::as_str).unwrap_or("unknown");
    // The machine's own call: the edge steers it to the gateway, which answers from the person's proxy or login.
    // Its status comes first; then the answer's header lines (every hop's, and trailers after the body), its first
    // bytes and curl's own error, so a refusal names the hop that made it (the machine's proxy, the edge, cmux or the
    // gateway).
    let mark = probe_mark();
    let probe = probe_command(&mark);
    let (_, out) = machine.exec(&probe, 90_000).await?;
    let status = out.lines().next().unwrap_or("").trim();
    if status != "200" {
        return Err(format!(
            "the machine's model call through the gateway answered HTTP {status}\n{}",
            shown_answer(&out, &mark)
        ));
    }
    // A 200 alone does not show the gateway answered: a machine made before its team's gateway mode keeps the route
    // it was made with, and its old route answers too. Only the gateway's object stamps `do-gateway` on the answer's
    // Server-Timing (cmux-platform InferenceGateway.ts objectTiming), so that is the proof the call went through it.
    if !reached_gateway(&out, &mark) {
        return Err(format!(
            "the machine's model call answered 200 but not through the gateway: the machine keeps the route it was \
             made with, so one made before this team's gateway mode goes around it. Make a new machine, then run \
             setup again.\n{}",
            shown_answer(&out, &mark)
        ));
    }
    let holds = machine.exec(&login_present(), 30_000).await?.0 == 0;
    say(&format!(
        "Path: gateway ({}). The machine's model call went machine -> edge -> cmux -> gateway -> provider and answered 200.",
        if kind == "machine" { "the team's gateway machine" } else { "a person's own computer" }
    ));
    say(if holds {
        "Note: this machine also has its own Codex login (~/.codex/auth.json); its own-login mode uses that instead."
    } else {
        "This machine holds no Codex login."
    });
    Ok(())
}

/// The gateway probe run on the machine; `mark` starts its marker lines (probe_mark). Headers and body are written
/// apart (`-D`, `-o`) and printed after a marker line holding a nonce the answer cannot know, so no body line or
/// trailer passes for the other. The raw headers hold credentials until shown_answer filters them, so all three files
/// live in a private directory (mktemp -d, umask 077) that a trap removes however the shell ends.
fn probe_command(mark: &str) -> String {
    format!(
        "umask 077; d=$(mktemp -d) || exit 1; trap 'rm -rf \"$d\"' 0; trap 'exit 1' 1 2 13 15; \
         code=$(curl -sS -D \"$d/headers\" -o \"$d/body\" -w '%{{http_code}}' --max-time 60 \
         -H 'authorization: Bearer {PLACEHOLDER}' \
         'https://coderouter.cmux.internal/v1/models?client_version=0.0.0' 2>\"$d/error\"); \
         echo \"$code\"; echo '{mark}headers'; head -c {PROBE_HEADERS_READ} \"$d/headers\"; echo; echo '{mark}body'; \
         head -c {PROBE_EXCERPT} \"$d/body\"; echo; echo '{mark}error'; head -c 300 \"$d/error\""
    )
}

/// How much of the probe's answer comes back to name a refusal: of the header lines once filtered, and of the body.
const PROBE_EXCERPT: usize = 1500;

/// How much of the header lines is read for filtering: a long cookie, dropped, never takes the room of the headers
/// after it (a hop's `server`, the next hop's status line).
const PROBE_HEADERS_READ: usize = 16 * 1024;

/// The start of the probe's marker lines: random per probe, so neither the answer nor a hop can write one.
fn probe_mark() -> String {
    use std::hash::BuildHasher;
    format!("@@probe-{:016x}-", std::collections::hash_map::RandomState::new().hash_one(now_ms()))
}

/// The probe's output (`mark` the start of its marker lines) as it may be printed. Every line of the header part (each
/// hop's headers, and trailers after the body) is a header: one that can carry a credential (a cookie, an
/// authorization, a token) is dropped with its folded continuation lines, and so is one with no name. The body and
/// curl's error are shown as they are. Control characters other than line breaks are left out. The header lines kept
/// are held to PROBE_EXCERPT bytes, after filtering, and a line says when more were left out.
fn shown_answer(out: &str, mark: &str) -> String {
    let secret = |name: &str| {
        let name = name.trim().to_ascii_lowercase();
        ["cookie", "authorization", "token", "secret", "key"].iter().any(|s| name.contains(s))
    };
    let (mut part, mut dropping) = ("", false);
    let (mut header_bytes, mut headers_cut) = (0, false);
    let mut shown = Vec::new();
    for line in out.lines().skip(1) {
        if let Some(next) = line.strip_prefix(mark) {
            if part == "headers" && headers_cut {
                shown.push("[more header lines not shown]".to_owned());
            }
            (part, dropping) = (next, false);
            continue;
        }
        if part == "headers" {
            if line.starts_with("HTTP/") || line.trim_end_matches('\r').is_empty() {
                // A hop's status line, or the empty line that ends a hop's headers or comes before trailers.
                dropping = false;
            } else if line.starts_with([' ', '\t']) {
                // A folded header goes on with the one before it, a line of only whitespace too.
                if dropping {
                    continue;
                }
            } else {
                dropping = line.split_once(':').is_none_or(|(name, _)| secret(name));
                if dropping {
                    continue;
                }
            }
        } else if part != "body" && part != "error" {
            // Nothing comes before the first marker; anything else would be unlooked at.
            continue;
        }
        let line = line.chars().filter(|c| !c.is_control()).collect::<String>();
        if part == "headers" {
            header_bytes += line.len() + 1;
            if header_bytes > PROBE_EXCERPT {
                headers_cut = true;
                continue;
            }
        }
        shown.push(line);
    }
    shown.join("\n").trim().to_owned()
}

/// Whether the probe's answer (`mark` its marker lines) came through the team's gateway: a header line of the header
/// part is a Server-Timing holding the gateway object's `do-gateway` span. Pure, for the tests.
fn reached_gateway(out: &str, mark: &str) -> bool {
    let mut part = "";
    out.lines().skip(1).any(|line| {
        if let Some(next) = line.strip_prefix(mark) {
            part = next;
            return false;
        }
        part == "headers"
            && line.split_once(':').is_some_and(|(name, value)| {
                name.trim().eq_ignore_ascii_case("server-timing")
                    && value
                        .split(',')
                        .any(|span| span.trim().split(';').next() == Some("do-gateway"))
            })
    })
}

/// The machine holds a Codex login of its own: `~/.codex/auth.json` with a non-empty refresh token (a ChatGPT
/// sign-in) or a non-empty API key (`codex login --with-api-key`), not merely a field of that name (null or "").
fn login_present() -> String {
    format!(
        "f=\"$HOME/.codex/auth.json\"; test -s \"$f\" && grep -Eq '{}|{}' \"$f\"",
        filled("refresh_token"),
        filled("OPENAI_API_KEY")
    )
}

/// An extended regex for a JSON field `name` holding a non-empty string.
fn filled(name: &str) -> String {
    format!("\"{name}\"[[:space:]]*:[[:space:]]*\"[^\"]")
}

/// Started before the device login: the login it makes is the auth file written after this file.
const LOGIN_STARTED: &str = guest_cache!("inference-login-codex.started");

/// The device login finished: an auth file with a non-empty refresh token, written after the sign-in started. A login
/// the machine already held does not count, so a stale one cannot pass for the person's approval.
fn device_login_done() -> String {
    format!(
        "f=\"$HOME/.codex/auth.json\"; [ \"$f\" -nt \"{LOGIN_STARTED}\" ] && grep -Eq '{}' \"$f\"",
        filled("refresh_token")
    )
}

/// The device path: the machine runs Codex's own device sign-in; the person approves on their computer.
async fn device(machine: &Machine<'_>) -> Result<(), String> {
    // The image's own-login rule: an owner machine only (a team machine's Unix user is every member's). A machine
    // that does not say which it is counts as a team machine, as the image's own rule does.
    let (code, kind) =
        machine.exec("cat /etc/cmux/vm-kind 2>/dev/null || echo team", 30_000).await?;
    if code != 0 || kind.trim() != "owner" {
        return Err("a device login goes only on your own machine, not a team machine".into());
    }
    let start = format!(
        "mkdir -p \"$HOME/.cache/cmux\" && touch \"{LOGIN_STARTED}\" && sleep 1 && unset CODEX_HOME OPENAI_API_KEY OPENAI_BASE_URL; \
         c=/usr/local/libexec/cmux-codex-real; [ -x \"$c\" ] || c=$(command -v codex); \
         [ -n \"$c\" ] || {{ echo no-codex; exit 3; }}; \
         nohup \"$c\" login --device-auth > {LOG} 2>&1 < /dev/null & echo $! > \"$HOME/.cache/cmux/inference-login-codex.pid\""
    );
    let (code, out) = machine.exec(&start, 30_000).await?;
    if code != 0 {
        return Err(if out.contains("no-codex") {
            "this machine has no Codex installed".into()
        } else {
            format!("the machine could not start Codex's sign-in (exit {code})")
        });
    }
    let read_log = format!("cat {LOG} 2>/dev/null");
    let deadline = std::time::Instant::now() + Duration::from_secs(60);
    let (url, user_code) = loop {
        let (_, log) = machine.exec(&read_log, 30_000).await?;
        if let Some(found) = device_prompt(&log) {
            break found;
        }
        if std::time::Instant::now() > deadline {
            return Err("Codex's sign-in on the machine printed no link and code".into());
        }
        tokio::time::sleep(POLL).await;
    };
    say(&format!(
        "Sign in to Codex for this machine:\n  1. Open {url} on your own computer\n  2. Enter the code {user_code}\nWaiting for you to approve (up to 15 minutes)..."
    ));
    let done = format!(
        "p=$(cat \"$HOME/.cache/cmux/inference-login-codex.pid\" 2>/dev/null); \
         if {login}; then echo signed-in; elif [ -n \"$p\" ] && kill -0 \"$p\" 2>/dev/null; then echo waiting; else echo ended; fi",
        login = device_login_done()
    );
    let deadline = std::time::Instant::now() + DEVICE_WAIT;
    loop {
        tokio::time::sleep(POLL).await;
        let (_, state) = machine.exec(&done, 30_000).await?;
        match state.trim() {
            "signed-in" => break,
            "ended" => {
                return Err(
                    "Codex's sign-in on the machine ended without a login; run setup again".into(),
                );
            }
            _ if std::time::Instant::now() > deadline => {
                return Err("the sign-in was not approved in 15 minutes; run setup again".into());
            }
            _ => {}
        }
    }
    // Codex on the image uses its own login only in own mode (agent-auth.sh): set it, as the login installer does.
    let own = "d=\"$HOME/.config/cmux/agent-auth\"; mkdir -p \"$d\" && chmod 700 \"$d\" && \
               printf 'own\\n' > \"$d/codex.tmp\" && chmod 600 \"$d/codex.tmp\" && mv \"$d/codex.tmp\" \"$d/codex\"";
    let (code, _) = machine.exec(own, 30_000).await?;
    if code != 0 {
        return Err(
            "signed in, but the machine's Codex could not be switched to its own login".into()
        );
    }
    say(
        "Path: device login. This machine signed in to Codex itself and keeps its own login; no token was copied.",
    );
    Ok(())
}

/// The link and one-time code in Codex's device sign-in output, once both are printed. Pure, for the tests.
pub(super) fn device_prompt(log: &str) -> Option<(String, String)> {
    let plain = strip_ansi(log);
    let url = plain
        .split_whitespace()
        .find(|w| w.starts_with("https://"))?
        .trim_end_matches(['.', ',', ')'])
        .to_owned();
    let code = plain.split_whitespace().find(|w| is_device_code(w))?.to_owned();
    Some((url, code))
}

/// `XXXX-XXXX` (letters and digits, 4 to 5 each side), the shape of a device code.
fn is_device_code(word: &str) -> bool {
    let Some((a, b)) = word.split_once('-') else { return false };
    let part = |s: &str| {
        (4..=5).contains(&s.len())
            && s.bytes().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
    };
    part(a) && part(b)
}

fn strip_ansi(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            if chars.peek() == Some(&'[') {
                chars.next();
                for n in chars.by_ref() {
                    if n.is_ascii_alphabetic() {
                        break;
                    }
                }
            }
            continue;
        }
        out.push(c);
    }
    out
}

#[cfg(test)]
#[path = "inference_setup_tests.rs"]
mod tests;
