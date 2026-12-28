//! Client library used by the CLI and TUI: connect to the daemon socket,
//! send requests, and receive notifications.

use crate::no_panic::JsonExt;
use crate::no_panic::LockExt;
use crate::rpc::{Message, RpcError, method};
use anyhow::{Context, Result};
use futures::{Stream, StreamExt};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc, oneshot};

type PendingReplies = StdMutex<HashMap<String, oneshot::Sender<Result<Value, RpcError>>>>;

/// The caller owns its reply slot. Dropping a timed-out or cancelled request forgets the
/// waiter even when the daemon never replies. This does not cancel work already sent.
struct PendingRequest<'a> {
    replies: &'a PendingReplies,
    key: String,
}

impl Drop for PendingRequest<'_> {
    fn drop(&mut self) {
        self.replies.lock_or_recover().remove(&self.key);
    }
}

pub struct Client {
    /// Build id the daemon reported at initialize, for mismatch hints.
    daemon_build: std::sync::Mutex<Option<String>>,
    /// The session this connection proved at initialize, never the caller's claim.
    proven_caller_session: std::sync::OnceLock<String>,
    /// Absolute path to the CLI bundled with the app that started the daemon,
    /// when the daemon was launched by an app. A standalone acpmux CLI does
    /// not inherit the app's environment, so this is how `--group` finds the
    /// matching app CLI from a plain shell.
    daemon_cli_path: std::sync::Mutex<Option<std::path::PathBuf>>,
    /// The home the daemon named at initialize (a local connection's only), where its host
    /// sender token is ([`Client::sender_token`]).
    daemon_home: std::sync::Mutex<Option<std::path::PathBuf>>,
    /// The socket this client connected to: a list caller opens its v2 list on it
    /// (`cli/list_read.rs`).
    socket: std::path::PathBuf,
    /// The wire ABI the daemon named at initialize (`_meta.acpmux.abi`); 0 for a daemon from
    /// before the field ([`crate::protocol::peer_abi`]).
    daemon_abi: std::sync::atomic::AtomicU32,
    /// The features the daemon listed at initialize (`_meta.acpmux.features`).
    daemon_features: std::sync::Mutex<Vec<String>>,
    /// The stable capabilities the daemon listed at initialize (`_meta.acpmux.capabilities`).
    daemon_capabilities: std::sync::Mutex<Vec<String>>,
    /// The full `initialize` reply from this connection, reused by callers that inspect it.
    init_reply: std::sync::Mutex<Option<Value>>,
    /// The person challenge `{nonce, connection}` of this connection, when the
    /// daemon offered one at initialize (`hub/person.rs`).
    person_challenge: std::sync::Mutex<Option<(String, String)>>,
    out: mpsc::Sender<String>,
    next_id: AtomicI64,
    // Only map operations hold this lock; no I/O or await. A synchronous lock lets the
    // request's drop release its slot without spawning another task to clean up.
    pending: Arc<PendingReplies>,
    notifications: Mutex<Option<mpsc::Receiver<Message>>>,
    notif_tx: Arc<Mutex<mpsc::Sender<Message>>>,
    closed: Arc<std::sync::atomic::AtomicBool>,
    /// Print `_acpmux/admission_waiting` to stderr as it arrives
    /// ([`Client::print_admission_waiting`]), rather than queue it behind a create that may
    /// wait minutes for a new machine.
    print_admission_waiting: Arc<std::sync::atomic::AtomicBool>,
}

/// The error a client returns for a daemon whose ABI range it shares nothing with: a
/// [`DaemonError`] typed `version.incompatible`, as the daemon's own refusal would be.
fn incompatible_daemon(
    ours: crate::protocol::range::AbiRange,
    theirs: crate::protocol::range::AbiRange,
) -> anyhow::Error {
    let (message, recovery, details) =
        crate::protocol::range::incompatible(ours, theirs, "the daemon");
    anyhow::Error::new(DaemonError(crate::rpc::RpcError::new(-32600, message).with_data(json!({
        "errorKind": crate::recovery::kind::VERSION_INCOMPATIBLE,
        "recovery": recovery,
        "details": details,
    }))))
}

impl Client {
    pub async fn connect(path: &Path) -> Result<Arc<Self>> {
        Self::open_socket(path).await?.initialize(true).await
    }

    /// Connect and send one `initialize` naming `client_name`, caching its reply (`init_reply`).
    pub async fn connect_named(path: &Path, client_name: &str) -> Result<Arc<Self>> {
        Self::open_socket(path).await?.initialize_named(true, client_name).await
    }

    /// Connect a single-purpose trigger client without inheriting ambient
    /// ACPMUX caller credentials from the invoking shell/session.
    pub async fn connect_without_caller(path: &Path) -> Result<Arc<Self>> {
        Self::open_socket(path).await?.initialize(false).await
    }

    /// A renewal proves its origin from the local socket peer and inbox. Put it on the wire
    /// before waiting for the daemon; it needs none of the normal hello's caller capabilities.
    pub(crate) async fn renew_registration(path: &Path, params: Value) -> Result<Value> {
        let client = Self::open_socket(path).await?;
        client.request(method::MUX_REGISTER, params).await
    }

    async fn open_socket(path: &Path) -> Result<Arc<Self>> {
        let stream = crate::local_stream::connect(path)
            .await
            .with_context(|| format!("connect {}", path.display()))?;
        let (rd, mut wr) = crate::local_stream::split(stream);
        let (out, mut out_rx) = mpsc::channel::<String>(1024);
        tokio::spawn(async move {
            while let Some(line) = out_rx.recv().await {
                if wr.write_all(line.as_bytes()).await.is_err() {
                    break;
                }
            }
        });
        let lines = futures::stream::unfold(BufReader::new(rd).lines(), |mut lines| async {
            let line = lines.next_line().await.ok()??;
            Some((line, lines))
        });
        Ok(Self::from_lines(path, out, lines))
    }

    /// The holder drives an authorized hub move against this exact daemon through its usual RPCs.
    pub(crate) async fn in_process(hub: Arc<crate::hub::Hub>) -> Result<Arc<Self>> {
        let (out, requests) = mpsc::channel(32);
        let (responses, mut incoming) = mpsc::channel(32);
        hub.scope.spawn_until_cancelled(
            "hub-move-out-client",
            crate::server::serve_connection(hub.clone(), requests, responses),
        );
        let lines = futures::stream::poll_fn(move |cx| incoming.poll_recv(cx));
        Self::from_lines(&crate::config::socket_path(), out, lines).initialize(false).await
    }

    fn from_lines(
        path: &Path,
        out: mpsc::Sender<String>,
        lines: impl Stream<Item = String> + Send + 'static,
    ) -> Arc<Self> {
        let (notif_tx, notif_rx) = mpsc::channel::<Message>(4096);
        let notif_tx = Arc::new(Mutex::new(notif_tx));
        let closed = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let print_admission_waiting = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let pending = Arc::new(PendingReplies::default());
        {
            let pending = pending.clone();
            let notif_tx = notif_tx.clone();
            let closed = closed.clone();
            let print_admission_waiting = print_admission_waiting.clone();
            tokio::spawn(async move {
                tokio::pin!(lines);
                while let Some(line) = lines.next().await {
                    let Ok(msg) = Message::parse(&line) else { continue };
                    match msg {
                        Message::Response { id, result, error } => {
                            let tx = pending.lock_or_recover().remove(&id.to_string());
                            if let Some(tx) = tx {
                                let _ = tx.send(match error {
                                    Some(e) => Err(e),
                                    None => Ok(result.unwrap_or(Value::Null)),
                                });
                            }
                        }
                        Message::Notification { method: ref name, ref params }
                            if name == method::MUX_ADMISSION_WAITING
                                && print_admission_waiting.load(Ordering::Relaxed) =>
                        {
                            if let Some(text) = admission_waiting_text(params.as_ref()) {
                                eprintln!("{text}");
                            }
                        }
                        other => {
                            // Whoever holds the current receiver gets it; a
                            // dropped receiver just loses notifications and
                            // never kills the connection. A full queue drops
                            // the notification rather than stall responses.
                            let tx = notif_tx.lock().await.clone();
                            if let Err(mpsc::error::TrySendError::Full(_)) = tx.try_send(other) {
                                tracing::debug!("notification queue full; dropping a notification");
                            }
                        }
                    }
                }
                closed.store(true, Ordering::SeqCst);
                // Dropping the senders identifies transport EOF independently
                // of any message or error code supplied by the daemon.
                pending.lock_or_recover().clear();
                // The stream never ends on its own (the client keeps a
                // sender), so say goodbye explicitly.
                let tx = notif_tx.lock().await.clone();
                let _ = tx.send(Message::notification(method::MUX_DISCONNECTED, json!({}))).await;
            });
        }
        Arc::new(Self {
            daemon_build: std::sync::Mutex::new(None),
            proven_caller_session: std::sync::OnceLock::new(),
            daemon_cli_path: std::sync::Mutex::new(None),
            daemon_home: std::sync::Mutex::new(None),
            socket: path.to_path_buf(),
            daemon_abi: std::sync::atomic::AtomicU32::new(0),
            daemon_features: std::sync::Mutex::new(Vec::new()),
            daemon_capabilities: std::sync::Mutex::new(Vec::new()),
            init_reply: std::sync::Mutex::new(None),
            person_challenge: std::sync::Mutex::new(None),
            out,
            next_id: AtomicI64::new(1),
            pending,
            notifications: Mutex::new(Some(notif_rx)),
            notif_tx,
            closed,
            print_admission_waiting,
        })
    }

    /// Say on stderr, when it begins, that an Auto create waits for a machine being added
    /// (`_acpmux/admission_waiting`, `hub/admission.rs`): `acpmux new --host auto`.
    pub fn print_admission_waiting(&self) {
        self.print_admission_waiting.store(true, Ordering::Relaxed);
    }

    async fn initialize(self: Arc<Self>, include_caller: bool) -> Result<Arc<Self>> {
        self.initialize_named(include_caller, "acpmux-cli").await
    }

    async fn initialize_named(
        self: Arc<Self>,
        include_caller: bool,
        client_name: &str,
    ) -> Result<Arc<Self>> {
        let mut hello = json!({"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": client_name, "version": crate::build_info::VERSION}});
        // Inside an acpmux session: say which, with the caller token the
        // daemon put in that session's env (`hub/person.rs` (a)), only to
        // the socket of the daemon that issued it (never to another daemon,
        // or whatever listens on a path the agent pointed the CLI at).
        let caller = |k: &str| crate::tool_env::var(k).filter(|v| !v.is_empty());
        let issuer = caller(crate::person_tokens::CALLER_SOCKET_ENV);
        let mut meta = serde_json::Map::new();
        if include_caller
            && let (Some(id), Some(token), true) = (
                caller("ACPMUX_SESSION_ID"),
                caller(crate::person_tokens::CALLER_TOKEN_ENV),
                issuer.is_some_and(|socket| Path::new(&socket) == self.socket),
            )
        {
            meta.insert(
                crate::meta_fields::CALLER_FIELD.to_owned(),
                json!({"sessionId": id, "token": token}),
            );
        }
        // Whether it runs in an acpmux session's environment, said positively: only a terminal
        // declaration may be the owner's own send (`cli_caller.rs`).
        crate::cli_caller::declare(&mut meta, caller);
        // The ABI hello (`abi_hello.rs`): this build's revision and build id; with the oldest
        // revision it speaks (`protocol/range.rs`), a daemon that shares none with it refuses the
        // hello typed, and one from before the check ignores the keys.
        crate::abi_hello::stamp(&mut meta);
        hello.set("_meta", json!({"acpmux": meta}));
        // Every command waits here first: a daemon that stopped answering says so (`slow_notice.rs`),
        // and past the client bound the call ends with that error (`client_deadline.rs`): one that
        // accepts and never answers held 515 `ls` clients on cmux16.
        let bound = crate::client_deadline::bound();
        let init = match tokio::time::timeout(
            bound,
            crate::slow_notice::noted(
                "the connection's hello",
                self.request(method::INITIALIZE, hello),
            ),
        )
        .await
        {
            Ok(init) => init?,
            Err(_) => {
                return Err(crate::client_deadline::not_answering(
                    &format!("the hello at {}", self.socket.display()),
                    bound,
                    crate::client_deadline::holder_pid(),
                ));
            }
        };
        if let Some(session) = init.pointer("/_meta/acpmux/callerSessionId").and_then(Value::as_str)
        {
            let _ = self.proven_caller_session.set(session.to_owned());
        }
        *self.daemon_build.lock_or_recover() =
            init.pointer("/_meta/acpmux/build").and_then(Value::as_str).map(str::to_owned);
        *self.daemon_home.lock_or_recover() =
            acpmux_client::sender_token::home_of_initialize(&init);
        *self.daemon_cli_path.lock_or_recover() = init
            .pointer("/_meta/acpmux/cliPath")
            .and_then(Value::as_str)
            .filter(|path| std::path::Path::new(path).is_absolute())
            .map(std::path::PathBuf::from);
        // A daemon from before the range check answers any hello: this side refuses one it
        // shares no ABI with, typed, so the caller reads which side to update.
        let (ours, theirs) =
            (crate::protocol::range::AbiRange::ours(), crate::protocol::range::AbiRange::of(&init));
        if init.pointer("/_meta/acpmux/abi").is_some() && ours.common(theirs).is_none() {
            return Err(incompatible_daemon(ours, theirs));
        }
        self.daemon_abi
            .store(crate::protocol::peer_abi(&init), std::sync::atomic::Ordering::Relaxed);
        if let Some(Value::Array(features)) = init.pointer("/_meta/acpmux/features") {
            *self.daemon_features.lock_or_recover() =
                features.iter().filter_map(Value::as_str).map(str::to_owned).collect();
        }
        if let Some(Value::Array(capabilities)) = init.pointer("/_meta/acpmux/capabilities") {
            *self.daemon_capabilities.lock_or_recover() =
                capabilities.iter().filter_map(Value::as_str).map(str::to_owned).collect();
        }
        if let (Some(n), Some(c)) = (
            init.pointer("/_meta/acpmux/personChallenge/nonce").and_then(Value::as_str),
            init.pointer("/_meta/acpmux/personChallenge/connection").and_then(Value::as_str),
        ) {
            *self.person_challenge.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                Some((n.to_owned(), c.to_owned()));
        }
        *self.init_reply.lock_or_recover() = Some(init);
        Ok(self)
    }

    /// The daemon's cached `initialize` reply from this connection, or `Value::Null`.
    pub fn init_reply(&self) -> Value {
        self.init_reply.lock_or_recover().clone().unwrap_or(Value::Null)
    }

    /// The session the daemon authenticated on this connection. Older daemons
    /// report none, so consumers requiring a caller binding fail closed.
    pub fn proven_caller_session(&self) -> Option<&str> {
        self.proven_caller_session.get().map(String::as_str)
    }

    /// Proves this connection is the person (`_acpmux/person_prove`) with the
    /// key the daemon was started with; must be the request right after
    /// initialize. True when the daemon accepted the proof.
    pub async fn prove_person(&self, key: &str) -> bool {
        let challenge =
            self.person_challenge.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        let Some((nonce, connection)) = challenge else { return false };
        let Some(proof) = crate::person_proof::person_proof(key, "unix", &nonce, &connection)
        else {
            return false;
        };
        self.request(method::MUX_PERSON_PROVE, json!({ "proof": proof })).await.is_ok()
    }

    /// The daemon's build id, as reported at initialize.
    pub fn daemon_build(&self) -> Option<String> {
        self.daemon_build.lock_or_recover().clone()
    }

    /// The daemon's wire ABI, as named at initialize; 0 for a daemon from before the field.
    /// A newer surface is asked for by [`Client::daemon_lists`], not by comparing this.
    pub fn daemon_abi(&self) -> u32 {
        self.daemon_abi.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// The CLI path reported by the daemon's app launcher, if any.
    pub fn daemon_cli_path(&self) -> Option<std::path::PathBuf> {
        self.daemon_cli_path.lock_or_recover().clone()
    }

    /// The socket this client connected to.
    pub fn socket(&self) -> &Path {
        &self.socket
    }

    /// Whether the daemon listed `feature` or stable capability at initialize.
    /// The host sender token to present to this daemon (`sender_token::for_daemon`): the one in
    /// the home it named at initialize, else this CLI's own when this is its own daemon.
    pub fn sender_token(&self) -> Option<crate::sender_token::Presented> {
        let home = self.daemon_home.lock_or_recover().clone();
        crate::sender_token::for_daemon(&self.socket, home.as_deref())
    }

    pub fn daemon_lists(&self, feature: &str) -> bool {
        self.daemon_features.lock_or_recover().iter().any(|f| f == feature)
            || self.daemon_capabilities.lock_or_recover().iter().any(|f| f == feature)
    }

    /// Whether the daemon explicitly advertised `surface` in `_meta.acpmux.v2Surfaces` at
    /// initialize (`Some(true/false)`), or `None` when the field was absent.
    pub fn v2_surface_advertised(&self, surface: &str) -> Option<bool> {
        let guard = self.init_reply.lock_or_recover();
        let surfaces = guard.as_ref()?.pointer("/_meta/acpmux/v2Surfaces")?.as_array()?;
        Some(surfaces.iter().any(|v| v.as_str() == Some(surface)))
    }

    /// The error for a connection that ended: says why, as far as the pid
    /// file and socket tell, and what to do.
    pub fn closed(&self, context: &str) -> anyhow::Error {
        // The pid file and panic log say only how this machine's own daemon is. A connection to
        // another socket (a move's `ssh -L` forward of another machine's daemon, a sibling
        // build's) ended for reasons they cannot tell: on a laptop a move's dropped forwards
        // read "the daemon (pid N) is still running but dropped this connection", naming the
        // local daemon, which was never on that path (2026-11-23).
        if !same_socket(&self.socket, &crate::config::socket_path()) {
            return other_socket_closed(&self.socket, context);
        }
        closed_error(context, self.daemon_build().as_deref())
    }

    /// True once the daemon has closed this connection.
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// Take the notification stream. The first call gets the original
    /// receiver; a later call gets a fresh one once the previous holder has
    /// dropped its own, so one command can stream several turns in sequence.
    /// While an earlier receiver is still held, the call is refused (`None`,
    /// logged): it used to replace that receiver silently, so the earlier
    /// holder waited on a stream that no longer got anything and a test read
    /// that as a missing event, not as two readers of one connection.
    pub async fn notifications(&self) -> Option<mpsc::Receiver<Message>> {
        if let Some(rx) = self.notifications.lock().await.take() {
            return Some(rx);
        }
        let mut current = self.notif_tx.lock().await;
        if !current.is_closed() {
            tracing::error!(
                socket = %self.socket.display(),
                "notifications() refused: an earlier receiver of this connection is still held; drop it first"
            );
            return None;
        }
        let (tx, rx) = mpsc::channel::<Message>(4096);
        *current = tx;
        Some(rx)
    }

    pub async fn request(&self, m: &str, params: Value) -> Result<Value> {
        if m != method::SESSION_NEW {
            return self.send_request(m, params).await;
        }
        let tool_call = crate::tool_env::var(crate::meta_fields::TOOL_CALL_ENV);
        let reply = self.send_request(m, with_spawn_tool_call(params, tool_call)).await?;
        self.tag_spawned_by(&reply).await;
        Ok(reply)
    }

    /// The whole session list `m` (`_acpmux/sessions` or `_acpmux/watch`) answers for `params`
    /// with no `limit`: every page of it. A list too large for one message comes in pages, each
    /// with the `nextCursor` of the rest (`server/list_reply.rs`), read here with
    /// `_acpmux/sessions` and the same filters. The pages go in an order updates do not change,
    /// so their rows are sorted back newest first, as one reply lists them; the result is one
    /// `{sessions}`. A cursor that comes again, or a page with no `sessions`, is an error,
    /// never a loop or a short list. With a `limit`, the one page it asks for.
    pub async fn whole_list(&self, m: &str, params: Value) -> Result<Value> {
        if params.get("limit").is_some_and(|limit| !limit.is_null()) {
            return self.request(m, params).await;
        }
        let mut reply = self.request(m, params.clone()).await?;
        let mut rest = params;
        if let Some(p) = rest.as_object_mut() {
            p.remove("enabled");
        }
        let mut seen = std::collections::HashSet::new();
        while let Some(cursor) = reply.as_object_mut().and_then(|r| r.remove("nextCursor")) {
            let cursor = match cursor {
                Value::String(cursor) => cursor,
                Value::Null => break,
                other => anyhow::bail!("{m}: the daemon gave the page cursor {other}"),
            };
            if !seen.insert(cursor.clone()) {
                anyhow::bail!("{m}: the daemon gave the page cursor {cursor:?} twice");
            }
            if !rest.set("cursor", Value::String(cursor.clone())) {
                anyhow::bail!(
                    "{m}: the params {rest} are not an object, so no page after cursor {cursor:?}"
                );
            }
            let mut page = self.request(method::MUX_SESSIONS, rest.clone()).await?;
            let (Some(Value::Array(rows)), Some(all)) = (
                page.get_mut("sessions").map(Value::take),
                reply.get_mut("sessions").and_then(Value::as_array_mut),
            ) else {
                anyhow::bail!("{m}: the page after cursor {cursor:?} lists no sessions");
            };
            all.extend(rows);
            if let Some(next) = page.get_mut("nextCursor").map(Value::take) {
                reply.set("nextCursor", next);
            }
        }
        if !seen.is_empty()
            && let Some(rows) = reply.get_mut("sessions").and_then(Value::as_array_mut)
        {
            crate::session_order::sort_session_summaries(rows);
        }
        Ok(reply)
    }

    /// A `session/new` that is never its caller's child: an ephemeral run (`acpmux run
    /// --ephemeral`, an agent's probe, `probe_prompt.rs`) is no subagent.
    pub async fn request_parentless(&self, m: &str, mut params: Value) -> Result<Value> {
        if m == method::SESSION_NEW {
            params = parentless(params);
        }
        self.send_request(m, params).await
    }

    /// A `session/new` sent from inside an acpmux session (its agent runs `acpmux new`,
    /// `acpmux run`) to a daemon that records no lineage (`hub/lineage.rs`): an older daemon,
    /// or a session on a peer (a family lives on one daemon). Tags the new session with that
    /// one (`hub::views::SPAWNED_BY_TAG`), so the chat lists still fold it under its parent.
    /// A daemon that records lineage decides alone: its root (`parent: null`, a caller it could
    /// not prove) is never tagged from this env var. The session exists either way; a failed
    /// tag only lists it on its own.
    async fn tag_spawned_by(&self, reply: &Value) {
        let Some(parent) = crate::tool_env::var("ACPMUX_SESSION_ID").filter(|id| !id.is_empty())
        else {
            return;
        };
        if !reply_lacks_lineage(reply) {
            return;
        }
        // A peer may return the same raw id as a local session. Keep the owner
        // namespace on the tag request just like prompts and lifecycle calls.
        let Some(id) = crate::session_identity::routed_id(reply).ok() else { return };
        let set = json!({ crate::meta_fields::SPAWNED_BY_TAG: parent });
        let _ = self.send_request(method::MUX_TAG, json!({"sessionId": id, "set": set})).await;
    }

    async fn send_request(&self, m: &str, mut params: Value) -> Result<Value> {
        // Every request leaves here, so none can carry this host's sender token to a daemon
        // that would keep it: one that did not list the feature at initialize stores and
        // forwards what it does not know (reviews of #41064 at 8cc17ed2 and 814a7eba).
        crate::sender_token::withhold_unless(
            &mut params,
            self.daemon_lists(crate::sender_token::FEATURE),
        );
        let context = format!("sending {m}");
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let key = Value::from(id).to_string();
        let (tx, rx) = oneshot::channel();
        {
            // Check and register under the lock the reader drains with after
            // it marks the connection closed, so no request slips between.
            let mut pending = self.pending.lock_or_recover();
            if self.closed.load(Ordering::SeqCst) {
                drop(pending);
                return Err(self.closed(&context));
            }
            pending.insert(key.clone(), tx);
        }
        let _pending = PendingRequest { replies: &self.pending, key };
        if self.out.send(Message::request(id, m, params).to_line()).await.is_err() {
            return Err(self.closed(&context));
        }
        // A one-shot read (`acpmux ls`) bounds each reply (`client_deadline.rs`).
        let reply = match crate::client_deadline::armed() {
            Some(crate::client_deadline::Kind::Read) => {
                let bound = crate::client_deadline::bound();
                match tokio::time::timeout(bound, rx).await {
                    Ok(reply) => reply,
                    Err(_) => {
                        return Err(crate::client_deadline::not_answering(
                            m,
                            bound,
                            crate::client_deadline::holder_pid(),
                        ));
                    }
                }
            }
            _ => rx.await,
        };
        match reply {
            Ok(Ok(v)) => Ok(v),
            Ok(Err(e)) => Err(DaemonError(e).into()),
            Err(_) => Err(self.closed(&format!("waiting for the reply to {m}"))),
        }
    }

    pub async fn notify(&self, m: &str, params: Value) -> Result<()> {
        self.out
            .send(Message::notification(m, params).to_line())
            .await
            .map_err(|_| self.closed(&format!("sending {m}")))
    }
}

/// `session/new` params that name the caller's tool call running it (`ACPMUX_TOOL_CALL_ID`,
/// when a harness exports it), unless they name one already.
fn with_spawn_tool_call(mut params: Value, tool_call: Option<String>) -> Value {
    let Some(id) = tool_call.filter(|id| !id.is_empty()) else { return params };
    if let Some(mux) = mux_meta(&mut params) {
        mux.entry(crate::meta_fields::TOOL_CALL_FIELD).or_insert(Value::String(id));
    }
    params
}

/// `session/new` params that ask for no parent (`_meta.acpmux.parent: null`).
fn parentless(mut params: Value) -> Value {
    if let Some(mux) = mux_meta(&mut params) {
        mux.insert(crate::meta_fields::PARENT_FIELD.into(), Value::Null);
    }
    params
}

/// `_meta.acpmux` of a request's params, made when missing; None when they are no object.
fn mux_meta(params: &mut Value) -> Option<&mut serde_json::Map<String, Value>> {
    let meta = params.as_object_mut()?.entry("_meta").or_insert_with(|| json!({}));
    meta.as_object_mut()?.entry("acpmux").or_insert_with(|| json!({})).as_object_mut()
}

/// Whether a `session/new` reply comes from a daemon that records no lineage: a session on a
/// peer, or an older daemon (its summary has no `parent` field). A `parent` that is null is
/// this daemon's root, never one to tag.
fn reply_lacks_lineage(reply: &Value) -> bool {
    reply.get("peer").is_some()
        || !reply
            .pointer("/_meta/acpmux")
            .and_then(Value::as_object)
            .is_some_and(|m| m.contains_key(crate::meta_fields::PARENT_FIELD))
}

/// An error reply from the daemon. It prints as the message alone and
/// keeps the JSON-RPC code, so callers can tell invalid params (-32602)
/// from internal errors.
#[derive(Debug)]
pub struct DaemonError(pub RpcError);

impl std::fmt::Display for DaemonError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0.message)
    }
}

impl std::error::Error for DaemonError {}

/// A local socket/channel closure, never a JSON-RPC error received from the daemon. `cause` says why, as a
/// code (`panicked`, `dropped`, `crashed`, `socket_left`, `shut_down`), and `panic` the daemon's newest panic
/// line from just before (its thread, location and time only, never its message): a panicked request task
/// and a restart both leave the daemon running, and only the panic log tells them apart.
#[derive(Debug)]
pub struct TransportClosed {
    message: String,
    pub cause: &'static str,
    pub panic: Option<Value>,
}

impl std::fmt::Display for TransportClosed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for TransportClosed {}

/// How far back a logged panic still explains a closed connection.
const PANIC_WINDOW_MS: u64 = 10 * 60 * 1000;
/// The most of the panic log's end read for its newest line.
const PANIC_TAIL_BYTES: u64 = 64 * 1024;

/// The newest real panic in the daemon's panic log (`daemon::panic_log_path`) written within
/// [`PANIC_WINDOW_MS`] of `now_ms` by the daemon whose pid file names `pid` (none without one): `{thread, location, at_ms}`, never the message or backtrace, which
/// may quote data. None for no log, an older or test panic, or a line that does not parse.
pub(crate) fn recent_panic(path: &std::path::Path, now_ms: u64, pid: Option<i32>) -> Option<Value> {
    use std::io::{Read as _, Seek as _, SeekFrom};
    // As every state file is read: never through a symlink, never blocking on a FIFO, owner-only.
    let mut file = crate::config::private_state_file(path).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(PANIC_TAIL_BYTES))).ok()?;
    let mut tail = Vec::new();
    file.take(PANIC_TAIL_BYTES).read_to_end(&mut tail).ok()?;
    let tail = String::from_utf8_lossy(&tail);
    let line = tail.lines().rev().find(|l| !l.trim().is_empty())?;
    let v: Value = serde_json::from_str(line).ok()?;
    let at_ms = v.get("at_ms").and_then(Value::as_u64)?;
    // Only this daemon's own panic: an earlier daemon's line is no cause of this one's drop.
    let other_daemon =
        pid.is_none_or(|p| v.get("pid").and_then(Value::as_i64) != Some(i64::from(p)));
    if v.get("test").and_then(Value::as_bool) == Some(true)
        || now_ms.saturating_sub(at_ms) > PANIC_WINDOW_MS
        || other_daemon
    {
        return None;
    }
    let text =
        |k: &str| v.get(k).and_then(Value::as_str).map(|s| s.chars().take(200).collect::<String>());
    Some(json!({"thread": text("thread"), "location": text("location"), "at_ms": at_ms}))
}

/// The cause code and its sentence, from the pid file's pid, whether it runs, whether the socket is
/// there, and a recent panic.
pub(crate) fn closed_cause(
    pid: Option<i32>,
    alive: bool,
    socket: bool,
    panic: Option<&Value>,
) -> (&'static str, String) {
    let panicked = panic.map(|p| {
        let s = |k: &str| p.get(k).and_then(Value::as_str).unwrap_or("?").to_owned();
        format!(
            "; the daemon logged a panic on thread {} at {} just before",
            s("thread"),
            s("location")
        )
    });
    let (cause, why) = match (pid, alive, socket) {
        (Some(p), true, _) if panicked.is_some() => (
            "panicked",
            format!(
                "the daemon (pid {p}) is still running but dropped this connection after an internal error"
            ),
        ),
        (Some(p), true, _) => (
            "dropped",
            format!(
                "the daemon (pid {p}) is still running but dropped this connection, usually because it was restarted (`acpmux daemon shutdown`, `acpmux machine update`, a reinstall) or hit an internal error"
            ),
        ),
        (Some(p), false, _) => (
            "crashed",
            format!("the daemon (pid {p}) exited without cleaning up, most likely a crash"),
        ),
        (None, _, true) => {
            ("socket_left", "the daemon stopped and left its socket behind".to_owned())
        }
        (None, _, false) => ("shut_down", "the daemon was shut down".to_owned()),
    };
    (cause, why + &panicked.unwrap_or_default())
}

/// Whether `a` and `b` name one socket (as written, or once resolved).
fn same_socket(a: &std::path::Path, b: &std::path::Path) -> bool {
    a == b || matches!((a.canonicalize(), b.canonicalize()), (Ok(a), Ok(b)) if a == b)
}

/// "daemon connection closed" for a connection to a socket that is not this machine's own
/// daemon's: cause `other_socket`, and no claim about the local daemon.
pub(crate) fn other_socket_closed(socket: &std::path::Path, context: &str) -> anyhow::Error {
    TransportClosed {
        message: format!(
            "daemon connection closed while {context}: the connection to the daemon at {} ended \
             (an ssh forward of another machine's daemon, or another build's socket; this \
             machine's own daemon is not on that path)",
            socket.display()
        ),
        cause: "other_socket",
        panic: None,
    }
    .into()
}

/// "daemon connection closed" with a cause: the pid file and socket say
/// whether the daemon is still running (it dropped us: a restart or an
/// internal error), died without cleanup (a crash), or was shut down; the
/// panic log says whether a panic came just before.
pub fn closed_error(context: &str, daemon_build: Option<&str>) -> anyhow::Error {
    use std::io::Read as _;

    let home = crate::config::home();
    // The daemon's owner record names it by pid, start time and boot (`daemon/supervision.rs`):
    // a pid that a crash or a reboot left behind and another process now holds reads dead, so
    // the next command starts a daemon instead of waiting on a stranger (F7). An unreadable
    // record proves nothing and reads as running. A daemon from before the record wrote only
    // `daemon.pid`.
    let (pid, alive) = match crate::daemon::supervision::owner(&home) {
        Some(owner) => {
            (i32::try_from(owner.pid).ok(), owner.liveness() != cmux_supervise_core::Liveness::Dead)
        }
        None => {
            let pid = crate::config::private_state_file(&home.join("daemon.pid"))
                .and_then(|mut file| {
                    let mut text = String::new();
                    file.read_to_string(&mut text)?;
                    Ok(text)
                })
                .ok()
                .and_then(|s| s.trim().parse::<i32>().ok());
            // Alive only while that pid still holds this home's daemon lock: a bare
            // `kill(pid, 0)` reads a pid a reboot handed to another process as the daemon
            // "still running but dropped this connection".
            #[cfg(unix)]
            let alive = pid.is_some_and(|p| {
                u32::try_from(p).is_ok_and(|p| {
                    crate::daemon::live_holder_pid(&home.join("daemon.lock")) == Some(p)
                })
            });
            #[cfg(not(unix))]
            let alive = pid.is_some();
            (pid, alive)
        }
    };
    let socket = crate::config::socket_path().exists();
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64);
    let panic = recent_panic(&crate::config::panic_log_path(), now_ms, pid);
    let (cause, why) = closed_cause(pid, alive, socket, panic.as_ref());
    let build = match daemon_build {
        Some(b) if b != crate::build_info::build() => {
            format!(" It ran build {b}; this command is build {}.", crate::build_info::build())
        }
        _ => String::new(),
    };
    TransportClosed {
        message: format!(
            "daemon connection closed while {context}: {why}.{build} The next acpmux command starts a daemon; its log is {}",
            home.join("daemon.log").display()
        ),
        cause,
        panic,
    }
    .into()
}

/// The stderr line of an `_acpmux/admission_waiting` note: its warning.
fn admission_waiting_text(params: Option<&Value>) -> Option<String> {
    let warning = params?.get("warning")?.as_str()?;
    Some(format!("acpmux: {warning}"))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "client_closed_tests.rs"]
mod closed_tests;

#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "client_cancel_tests.rs"]
mod cancel_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "client_lineage_tests.rs"]
mod lineage_tests;
