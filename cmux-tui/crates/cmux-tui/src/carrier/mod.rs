//! `cmux carrier dial --machine <vm_id> [--deadline-ms N]`: a stdio bridge to
//! a Cloud machine's session daemon over its carrier (design/cloud-carrier.md):
//! a cmux-remote session through the machine's relay slot, admitted by a
//! carrier grant, with the daemon's key pinned.
//!
//! The pin is required. An answer without `daemon_key`, or with one that is
//! not 32 canonical base64url bytes, fails at `ticket` ("the machine has no
//! daemon key", exit 2) before any handshake; a daemon whose static key
//! differs from it fails at `handshake` (exit 5). No key is ever learned
//! from a handshake.
//!
//! Contract (the same one `cmux link dial` kept for the Cloud app server):
//! - stderr gets exactly one JSON reply line first: `{"ok":true,
//!   "path_state":"relay","route":"carrier"}` when connected, else
//!   `{"ok":false,"error_code":...,"error_detail"?:...,"route":"carrier"}`.
//!   `error_code` names the step the dial did not get past: `ticket`,
//!   `relay`, `parked_timeout` or `handshake` (`bad_request` for bad usage).
//! - On `ok`, stdin and stdout carry the daemon stream: `cmux.protocol/2`
//!   lines, on the session's mux control service (what the Mac's own remote
//!   client bridges to its local socket). The process exits 0 when it ends.
//! - Every connect attempt, and every resume attempt of the session after it,
//!   writes one route line on stderr after the reply line:
//!   `cloud.connect route=carrier machine=<vm_id> phase=<connect|reconnect|resume> outcome=<ok|error_code> ms=<n>`,
//!   and for a failed attempt ` detail=<code>` after `ms` (a short
//!   `[a-z0-9_]` code, [`contract::detail_code`]).
//!   The same line is appended to `<workspace state dir>/carrier/connect.log`
//!   (macOS `~/Library/Application Support/cmux-tui/sessions/carrier/connect.log`,
//!   `CMUX_TUI_STATE_DIR` overrides the state dir), a file only the dial
//!   writes and nothing empties ([`route_log`]). A resume happens inside the
//!   same process, so its lines follow the connect's.
//! - Each connect attempt also appends one `carrier.phases` line to that
//!   file (never to stderr): how long the attempt spent on the ticket, the
//!   relay, the park, the handshake and the mux open
//!   ([`contract::phases_line`]).
//! - A relay attempt whose first link stays parked for 8 s looks at the
//!   machine over the Cloud exec route and, when its software predates the
//!   self-update (it never registers on the relay), has it adopt the signed
//!   channel's build once, inside the same deadline ([`adopt`],
//!   cmuxterm-hq#7086). That writes one `carrier.adopt machine=<vm_id>
//!   outcome=<code> ms=<n>` line to the connect log, never to stderr.
//! - With `CMUX_CARRIER_PROGRESS=1`, progress lines
//!   (`{"progress":{"stage","text","eta_ms","deadline_ms"}}`) come before the
//!   reply line, about once a second: the step the dial waits on and how
//!   long is left ([`progress`]). Without it the reply line stays first.
//! - `--service desktop` carries the machine's desktop instead: raw
//!   `cmux.rd/1` bytes on stdin and stdout, through cmux-remote's
//!   `local-socket` to `/run/cmux-rd/desktop.sock`. The daemon opens it only
//!   for the machine owner's grant (`vmk: "owner"`); its refusal is
//!   `error_code` `service_refused`.
//! - While the machine is paused, the session sends nothing until the
//!   caller does: an idle session (nothing sent for 10 s,
//!   `CMUX_CARRIER_IDLE_LOOK_MS` overrides it) reads the machine's state with
//!   the read that wakes nothing before each heartbeat or redial, and holds
//!   both while it reads `paused` or `pausing`. The caller's next byte goes
//!   out as before and wakes the machine ([`sleep_gate`]).
//! - `--service acpmux` carries the machine's acpmux: newline JSON-RPC
//!   (`initialize`, `session/new`, `session/prompt`, `_acpmux/attach`, ...)
//!   on stdin and stdout, one message per line both ways, through
//!   cmux-remote's `acpmux` service to `ACPMUX_HOME/run/carrier.sock`
//!   ([`cmux_remote::acpmux_bridge`]; the daemon names the person to acpmux
//!   from the carrier grant). Stdout gets whole lines only. The daemon's
//!   refusal (`acpmux.no_grant`, `acpmux.not_granted`, no acpmux there) is
//!   `error_code` `service_refused`. The session's resume keeps the carrier
//!   up across a drop, but the acpmux stream rides its Tunnel lane, which
//!   is never replayed: a resume ends the stream, the dial writes
//!   `cloud.acpmux machine=<vm_id> outcome=stream_lost detail=<code>` on
//!   stderr and exits 7. Lines acknowledged before the drop are delivered
//!   once; lines in flight may be lost, never duplicated. The client redials
//!   and re-attaches (`_acpmux/attach`), acpmux's own resume.
//! - Exit codes: 0 ok, 2 ticket, 3 relay, 4 parked_timeout, 5 handshake,
//!   6 service_refused, 7 acpmux stream lost after connecting, 64 bad usage.
//!
//! One deadline (default 180 s) covers the ticket, the relay, the park and
//! the handshake. The ticket and grant come from cmux-platform
//! (`POST /v1/cloud/machines/{id}/carrier`) with the person's credential:
//! `--cloud-api URL` (or `CMUX_CLOUD_API_URL`) and `--cloud-token-file PATH`
//! (or `CMUX_CLOUD_ACCESS_TOKEN`). Nothing here prints a credential.
//!
//! `--team team_…` (or `CMUX_CLOUD_TEAM`) names the machine's team: it goes
//! out as the `x-cmux-team` header, without which the platform resolves the
//! credential to the person's own team and refuses a machine of a shared
//! one. It is `team_` and 20 lowercase hex digits; any other value is
//! `bad_request`. Unset, no header is sent.
//!
//! The ok reply line also carries `"vmk":"owner"` or `"vmk":"team"`, the
//! person's role on the machine as the carrier grant's `vmk` claim says
//! it; a grant without one leaves the field out.
//!
//! `--answer-fd N` hands over the first attempt's answer: the descriptor's
//! first line is `{"carrier_answer":{relay, slot, ticket, expires_at, grant,
//! daemon_key?}}`, the `carrier` a create or spare claim answered with
//! (cmux-platform #946). With 0 it is stdin's first line, and the stream
//! follows it. The first attempt then dials at once without asking the
//! platform. If the answer has no `daemon_key` (a fresh create, whose bind
//! stores the key later), the dial asks the platform for the key while the
//! relay holds the connect, and asks once more when the daemon registers if
//! the first ask came too early. The handshake waits for the key and never
//! runs unpinned. An answer whose ticket is about to expire is dropped and
//! the attempt asks as usual; later attempts always ask. A line that is
//! not such an answer (or no line) is `bad_request`, exit 64.
//!
//! `cmux carrier key --public` prints this device's carrier Noise static
//! public key on stdout as one line of unpadded base64url (32 bytes, 43
//! characters), the `carrier.noise_key` a create request carries, and exits
//! 0. The key is the one dial and serve use: on a Mac, for a Team-signed
//! build, the login Keychain item `com.cmuxterm.app.next.carrier-noise-key`
//! (account `device`, read with prompts off), and for a build with no Team
//! ID (an ad-hoc DEV build) the 0600 file
//! `~/Library/Application Support/cmux-next/builds/<build key>/carrier/noise-key`
//! ([`noise_key`]); either is made the same way when it does not exist yet.
//! Nothing private is printed. Elsewhere no key lasts past one dial, so it
//! prints nothing on stdout and writes dial's failure line (`handshake`,
//! exit 5), as it does when the store refuses. Any other arguments are
//! `bad_request`, exit 64.
//!
//! `cmux carrier serve --machine <vm_id> --socket <path>` takes the same
//! flags and environment and serves the same stream on a Unix socket: one
//! session per machine, dialed by the first accepted connection, and a mux
//! control stream on it for each connection ([`serve`]).
//!
//! `cmux carrier supervise --machine <vm_id> --socket <path>` runs one app
//! session's `carrier serve` child for its whole life (launch, token
//! refresh, park, stop, the account fence) as one state machine
//! ([`serve_machine`]), talking to the app in JSON lines ([`supervise`]).
//! `cmux carrier supervise --shared` runs that state machine for every
//! machine's link in one process, each line tagged with its link
//! ([`supervise_shared`]), so the app runs one supervisor however many
//! machines are listed.
//!
//! `cmux carrier supervise-hub` runs every app session's supervisor in one
//! process, each line tagged with its session ([`supervise_hub`]): the app
//! starts one hub, not one supervisor per machine it knows.
//!
//! `cmux carrier capabilities [--json] [--wg-hub PATH]` prints one JSON
//! object on stdout and exits 0: the routes this device can carry a Cloud
//! session over (`routes`), the faults a probe can inject (`faults`), and
//! per carrier (`carriers.relay`, `carriers.ssh`) whether it is available
//! (with a `code` and a `reason` when not), can be probed, and which faults
//! it takes ([`fault::capabilities`]). ssh is available when the dial's own
//! check of this device passes ([`ssh::ssh_ready`]: the tunnel hub at
//! `--wg-hub` or the default socket answers, and the carrier key is there,
//! made the first time as a dial makes it). It needs no network, sign-in or
//! app. The probe account's fault switch, `cmux cloud start-chat
//! --carrier-fault`, is [`fault`]'s.
//!
//! `cmux carrier tunnel --machine-id machine_… --name NAME --socket PATH`
//! keeps this Mac's tunnel into the team's provider Cloud mesh up (attach,
//! a `wg hub` on PATH, refresh, re-attach) so the ssh carrier reaches a
//! machine's mesh address through `cmux wg dial --hub PATH %h %p`
//! ([`tunnel`], [`tunnel_cli`]).
//!
//! The dial's routes are the relay, then that ssh carrier ([`ssh`]) when the
//! answer has an `ssh` candidate, this device has a carrier key and the
//! tunnel's hub answers: `--wg-hub PATH` names its socket (absolute, a Unix
//! socket path), else `<workspace state dir>/carrier/tunnel.sock`. Each
//! attempt and resume appends a `carrier.routes` line to the connect log
//! after its phases line, naming the ssh route's state and the carrier that
//! carried it ([`contract::routes_line`]).

mod adopt;
mod answer;
mod client;
mod connect_stats;
mod contract;
pub(crate) mod drill;
pub(crate) mod drill_dial;
pub(crate) mod fault;
mod first_byte;
mod github_login_sync;
mod held;
mod net_kind;
mod noise_key;
mod progress;
mod rd_link;
mod route_log;
mod secrets;
mod serve;
mod serve_machine;
mod serve_policy;
mod serve_quiet;
mod sleep_gate;
mod source;
mod ssh;
mod state_root;
mod supervise;
mod supervise_hub;
mod supervise_shared;
mod supervise_wire;
pub(crate) mod tunnel;
mod tunnel_cli;
pub(crate) mod tunnel_keeper;
pub(crate) mod workspace;

use std::io::Write as _;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use cmux_remote::crypto::StaticIdentity;
use contract::{BAD_REQUEST, DEFAULT_DEADLINE, Failure};
use zeroize::Zeroizing;

/// Stdin reads cannot be cancelled: the runtime gives them this long once
/// the stream ended.
const STDIO_SHUTDOWN_TIMEOUT: Duration = Duration::from_millis(100);
const API_ENV: &str = "CMUX_CLOUD_API_URL";
const TOKEN_ENV: &str = "CMUX_CLOUD_ACCESS_TOKEN";
const TEAM_ENV: &str = "CMUX_CLOUD_TEAM";

/// One `cmux carrier dial` invocation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DialArgs {
    pub machine: String,
    pub service: DialService,
    pub deadline: Duration,
    pub api: Option<String>,
    pub token_file: Option<PathBuf>,
    pub team: Option<String>,
    /// `dial --answer-fd N`: the file descriptor whose first line is a
    /// handed-over carrier answer (0: stdin, before the stream).
    pub answer_fd: Option<i32>,
    /// `--wg-hub PATH`: the tunnel hub's socket the ssh backup carrier
    /// dials through (`carrier tunnel --socket`); else the default one.
    pub wg_hub: Option<PathBuf>,
}

/// One `cmux carrier serve` invocation: a dial per connection to `socket`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ServeArgs {
    pub dial: DialArgs,
    pub socket: PathBuf,
}

/// What the dial's stdio carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DialService {
    /// `cmux.protocol/2` lines on the session's mux control service.
    Mux,
    /// The machine's desktop (`cmux.rd/1` bytes): cmux-remote's
    /// `local-socket` to [`cmux_remote::bridge::CLOUD_DESKTOP_SOCKET`],
    /// which the daemon opens only for the machine owner's grant.
    Desktop,
    /// The machine's acpmux: newline JSON-RPC on cmux-remote's `acpmux`
    /// service, which the daemon bridges to acpmux's carrier socket.
    Acpmux,
}

/// Exit code of an acpmux dial whose stream ended with an error after the
/// ok reply (a resume reset it): the client redials and re-attaches.
const ACPMUX_STREAM_LOST: i32 = 7;

/// `dial --machine vm_… [--service mux|desktop|acpmux] [--deadline-ms N] [--cloud-api URL]
/// [--cloud-token-file PATH] [--team team_…] [--answer-fd N] [--wg-hub PATH]`, each once,
/// nothing else.
pub(crate) fn parse(args: &[String]) -> Option<DialArgs> {
    let (verb, rest) = args.split_first()?;
    if verb != "dial" {
        return None;
    }
    flags(rest, false).map(|(dial, _)| dial)
}

/// `serve --machine vm_… --socket PATH` and the dial's other flags but
/// `--service`, each once: serve carries the mux stream only. The path is
/// absolute and fits a Unix socket address.
pub(crate) fn parse_serve(args: &[String]) -> Option<ServeArgs> {
    let (verb, rest) = args.split_first()?;
    if verb != "serve" {
        return None;
    }
    let (dial, socket) = flags(rest, true)?;
    let socket = PathBuf::from(socket?);
    (socket.is_absolute() && cmux_unix_socket::fits(&socket)).then_some(ServeArgs { dial, socket })
}

/// The dial's flags; for `serve`, `--socket` in place of `--service`.
fn flags(rest: &[String], serve: bool) -> Option<(DialArgs, Option<String>)> {
    let (mut machine, mut service, mut deadline, mut api, mut token_file, mut team, mut socket) =
        (None, None, None, None, None, None, None);
    let (mut answer_fd, mut wg_hub) = (None, None);
    let mut words = rest.iter();
    while let Some(flag) = words.next() {
        let value = words.next()?.clone();
        let slot = match flag.as_str() {
            "--machine" => &mut machine,
            "--service" if !serve => &mut service,
            "--deadline-ms" => &mut deadline,
            "--cloud-api" => &mut api,
            "--cloud-token-file" => &mut token_file,
            "--team" => &mut team,
            "--socket" if serve => &mut socket,
            "--answer-fd" if !serve => &mut answer_fd,
            "--wg-hub" => &mut wg_hub,
            _ => return None,
        };
        if slot.replace(value).is_some() {
            return None;
        }
    }
    let machine = machine.filter(|m| contract::valid_machine(m))?;
    let service = match service.as_deref() {
        None | Some("mux") => DialService::Mux,
        Some("desktop") => DialService::Desktop,
        Some("acpmux") => DialService::Acpmux,
        Some(_) => return None,
    };
    let deadline = match deadline {
        Some(text) => contract::parse_deadline(&text)?,
        None => DEFAULT_DEADLINE,
    };
    if team.as_deref().is_some_and(|t| !contract::valid_team(t)) {
        return None;
    }
    let answer_fd = match answer_fd {
        Some(text) => Some(contract::parse_answer_fd(&text)?),
        None => None,
    };
    let wg_hub = match wg_hub.map(PathBuf::from) {
        Some(hub) if !hub.is_absolute() || !cmux_unix_socket::fits(&hub) => return None,
        hub => hub,
    };
    let dial = DialArgs {
        machine,
        service,
        deadline,
        api,
        token_file: token_file.map(PathBuf::from),
        team,
        answer_fd,
        wg_hub,
    };
    Some((dial, socket))
}

/// `--team`, else a non-empty `CMUX_CLOUD_TEAM` (`env`), checked; `None`
/// when the environment's value is not a team id.
pub(crate) fn with_team_env(mut args: DialArgs, env: Option<String>) -> Option<DialArgs> {
    if args.team.is_none() {
        let env = env.map(|t| t.trim().to_owned()).filter(|t| !t.is_empty());
        if env.as_deref().is_some_and(|t| !contract::valid_team(t)) {
            return None;
        }
        args.team = env;
    }
    Some(args)
}

/// `team`, else a non-empty `CMUX_CLOUD_TEAM`, checked: `None` when the
/// value is not a team id, `Some(None)` when neither names one.
fn with_team_env_value(team: Option<String>) -> Option<Option<String>> {
    if team.is_some() {
        return Some(team);
    }
    let env = std::env::var(TEAM_ENV).ok().map(|t| t.trim().to_owned()).filter(|t| !t.is_empty());
    if env.as_deref().is_some_and(|t| !contract::valid_team(t)) {
        return None;
    }
    Some(env)
}

fn reply(line: &str) {
    let mut stderr = std::io::stderr().lock();
    let _ = stderr.write_all(line.as_bytes());
    let _ = stderr.flush();
}

fn fail(failure: &Failure) -> i32 {
    fail_to(&reply, failure)
}

fn usage(detail: &str) -> i32 {
    usage_to(&reply, detail)
}

/// [`fail`], its line written by `out`.
fn fail_to(out: &dyn Fn(&str), failure: &Failure) -> i32 {
    out(&contract::failure_line(failure.step.error_code(), Some(&failure.detail)));
    failure.step.exit_code()
}

/// [`usage`], its line written by `out`.
fn usage_to(out: &dyn Fn(&str), detail: &str) -> i32 {
    out(&contract::failure_line(BAD_REQUEST, Some(detail)));
    64
}

/// Reads one environment variable: the process's, or for a serve the hub
/// runs in-process, its session's environment over the process's.
type Vars<'a> = &'a (dyn Fn(&str) -> Option<String> + Sync);

/// The process environment.
fn process_var(key: &str) -> Option<String> {
    std::env::var(key).ok()
}

/// The cmux-platform source from the flags or the environment.
fn source(args: &DialArgs) -> Result<answer::HttpSource, Failure> {
    source_with(args, &process_var)
}

/// [`source`], its environment read from `vars`.
fn source_with(args: &DialArgs, vars: Vars<'_>) -> Result<answer::HttpSource, Failure> {
    let ticket = |why: String| Failure::fatal(contract::Step::Ticket, why);
    let api =
        args.api.clone().or_else(|| vars(API_ENV)).filter(|a| !a.trim().is_empty()).ok_or_else(
            || ticket(format!("name the cmux API with --cloud-api URL or {API_ENV}")),
        )?;
    let api = crate::cli::secure_cloud_origin(api.trim()).map_err(ticket)?;
    // The person named this API (--cloud-api or the env), and it passed the origin check; a
    // redirect off it is still checked.
    cmux_egress::allow_named(&api);
    let credential = match (&args.token_file, vars(TOKEN_ENV)) {
        (Some(path), _) => answer::Credential::File(path.clone()),
        (None, Some(value)) => answer::Credential::Value(Zeroizing::new(value)),
        (None, None) => {
            return Err(ticket(format!(
                "give the cmux credential with --cloud-token-file PATH or {TOKEN_ENV}"
            )));
        }
    };
    answer::HttpSource::new(api, credential, args.team.clone()).map_err(ticket)
}

/// What every dial of one invocation shares: the platform source and this
/// device's Noise identity. `Err` is the exit code, its line written.
fn prepare(args: DialArgs) -> Result<(DialArgs, Arc<answer::HttpSource>, StaticIdentity), i32> {
    let (args, source) = prepare_source(args, &process_var, &reply)?;
    let identity = device_identity_or(&reply)?;
    Ok((args, source, identity))
}

/// [`prepare`]'s team and platform source, from `vars`, a failure's line
/// written by `out`.
fn prepare_source(
    args: DialArgs,
    vars: Vars<'_>,
    out: &dyn Fn(&str),
) -> Result<(DialArgs, Arc<answer::HttpSource>), i32> {
    let Some(args) = with_team_env(args, vars(TEAM_ENV)) else {
        return Err(usage_to(out, &format!("{TEAM_ENV} is not team_ and 20 lowercase hex digits")));
    };
    match source_with(&args, vars) {
        Ok(source) => Ok((args, Arc::new(source))),
        Err(failure) => Err(fail_to(out, &failure)),
    }
}

/// [`prepare`]'s device identity, a failure's line written by `out`.
fn device_identity_or(out: &dyn Fn(&str)) -> Result<StaticIdentity, i32> {
    noise_key::device_identity()
        .map_err(|why| fail_to(out, &Failure::fatal(contract::Step::Handshake, why)))
}

fn runtime() -> Result<tokio::runtime::Runtime, i32> {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .map_err(|_| fail(&Failure::fatal(contract::Step::Relay, "no async runtime")))
}

/// The full-jitter draw of the session's own reconnect policy (the
/// tunnel's retry waits, [`tunnel_cli`]).
fn jitter(ceiling: Duration) -> Duration {
    cmux_remote::connection::ReconnectPolicy::default().retry_delay(ceiling)
}

/// Opens the stream `service` carries (the desktop or acpmux) on the dialed
/// session by `deadline`. The daemon's refusal is
/// [`contract::Step::Service`] (exit 6); a session that drops or stalls
/// before the daemon answers is the carrier's ([`contract::Step::Relay`]),
/// never a refusal.
async fn open_service(
    multiplexer: &Arc<cmux_remote::service::ServiceMultiplexer>,
    service: DialService,
    deadline: tokio::time::Instant,
) -> Result<Arc<cmux_remote::service::ServiceStream>, Failure> {
    use cmux_remote::bridge::{CLOUD_DESKTOP_SOCKET, open_local_socket};
    let (opened, name) = match service {
        DialService::Acpmux => (
            tokio::time::timeout_at(deadline, cmux_remote::acpmux_bridge::open(multiplexer)).await,
            "acpmux",
        ),
        _ => (
            tokio::time::timeout_at(deadline, open_local_socket(multiplexer, CLOUD_DESKTOP_SOCKET))
                .await,
            "the desktop",
        ),
    };
    match opened {
        Ok(Ok(stream)) => Ok(stream),
        Ok(Err(error)) => Err(open_failure(error, multiplexer.session_unavailable(), name)),
        Err(_) => Err(Failure::fatal(
            contract::Step::Relay,
            format!("{name} did not open before the deadline"),
        )),
    }
}

/// Why the desktop stream did not open: the daemon's refusal is the
/// service's; a session the daemon no longer has (`session_unavailable`:
/// the multiplexer's reader saw it, or the error itself says so) is dialed
/// fresh; anything else ended
/// the session, which is the carrier's.
fn open_failure(
    error: cmux_remote::bridge::BridgeError,
    session_unavailable: bool,
    name: &str,
) -> Failure {
    use cmux_remote::bridge::BridgeError;
    if let BridgeError::Rejected(why) = error {
        return Failure::fatal(contract::Step::Service, why);
    }
    // The reader may not have marked the session yet when the open's own
    // send (or a heartbeat) met its typed end first.
    let gone = session_unavailable
        || matches!(&error, BridgeError::Service(service) if service.is_session_unavailable());
    let detail = format!("the session ended before {name} opened: {error}");
    // The session host restarted after the session's first stream opened
    // and no longer has it: the dial opens a fresh one.
    if gone {
        Failure::session_gone(contract::Step::Relay, detail)
    } else {
        Failure::fatal(contract::Step::Relay, detail)
    }
}

/// The handed-over answer on `fd`: its first line, at most
/// [`contract::MAX_STDIN_LINE`] bytes. Stdin (0) is read through the
/// process's shared stdin buffer, so the stream after the line stays for the
/// bridge; any other descriptor is this process's to read and close.
fn read_answer(fd: i32) -> Result<answer::CarrierAnswer, &'static str> {
    use std::io::{BufRead as _, Read as _};
    let mut line = Zeroizing::new(Vec::new());
    let limit = (contract::MAX_STDIN_LINE + 1) as u64;
    let read = if fd == 0 {
        std::io::stdin().lock().take(limit).read_until(b'\n', &mut line)
    } else {
        use std::os::fd::FromRawFd as _;
        // SAFETY: `--answer-fd` hands this descriptor to this process, which
        // reads its one line and closes it here; nothing else uses it.
        let file = unsafe { std::fs::File::from_raw_fd(fd) };
        std::io::BufReader::new(file).take(limit).read_until(b'\n', &mut line)
    };
    match read {
        Ok(0) | Err(_) => return Err("--answer-fd gave no answer line"),
        Ok(_) => {}
    }
    if line.last() != Some(&b'\n') && line.len() > contract::MAX_STDIN_LINE {
        return Err("the answer line is too long");
    }
    contract::answer_line(line.strip_suffix(b"\n").unwrap_or(line.as_slice()))
}

/// `key --public`, exactly.
pub(crate) fn parse_key(args: &[String]) -> bool {
    matches!(args, [verb, flag] if verb == "key" && flag == "--public")
}

/// The line `cmux carrier key --public` prints for `key`: unpadded
/// base64url and a newline.
pub(crate) fn public_key_line(key: &[u8; 32]) -> String {
    format!("{}\n", answer::key_text(key))
}

/// `cmux carrier key --public`: the device's public key on stdout.
fn key(args: &[String]) -> i32 {
    if !parse_key(args) {
        return usage("usage: cmux carrier key --public");
    }
    match noise_key::lasting_identity() {
        Ok(identity) => {
            let mut stdout = std::io::stdout().lock();
            let _ = stdout.write_all(public_key_line(&identity.public_key()).as_bytes());
            let _ = stdout.flush();
            0
        }
        Err(why) => fail(&Failure::fatal(contract::Step::Handshake, why)),
    }
}

/// `capabilities [--json] [--wg-hub PATH]`, each once (the answer is JSON
/// either way): `Some(hub)`, the dial's `--wg-hub` checked the same way.
pub(crate) fn parse_capabilities(args: &[String]) -> Option<Option<PathBuf>> {
    let (verb, rest) = args.split_first()?;
    if verb != "capabilities" {
        return None;
    }
    let rest = match rest {
        [flag, tail @ ..] if flag == "--json" => tail,
        _ => rest,
    };
    match rest {
        [] => Some(None),
        [flag, hub] if flag == "--wg-hub" => {
            let hub = PathBuf::from(hub);
            (hub.is_absolute() && cmux_unix_socket::fits(&hub)).then_some(Some(hub))
        }
        _ => None,
    }
}

/// `cmux carrier capabilities [--json] [--wg-hub PATH]`: this device's
/// carriers on stdout.
fn capabilities(args: &[String]) -> i32 {
    let Some(hub) = parse_capabilities(args) else {
        return usage("usage: cmux carrier capabilities [--json] [--wg-hub PATH]");
    };
    let line = format!("{}\n", fault::capabilities(&fault::this_device(hub)));
    let mut stdout = std::io::stdout().lock();
    let _ = stdout.write_all(line.as_bytes());
    let _ = stdout.flush();
    0
}

/// `cmux carrier …` from `main`: the exit code.
pub(crate) fn run(args: &[String]) -> i32 {
    if args.first().is_some_and(|verb| verb == "serve") {
        return serve::run(args);
    }
    if args.first().is_some_and(|verb| verb == "supervise") {
        if args.get(1).is_some_and(|flag| flag == "--shared") {
            return supervise_shared::run(args);
        }
        return supervise::run(args);
    }
    if args.first().is_some_and(|verb| verb == "supervise-hub") {
        return supervise_hub::run(args);
    }
    if args.first().is_some_and(|verb| verb == "secrets") {
        return secrets::run(args);
    }
    if args.first().is_some_and(|verb| verb == "github-login-plan") {
        return github_login_sync::run(args);
    }
    if args.first().is_some_and(|verb| verb == "key") {
        return key(args);
    }
    if args.first().is_some_and(|verb| verb == "tunnel") {
        return tunnel_cli::run(args);
    }
    if args.first().is_some_and(|verb| verb == "capabilities") {
        return capabilities(args);
    }
    if args.first().is_some_and(|verb| verb == "connect-stats") {
        return connect_stats::run(args);
    }
    let Some(args) = parse(args) else {
        return usage(
            "usage: cmux carrier dial --machine vm_… [--service mux|desktop|acpmux] [--deadline-ms N] [--cloud-api URL] [--cloud-token-file PATH] [--team team_…] [--answer-fd N] [--wg-hub PATH]",
        );
    };
    let (args, source, identity) = match prepare(args) {
        Ok(prepared) => prepared,
        Err(code) => return code,
    };
    let prefetched = match args.answer_fd.map(read_answer).transpose() {
        Ok(answer) => Arc::new(answer::Prefetched::new(answer)),
        Err(why) => return usage(why),
    };
    let runtime = match runtime() {
        Ok(runtime) => runtime,
        Err(code) => return code,
    };
    let code = runtime.block_on(async {
        // Route lines wait until the reply line is out, so it stays first.
        let (lines, mut queued) = tokio::sync::mpsc::unbounded_channel::<String>();
        let connect_log = route_log::default_path();
        let phases_log = connect_log.clone();
        let deadline = tokio::time::Instant::now() + args.deadline;
        let dial_started = std::time::Instant::now();
        // Progress lines go out before the reply line, so only for a caller
        // that asked for them (`CMUX_CARRIER_PROGRESS=1`).
        let progress = std::env::var(progress::ENV).is_ok_and(|v| v == "1").then(|| {
            progress::Reporter::new(
                progress::Expected::read(connect_log.as_deref()),
                deadline,
                args.service == DialService::Desktop,
                reply,
            )
        });
        let ticker = progress.as_ref().map(progress::Reporter::spawn);
        let plan = client::DialPlan {
            machine: args.machine.clone(),
            source,
            identity,
            deadline,
            prefetched,
            log: Arc::new(move |line| {
                if let Some(path) = &connect_log {
                    route_log::append(path, &line);
                }
                let _ = lines.send(line);
            }),
            phases: Arc::new(move |line| {
                if let Some(path) = &phases_log {
                    route_log::append(path, &line);
                }
            }),
            fresh_sessions: contract::FreshSessions::default(),
            progress: progress.clone(),
            ssh: Arc::new(ssh::SshSetup::from_env(args.wg_hub.clone())),
            ssh_refusal: ssh::SshRefusal::default(),
            drill: false,
        };
        // The desktop opens its stream before the reply, so a refusal (not
        // the owner, no desktop on the machine) is the dial's answer. The
        // open stays inside the dial's one deadline. A session the host lost
        // before the desktop opened is dialed fresh, from the same budget
        // as the dial's own fresh sessions (`MAX_FRESH_SESSIONS` in all).
        let (dialed, opened) = loop {
            let dialed = client::dial(&plan).await;
            match (dialed, args.service) {
                (Ok(dialed), service @ (DialService::Desktop | DialService::Acpmux)) => {
                    if let Some(progress) = &progress
                        && service == DialService::Desktop
                    {
                        progress.desktop();
                    }
                    match open_service(&dialed.multiplexer, service, plan.deadline).await {
                        Ok(stream) => break (Ok(dialed), Some(stream)),
                        Err(failure) => {
                            dialed.multiplexer.shutdown().await;
                            let _ = dialed.connection.close().await;
                            if failure.fresh_session && plan.fresh_sessions.take() {
                                continue;
                            }
                            break (Err(failure), None);
                        }
                    }
                }
                (dialed, _) => break (dialed, None),
            }
        };
        // No progress line after the reply line.
        if let Some(progress) = &progress {
            progress.stop();
        }
        if let Some(ticker) = ticker {
            ticker.abort();
        }
        let code = match &dialed {
            Ok(dialed) => {
                reply(&contract::connected_line(dialed.vmk));
                0
            }
            Err(failure) => fail(failure),
        };
        while let Ok(line) = queued.try_recv() {
            reply(&line);
        }
        let Ok(dialed) = dialed else { return code };
        // Later route lines (resumes) go out as they come.
        let writer = tokio::spawn(async move {
            while let Some(line) = queued.recv().await {
                reply(&line);
            }
        });
        let client::Dialed { connection, multiplexer, mux, rd_link, .. } = dialed;
        let mut code = 0;
        // The first byte the machine sends back ends the Mac's end-to-end connect (RFD 0223 row 2).
        let stdout = {
            let machine = args.machine.clone();
            let service = match args.service {
                DialService::Mux => "mux",
                DialService::Desktop => "desktop",
                DialService::Acpmux => "acpmux",
            };
            let first_log = route_log::default_path();
            first_byte::FirstByte::new(tokio::io::stdout(), dial_started, move |elapsed| {
                if let Some(path) = &first_log {
                    route_log::append(path, &first_byte::line(&machine, service, elapsed));
                }
            })
        };
        let _ = match opened {
            Some(stream) if args.service == DialService::Acpmux => {
                mux.close().await;
                let pumped =
                    cmux_remote::acpmux_bridge::pump_lines(stream, tokio::io::stdin(), stdout)
                        .await;
                if let Err(error) = &pumped {
                    code = ACPMUX_STREAM_LOST;
                    let detail = contract::detail_code(&error.to_string())
                        .unwrap_or_else(|| "stream_ended".to_owned());
                    reply(&format!(
                        "cloud.acpmux machine={} outcome=stream_lost detail={detail}\n",
                        args.machine
                    ));
                }
                pumped
            }
            Some(stream) => {
                mux.close().await;
                // The datagram link only when the platform turned it on and
                // `CMUX_RD_LINK=0` does not keep it off; else the plain copy.
                let killed = std::env::var(rd_link::KILL_SWITCH).is_ok_and(|v| v == "0");
                match rd_link.filter(|_| !killed) {
                    Some(link) => {
                        let machine = args.machine.clone();
                        let link_log = route_log::default_path();
                        rd_link::bridge(
                            stream,
                            tokio::io::stdin(),
                            stdout,
                            link.stun,
                            link.turn,
                            move |note| {
                                if let Some(path) = &link_log {
                                    route_log::append(
                                        path,
                                        &format!("cloud.desktop_link machine={machine} {note}\n"),
                                    );
                                }
                            },
                        )
                        .await
                    }
                    None => {
                        cmux_remote::bridge::bridge_raw_stream(stream, tokio::io::stdin(), stdout)
                            .await
                    }
                }
            }
            None => mux.bridge(tokio::io::stdin(), stdout).await,
        };
        multiplexer.shutdown().await;
        let _ = connection.close().await;
        writer.abort();
        code
    });
    runtime.shutdown_timeout(STDIO_SHUTDOWN_TIMEOUT);
    code
}

#[cfg(test)]
mod argv_contract_tests;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod ticket_cache_tests;
