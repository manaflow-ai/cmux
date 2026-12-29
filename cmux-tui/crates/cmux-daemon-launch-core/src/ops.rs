//! The JSON ops of the C ABI (`cmux_daemon_launch_call`): one op name and
//! one request object in, one reply value out. Field names are camelCase;
//! an environment is a JSON object of strings. The golden vectors in
//! `tests/cases/*.json` list each op's requests and replies.

use crate::failure::{self, ErrorInput, Outcome, StartFailure};
use crate::fs::{FakeFs, Fs};
use crate::launch_gate::{self, FailureClass, FileIdentity, Gate};
use crate::shell_integration::{BundledCli, Integration, shell_arguments};
use crate::{
    Env, cloud_environment, cloud_link, ensure, handoff, install_key::InstallKey, legacy,
    login_env, terminal_env,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Why an op gave no reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpError {
    /// The op is not one of these.
    Unknown,
    /// The request is not the object the op takes.
    Invalid,
}

trait OpCodec {
    type Out;
    fn de<T: DeserializeOwned>(&self) -> Result<T, OpError>;
    fn ser<T: Serialize + ?Sized>(&self, value: &T) -> Result<Self::Out, OpError>;
    fn empty_check(&self) -> Result<(), OpError>;
}

struct ValueCodec<'a>(&'a Value);

impl OpCodec for ValueCodec<'_> {
    type Out = Value;

    fn de<T: DeserializeOwned>(&self) -> Result<T, OpError> {
        T::deserialize(self.0).map_err(|_| OpError::Invalid)
    }

    fn ser<T: Serialize + ?Sized>(&self, value: &T) -> Result<Self::Out, OpError> {
        serde_json::to_value(value).map_err(|_| OpError::Invalid)
    }

    fn empty_check(&self) -> Result<(), OpError> {
        Ok(())
    }
}

struct BytesCodec<'a>(&'a [u8]);

impl OpCodec for BytesCodec<'_> {
    type Out = Vec<u8>;

    fn de<T: DeserializeOwned>(&self) -> Result<T, OpError> {
        serde_json::from_slice(self.0).map_err(|_| OpError::Invalid)
    }

    fn ser<T: Serialize + ?Sized>(&self, value: &T) -> Result<Self::Out, OpError> {
        serde_json::to_vec(value).map_err(|_| OpError::Invalid)
    }

    fn empty_check(&self) -> Result<(), OpError> {
        serde_json::from_slice::<serde::de::IgnoredAny>(self.0)
            .map(|_| ())
            .map_err(|_| OpError::Invalid)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Text {
    #[serde(default)]
    text: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Decide {
    running: handoff::Stamp,
    #[serde(default)]
    bundled: Option<handoff::Stamp>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Parse {
    status: i32,
    #[serde(default)]
    stdout: String,
    #[serde(default)]
    stderr: String,
    #[serde(default)]
    replace: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TimingInput {
    #[serde(default)]
    binary_is_bundled: bool,
    #[serde(default = "twenty_seconds")]
    ensure_timeout_ms: u64,
    #[serde(default)]
    replace: bool,
}

fn twenty_seconds() -> u64 {
    20_000
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EnvOnly {
    #[serde(default)]
    environment: Env,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ErrorRequest {
    error: ErrorInput,
    #[serde(default)]
    free_bytes: Option<u64>,
}

/// `launch_gate_admit`: one launch asked for at `nowMs` of the executable `identity`.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GateAdmit {
    #[serde(default)]
    gate: Gate,
    now_ms: u64,
    #[serde(default)]
    identity: Option<FileIdentity>,
}

/// `launch_gate_end`: the launch ended at `nowMs`; `failure` none when it worked. `abandoned`: it
/// was cancelled (no outcome). `served`: a daemon serves the socket without this launch.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GateEnd {
    #[serde(default)]
    gate: Gate,
    #[serde(default)]
    now_ms: u64,
    #[serde(default)]
    failure: Option<FailureClass>,
    #[serde(default)]
    identity: Option<FileIdentity>,
    #[serde(default)]
    abandoned: bool,
    #[serde(default)]
    served: bool,
}

/// `launch_gate_notice`: what the person sees at `nowMs`.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GateNotice {
    #[serde(default)]
    gate: Gate,
    now_ms: u64,
    #[serde(default)]
    socket_answers: bool,
}

/// `launch_gate_classify`: a cmux-tui ensure error (`error`) or an acpmux launcher failure case (`acpmux`).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GateClassify {
    #[serde(default)]
    error: Option<ErrorInput>,
    #[serde(default)]
    acpmux: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OutcomeRequest {
    #[serde(default)]
    state: Outcome,
    #[serde(default)]
    error: Option<ErrorInput>,
    #[serde(default)]
    pid: Option<i32>,
    #[serde(default)]
    free_bytes: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Names {
    #[serde(default)]
    tag: Option<String>,
    #[serde(default)]
    application_support: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Binary {
    #[serde(default, rename = "override")]
    override_path: Option<String>,
    #[serde(default)]
    resources: Option<String>,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    fs: Option<FakeFs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LoginTerminal {
    #[serde(default)]
    login: Option<Env>,
    #[serde(default)]
    base: Env,
    #[serde(default)]
    overrides: Env,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TermRequest {
    #[serde(default)]
    prefers_ghostty_term: bool,
    #[serde(default)]
    home: String,
    #[serde(default)]
    resources_directory: Option<String>,
    #[serde(default)]
    fs: Option<FakeFs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SpawnRequest {
    #[serde(default)]
    login: Option<Env>,
    #[serde(default)]
    base: Env,
    #[serde(default)]
    overrides: Env,
    #[serde(default)]
    prefers_ghostty_term: bool,
    #[serde(default)]
    home: String,
    #[serde(default)]
    integration: Option<Integration>,
    #[serde(default)]
    cli: Option<BundledCli>,
    #[serde(default)]
    fs: Option<FakeFs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct IntegrationRequest {
    integration: Integration,
    #[serde(default)]
    env: Env,
    #[serde(default)]
    shell: Option<String>,
    #[serde(default)]
    home: String,
    #[serde(default)]
    fs: Option<FakeFs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CliRequest {
    cli: BundledCli,
    #[serde(default)]
    env: Env,
    #[serde(default)]
    fs: Option<FakeFs>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CapturePlanRequest {
    #[serde(default)]
    shell: Option<String>,
    #[serde(default)]
    base: Env,
    #[serde(default)]
    user_shell: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Snapshot {
    session: String,
    #[serde(default)]
    state_directory: Option<String>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    touched_only: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Adopt {
    application_support: String,
    #[serde(default)]
    bundle_id: Option<String>,
    session: String,
    #[serde(default)]
    state_directory: Option<String>,
    #[serde(default)]
    remembered_snapshot: Option<String>,
    #[serde(default)]
    now: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LinkRequest {
    #[serde(flatten)]
    link: cloud_link::Link,
    #[serde(default)]
    install: String,
    #[serde(default)]
    base: Env,
    #[serde(default)]
    runtime_base: String,
    #[serde(default)]
    stdout: String,
    #[serde(default)]
    needs_pid: bool,
    #[serde(default)]
    own: Option<String>,
    #[serde(default)]
    default_root: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeyRequest {
    #[serde(default)]
    payload: Option<String>,
    #[serde(default)]
    install_id: Option<String>,
    #[serde(default)]
    key_hex: Option<String>,
    #[serde(default)]
    id_random_hex: Option<String>,
    #[serde(default)]
    nonce_hex: Option<String>,
}

impl KeyRequest {
    fn key(&self) -> Option<InstallKey> {
        if let Some(payload) = &self.payload {
            return InstallKey::parse(payload);
        }
        let key = cmux_local_auth::frontend_proof::unhex::<32>(self.key_hex.as_deref()?)?;
        InstallKey::new(self.install_id.as_deref()?, key)
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct KeyReply {
    install_id: String,
    payload: String,
}

fn key_reply(key: Option<InstallKey>) -> Option<KeyReply> {
    key.map(|key| KeyReply { payload: key.payload(), install_id: key.install_id })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BackoffRequest {
    failed_in_a_row: u64,
}

#[derive(Serialize)]
struct ChannelBundleEntry<'a> {
    #[serde(rename = "bundleId")]
    bundle_id: &'a str,
    channel: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ClassifyErrorReply {
    stuck: bool,
    disk_full: bool,
    watch: failure::EnsureKind,
    failure: StartFailure,
}

#[derive(Serialize)]
struct GateAdmitReply {
    admit: launch_gate::Admit,
    gate: Gate,
}

#[derive(Serialize)]
struct StateRootReply {
    root: String,
    own: bool,
}

/// Runs one op.
pub fn call(op: &str, request: &Value) -> Result<Value, OpError> {
    dispatch(op, ValueCodec(request))
}

/// Runs one op directly from UTF-8 JSON object bytes (empty means `{}`) and returns JSON bytes,
/// avoiding intermediate `serde_json::Value` DOM construction across the C ABI.
pub fn call_bytes(op: &str, bytes: &[u8]) -> Result<Vec<u8>, OpError> {
    let slice = if bytes.is_empty() {
        b"{}".as_slice()
    } else {
        let first = bytes.iter().copied().find(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'));
        if first != Some(b'{') {
            return Err(OpError::Invalid);
        }
        bytes
    };
    dispatch(op, BytesCodec(slice))
}

fn dispatch<C: OpCodec>(op: &str, codec: C) -> Result<C::Out, OpError> {
    match op {
        // Local I/O: the app invokes this on its blocking-work lane before building services.
        "cloud_environment_local" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Request {
                bundle_id: String,
                home: String,
                arguments: Vec<String>,
                environment: Env,
            }
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            enum Reply<S, E> {
                Selection(S),
                NeedsFetch(bool),
                Error(E),
            }
            let r: Request = codec.de()?;
            let reply = match cmux_cloud_environment::launch::local(
                &r.bundle_id,
                std::path::Path::new(&r.home),
                &r.arguments,
                &r.environment,
            ) {
                Ok(Some(selection)) => Reply::Selection(selection),
                Ok(None) => Reply::NeedsFetch(true),
                Err(error) => Reply::Error(error),
            };
            codec.ser(&reply)
        }
        // The version handoff.
        "version_decision" => {
            let r: Decide = codec.de()?;
            codec.ser(&handoff::version_decision(&r.running, r.bundled.as_ref()))
        }
        "build_stamp_from_version_json" => {
            let r: Text = codec.de()?;
            codec.ser(&handoff::Stamp::from_version_json(&r.text))
        }
        "build_commit_from_version_text" => {
            let r: Text = codec.de()?;
            codec.ser(&handoff::build_commit_from_version_text(&r.text))
        }
        "handoff_gate" => codec.ser(&handoff::gate(&codec.de()?)),

        // `server ensure`.
        "ensure_arguments" => codec.ser(&ensure::ensure_arguments(&codec.de()?)),
        "status_arguments" => {
            let r: ensure::Arguments = codec.de()?;
            codec.ser(&ensure::status_arguments(&r.session))
        }
        "ensure_environment" => codec.ser(&ensure::environment(&codec.de()?)),
        // The runtime scope of an app's HOME: a string, or null for the account's own HOME.
        "runtime_scope" => {
            #[derive(Deserialize)]
            struct Home {
                #[serde(default)]
                home: Option<String>,
            }
            let r: Home = codec.de()?;
            codec.ser(&crate::runtime_scope::scope(
                r.home.as_deref(),
                crate::runtime_scope::account_home().as_deref(),
            ))
        }
        // Whether a remembered daemon socket is in the runtime directory of this app's HOME's scope.
        "remembered_socket_fits" => {
            #[derive(Deserialize)]
            struct Remembered {
                socket: String,
                #[serde(default)]
                home: Option<String>,
            }
            let r: Remembered = codec.de()?;
            codec.ser(&crate::runtime_scope::remembered_socket_fits_home(
                &r.socket,
                r.home.as_deref(),
            ))
        }
        "ensure_timing" => {
            let r: TimingInput = codec.de()?;
            codec.ser(&ensure::timing(r.binary_is_bundled, r.ensure_timeout_ms, r.replace))
        }
        "parse_ensure" => {
            let r: Parse = codec.de()?;
            codec.ser(&ensure::parse(r.status, &r.stdout, &r.stderr, r.replace))
        }
        "reap_grace_probes" => {
            codec.empty_check()?;
            codec.ser(&ensure::reap_grace_probes())
        }
        "lists_reap_grace" => {
            let r: Text = codec.de()?;
            codec.ser(&ensure::lists_reap_grace(&r.text))
        }
        "chief_environment" => {
            let r: EnvOnly = codec.de()?;
            codec.ser(&ensure::chief_environment(&r.environment))
        }
        "diagnostic_knobs" => {
            let r: EnvOnly = codec.de()?;
            codec.ser(&ensure::diagnostic_knobs(&r.environment))
        }
        "last_app_cli_publishes" => {
            let r: EnvOnly = codec.de()?;
            codec.ser(&ensure::last_app_cli_publishes(&r.environment))
        }
        "session_name" => {
            let r: Names = codec.de()?;
            codec.ser(&ensure::session_name(r.tag.as_deref()))
        }
        "tag_state_directory" => {
            let r: Names = codec.de()?;
            codec.ser(&ensure::tag_state_directory(
                r.tag.as_deref().unwrap_or_default(),
                &r.application_support,
            ))
        }
        "channel_bundle_ids" => {
            codec.empty_check()?;
            let entries: [ChannelBundleEntry<'_>; 3] = ensure::CHANNEL_BUNDLE_IDS
                .map(|(bundle_id, channel)| ChannelBundleEntry { bundle_id, channel });
            codec.ser(&entries)
        }
        "resolve_binary" => {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            enum Reply {
                Binary(String),
                Searched(Vec<String>),
            }
            let r: Binary = codec.de()?;
            let fs = Fs::from_request(r.fs);
            let reply = match ensure::resolve_binary(
                r.override_path.as_deref(),
                r.resources.as_deref(),
                &fs,
            ) {
                Ok(binary) => Reply::Binary(binary),
                Err(searched) => Reply::Searched(searched),
            };
            codec.ser(&reply)
        }
        "bundled_executable" => {
            let r: Binary = codec.de()?;
            codec.ser(&ensure::bundled_executable(
                r.resources.as_deref(),
                r.name.as_deref().unwrap_or_default(),
                r.override_path.as_deref(),
            ))
        }

        // Start failures.
        "classify_error" => {
            let r: ErrorRequest = codec.de()?;
            codec.ser(&ClassifyErrorReply {
                stuck: r.error.is_stuck_owner(),
                disk_full: r.error.is_disk_full(),
                watch: failure::EnsureKind::new(Some(&r.error), None),
                failure: StartFailure::new(&r.error, r.free_bytes),
            })
        }
        "says_disk_full" => {
            let r: Text = codec.de()?;
            codec.ser(&failure::says_disk_full(&r.text))
        }
        "note_outcome" => {
            let r: OutcomeRequest = codec.de()?;
            codec.ser(&failure::note_outcome(&r.state, r.error.as_ref(), r.pid, r.free_bytes))
        }

        // The launch gate (RFD 0112's row for a start that fails).
        "launch_gate_admit" => {
            let mut r: GateAdmit = codec.de()?;
            let admit = r.gate.admit(r.now_ms, r.identity);
            codec.ser(&GateAdmitReply { admit, gate: r.gate })
        }
        "launch_gate_end" => {
            let mut r: GateEnd = codec.de()?;
            if r.served {
                r.gate.served();
            } else if r.abandoned {
                r.gate.abandon();
            } else {
                r.gate.end(r.now_ms, r.failure, r.identity);
            }
            codec.ser(&r.gate)
        }
        "launch_gate_notice" => {
            let r: GateNotice = codec.de()?;
            codec.ser(&launch_gate::notice(&r.gate, r.now_ms, r.socket_answers))
        }
        "launch_gate_classify" => {
            let r: GateClassify = codec.de()?;
            let class = match (r.error, r.acpmux) {
                (Some(e), _) => {
                    let detail =
                        format!("{} {}", e.detail.as_deref().unwrap_or_default(), e.description);
                    launch_gate::classify_ensure(
                        &e.kind,
                        &detail,
                        e.is_disk_full() || failure::says_disk_full(&e.description),
                    )
                }
                (None, Some(case)) => launch_gate::classify_acpmux(&case),
                (None, None) => return Err(OpError::Invalid),
            };
            codec.ser(&class)
        }
        "launch_gate_backoff_ms" => {
            let r: BackoffRequest = codec.de()?;
            codec
                .ser(&launch_gate::backoff_ms(u32::try_from(r.failed_in_a_row).unwrap_or(u32::MAX)))
        }

        // Environments.
        "terminal_filter" => {
            let r: EnvOnly = codec.de()?;
            codec.ser(&terminal_env::filter(&r.environment))
        }
        "terminal_environment" => {
            let r: LoginTerminal = codec.de()?;
            codec.ser(&terminal_env::terminal(r.login.as_ref(), &r.base))
        }
        "daemon_environment" => {
            let r: LoginTerminal = codec.de()?;
            codec.ser(&terminal_env::daemon(r.login.as_ref(), &r.base, &r.overrides))
        }
        "daemon_identity_keys" => {
            codec.empty_check()?;
            codec.ser(&terminal_env::DAEMON_IDENTITY_KEYS)
        }
        "term" => {
            let r: TermRequest = codec.de()?;
            codec.ser(terminal_env::term(r.prefers_ghostty_term, &r.home, &Fs::from_request(r.fs)))
        }
        "ghostty_identity" => {
            let r: TermRequest = codec.de()?;
            let fs = Fs::from_request(r.fs);
            codec.ser(&terminal_env::ghostty(
                r.resources_directory.as_deref(),
                r.prefers_ghostty_term,
                &r.home,
                &fs,
            ))
        }
        "terminal_spawn_environment" => {
            let r: SpawnRequest = codec.de()?;
            let fs = Fs::from_request(r.fs);
            let term = terminal_env::term(r.prefers_ghostty_term, &r.home, &fs);
            codec.ser(&terminal_env::spawn(
                r.login.as_ref(),
                &r.base,
                &r.overrides,
                term,
                r.integration.as_ref(),
                r.cli.as_ref(),
                &r.home,
                &fs,
            ))
        }
        "shell_integration_apply" => {
            let mut r: IntegrationRequest = codec.de()?;
            r.integration.apply_in_place(
                &mut r.env,
                r.shell.as_deref(),
                &r.home,
                &Fs::from_request(r.fs),
            );
            codec.ser(&r.env)
        }
        "shell_integration_features" => {
            let r: IntegrationRequest = codec.de()?;
            codec.ser(&r.integration.features_value())
        }
        "shell_integration_shell" => {
            let r: IntegrationRequest = codec.de()?;
            let name = r.integration.shell_for(r.shell.as_deref()).map(|m| match m {
                crate::shell_integration::Mode::None => "none",
                crate::shell_integration::Mode::Detect => "detect",
                crate::shell_integration::Mode::Bash => "bash",
                crate::shell_integration::Mode::Elvish => "elvish",
                crate::shell_integration::Mode::Fish => "fish",
                crate::shell_integration::Mode::Nushell => "nushell",
                crate::shell_integration::Mode::Zsh => "zsh",
            });
            codec.ser(&name)
        }
        "shell_arguments" => {
            let r: IntegrationEnv = codec.de()?;
            codec.ser(&shell_arguments(&r.env))
        }
        "bundled_cli_apply" => {
            let mut r: CliRequest = codec.de()?;
            r.cli.apply_in_place(&mut r.env, &Fs::from_request(r.fs));
            codec.ser(&r.env)
        }

        // The login environment.
        "login_capture_plan" => {
            let r: CapturePlanRequest = codec.de()?;
            codec.ser(&login_env::capture_plan(
                r.shell.as_deref(),
                &r.base,
                r.user_shell.as_deref(),
            ))
        }
        "login_store_encode" => {
            let r: EnvOnly = codec.de()?;
            codec.ser(&login_env::store_encode(&r.environment))
        }
        "login_store_decode" => {
            let r: Text = codec.de()?;
            codec.ser(&login_env::store_decode(&r.text))
        }

        // The legacy channel session and launch snapshots.
        "legacy_channel" => {
            let r: Adopt = codec.de()?;
            codec.ser(&legacy::channel(r.bundle_id.as_deref(), &r.session))
        }
        "legacy_adopts" => {
            let r: Adopt = codec.de()?;
            codec.ser(&legacy::adopts(&legacy::AdoptInput {
                application_support: &r.application_support,
                bundle_id: r.bundle_id.as_deref(),
                session: &r.session,
                state_directory: r.state_directory.as_deref(),
                remembered_snapshot: r.remembered_snapshot.as_deref(),
                now: &r.now,
            }))
        }
        "find_launch_snapshot" => {
            let r: Snapshot = codec.de()?;
            codec.ser(
                &r.state_directory
                    .as_deref()
                    .and_then(|dir| legacy::find_snapshot(&r.session, dir)),
            )
        }
        "snapshot_workspaces" => {
            let r: Snapshot = codec.de()?;
            codec.ser(&legacy::workspaces(r.path.as_deref().unwrap_or_default(), r.touched_only))
        }

        // The launch's Cloud environment read (no child process, no fetch).
        "cloud_environment_launch_read" => codec.ser(&cloud_environment::launch_read(&codec.de()?)),

        // The Cloud link process.
        "cloud_link_ensure_arguments" => {
            let r: LinkRequest = codec.de()?;
            codec.ser(&r.link.ensure_arguments(&r.install))
        }
        "cloud_link_stop_arguments" => {
            let r: LinkRequest = codec.de()?;
            codec.ser(&r.link.verb_arguments("stop"))
        }
        "cloud_link_archive_arguments" => {
            let r: LinkRequest = codec.de()?;
            codec.ser(&r.link.verb_arguments("archive"))
        }
        "cloud_link_environment" => {
            let r: LinkRequest = codec.de()?;
            codec.ser(&r.link.environment(&r.base, &r.runtime_base))
        }
        "cloud_link_state_directory" => {
            let r: LinkRequest = codec.de()?;
            codec.ser(&r.link.state_directory())
        }
        "cloud_link_parse_ensure" => {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            enum Reply<O, E> {
                Ok(O),
                Error(E),
            }
            let r: LinkRequest = codec.de()?;
            let reply = match cloud_link::parse_ensure(&r.stdout, r.needs_pid) {
                Ok(ensured) => Reply::Ok(ensured),
                Err(error) => Reply::Error(error),
            };
            codec.ser(&reply)
        }
        "cloud_link_last_line" => {
            let r: Text = codec.de()?;
            codec.ser(cloud_link::last_line(&r.text))
        }
        "cloud_link_state_root" => {
            let r: LinkRequest = codec.de()?;
            let reply = cloud_link::state_root(r.own.as_deref(), r.default_root.as_deref())
                .map(|(root, own)| StateRootReply { root, own });
            codec.ser(&reply)
        }

        // The install key.
        "install_key_parse" => {
            let r: KeyRequest = codec.de()?;
            codec.ser(&key_reply(r.key()))
        }
        "install_key_generate" => {
            let r: KeyRequest = codec.de()?;
            let key = cmux_local_auth::frontend_proof::unhex::<32>(
                r.key_hex.as_deref().unwrap_or_default(),
            );
            let random = r.id_random_hex.as_deref().and_then(unhex_any);
            codec.ser(&key_reply(
                key.zip(random).and_then(|(key, random)| InstallKey::generate(key, &random)),
            ))
        }
        "install_key_valid_id" => {
            let r: KeyRequest = codec.de()?;
            codec.ser(&cmux_local_auth::frontend_proof::valid_install_id(
                r.install_id.as_deref().unwrap_or_default(),
            ))
        }
        "install_key_proof" => {
            let r: KeyRequest = codec.de()?;
            codec
                .ser(&r.key().and_then(|key| key.proof(r.nonce_hex.as_deref().unwrap_or_default())))
        }
        _ => {
            codec.empty_check()?;
            Err(OpError::Unknown)
        }
    }
}

#[derive(Deserialize)]
struct IntegrationEnv {
    #[serde(default)]
    env: Env,
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b.wrapping_sub(b'0')),
        b'a'..=b'f' => Some(b.wrapping_sub(b'a').wrapping_add(10)),
        b'A'..=b'F' => Some(b.wrapping_sub(b'A').wrapping_add(10)),
        _ => None,
    }
}

fn unhex_any(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for pair in bytes.chunks_exact(2) {
        let hi = hex_nibble(*pair.first()?)?;
        let lo = hex_nibble(*pair.get(1)?)?;
        out.push((hi << 4) | lo);
    }
    Some(out)
}
