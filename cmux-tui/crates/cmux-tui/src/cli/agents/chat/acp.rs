use super::*;

    //! The acpmux linked into this binary: the one at `socket` (the app's own, `agent.acpmux`),
    //! else the one at the home `cmux acp` uses (`ACPMUX_SOCKET` first). A chat verb never starts
    //! the acpmux daemon.

    use std::path::Path;
    use std::sync::Arc;

    use serde_json::{Value, json};

    fn block_on<T>(work: impl Future<Output = anyhow::Result<T>>) -> Result<T, String> {
        crate::acp::configure_home();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?
            .block_on(work)
            .map_err(|error| format!("{error:#}"))
    }

    /// The socket `cmux acp` reaches from here (`ACPMUX_SOCKET`, else its home's).
    pub(super) fn own_socket() -> std::path::PathBuf {
        crate::acp::configure_home();
        acpmux::config::socket_path()
    }

    async fn client(socket: Option<&Path>) -> anyhow::Result<Arc<acpmux::client::Client>> {
        match socket {
            Some(path) => acpmux::client::Client::connect(path).await,
            None => acpmux::deliver::connect().await,
        }
    }

    /// One runtime and one connection per acpmux for this process's reads (a lookup, a wait, a
    /// page of events), kept across calls: `cmux chat --wait` waits, reads the turn's start and
    /// reads the turn, and each read used to build a runtime and dial, hello and all, again
    /// (goal local-instant-start). Only reads share it: a prompt, a kill or a new chat keeps its
    /// own connection, which closes when it answers, as before. Statics, never dropped: its one
    /// worker drives the connections between calls and from any thread, and ends with the
    /// process.
    static READS: std::sync::OnceLock<tokio::runtime::Runtime> = std::sync::OnceLock::new();
    type Reader = (Option<std::path::PathBuf>, Arc<acpmux::client::Client>);
    static READERS: std::sync::Mutex<Vec<Reader>> = std::sync::Mutex::new(Vec::new());

    fn readers() -> std::sync::MutexGuard<'static, Vec<Reader>> {
        READERS.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// `work` on the shared connection to the acpmux at `socket` (see [`READS`]): dialed once,
    /// again once the daemon closed it (a restart, an update), and then `work` runs again.
    fn read_on<T>(
        socket: Option<&Path>,
        work: impl AsyncFn(Arc<acpmux::client::Client>) -> anyhow::Result<T>,
    ) -> Result<T, String> {
        crate::acp::configure_home();
        let runtime = match READS.get() {
            Some(runtime) => runtime,
            None => {
                let runtime = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(1)
                    .thread_name("cmux-acpmux-reads")
                    .enable_all()
                    .build()
                    .map_err(|error| error.to_string())?;
                READS.get_or_init(|| runtime)
            }
        };
        let key = socket.map(Path::to_path_buf);
        runtime
            .block_on(async {
                let known = {
                    let mut readers = readers();
                    readers.retain(|(_, client)| !client.is_closed());
                    readers.iter().find(|(at, _)| *at == key).map(|(_, client)| client.clone())
                };
                if let Some(client) = known {
                    let answer = work(client.clone()).await;
                    if answer.is_ok() || !client.is_closed() {
                        return answer;
                    }
                    readers().retain(|(_, kept)| !Arc::ptr_eq(kept, &client));
                }
                let client = client(socket).await?;
                readers().push((key.clone(), client.clone()));
                work(client).await
            })
            .map_err(|error| format!("{error:#}"))
    }

    /// Whether `session`'s queue still holds prompt `prompt_id` (`_acpmux/queue_get` finds it);
    /// false once it went in or left. An acpmux that cannot say answers an error.
    pub(in crate::cli) fn in_queue(
        session: &str,
        prompt_id: &str,
        socket: Option<&Path>,
    ) -> Result<bool, String> {
        read_on(socket, async |client| {
            match client
                .request(
                    acpmux::rpc::method::MUX_QUEUE_GET,
                    json!({"sessionId": session, "promptId": prompt_id}),
                )
                .await
            {
                Ok(found) => Ok(found.get("promptId").is_some_and(|id| id == prompt_id)),
                Err(error) => {
                    let error = format!("{error:#}");
                    // Not queued: it ran, or never was (`hub/queue_approve.rs` `not_waiting`).
                    if error.contains("queue.not_found") || error.contains("no prompt waits") {
                        Ok(false)
                    } else {
                        Err(anyhow::anyhow!(error))
                    }
                }
            }
        })
    }

    /// The id and `_acpmux/info` of the session `key` names.
    pub(in crate::cli) fn lookup(
        key: &str,
        socket: Option<&Path>,
    ) -> Result<(String, Value), String> {
        read_on(socket, async |client| {
            let (id, _name) = acpmux::deliver::resolve_session(&client, key).await?;
            let info =
                client.request(acpmux::rpc::method::MUX_INFO, json!({"sessionId": id})).await?;
            Ok((id, info))
        })
    }

    /// Starts a chat in `cwd` with `meta` as its `_meta.acpmux`; the
    /// `session/new` reply. No `cwd`: the peer `meta` names picks the folder (`acpmux new --on`).
    pub(super) fn require_inference_feature(
        meta: &Value,
        daemon_supports: bool,
    ) -> Result<(), String> {
        let requested = meta
            .get(acpmux::cli::command_new::INFERENCE_FEATURE)
            .is_some_and(|value| !value.is_null());
        acpmux::cli::command_new::require_inference_feature(requested, daemon_supports)
            .map_err(str::to_owned)
    }

    pub(in crate::cli) fn new_session(
        cwd: Option<&str>,
        meta: Value,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        let mut params = json!({"mcpServers": [], "_meta": {"acpmux": meta}});
        if let (Some(cwd), Some(object)) = (cwd, params.as_object_mut()) {
            object.insert("cwd".into(), json!(cwd));
        }
        block_on(async {
            let client = client(socket).await?;
            let meta = params.pointer("/_meta/acpmux").unwrap_or(&Value::Null);
            require_inference_feature(
                meta,
                client.daemon_lists(acpmux::cli::command_new::INFERENCE_FEATURE),
            )
            .map_err(anyhow::Error::msg)?;
            client.request(acpmux::rpc::method::SESSION_NEW, params).await
        })
    }

    /// The acpmux's placement verdict (`_acpmux/place`), as `acpmux machine pick` reads it.
    pub(super) fn place(socket: Option<&Path>) -> Result<Value, String> {
        block_on(async { client(socket).await?.request("_acpmux/place", json!({})).await })
    }

    /// The acpmux's peers (`_acpmux/peers`), as `acpmux host` reads them.
    pub(super) fn peers(socket: Option<&Path>) -> Result<Value, String> {
        block_on(async { client(socket).await?.request("_acpmux/peers", json!({})).await })
    }

    /// Queues `text` as a prompt of `session` and returns once acpmux accepted it (started, or
    /// queued behind a running turn), as `acpmux send --no-wait` does. With no `provenance` it
    /// is the chat's own prompt, as a person types it; with one, another agent's message
    /// (`prompt_provenance.rs`). `id` is the prompt id: a resend with it runs once.
    pub(in crate::cli) fn prompt(
        session: &str,
        text: &str,
        id: &str,
        provenance: Option<&Value>,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        block_on(async {
            let client = client(socket).await?;
            acpmux::deliver::deliver(client, session, text, id, false, provenance).await
        })
    }

    /// [`prompt`] with the files at `paths` (`acpmux::attach::blocks_for`, as `acpmux send
    /// --attach` adds them); the uploads' progress lines go to stderr.
    pub(in crate::cli) fn prompt_attached(
        session: &str,
        text: &str,
        id: &str,
        paths: &[std::path::PathBuf],
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        block_on(async {
            let client = client(socket).await?;
            let say = |line: &str| eprintln!("{line}");
            acpmux::deliver::deliver_attached(client, session, text, id, false, None, paths, &say)
                .await
        })
    }

    /// Ends the session and deletes its record (`_acpmux/kill` with purge).
    pub(in crate::cli) fn kill(session: &str, socket: Option<&Path>) -> Result<(), String> {
        block_on(async {
            client(socket)
                .await?
                .request(
                    acpmux::rpc::method::MUX_KILL,
                    json!({"sessionId": session, "purge": true}),
                )
                .await?;
            Ok(())
        })
    }

    /// Cancels the session's running turn (`session/cancel`).
    pub(in crate::cli) fn cancel(session: &str, socket: Option<&Path>) -> Result<(), String> {
        block_on(async {
            client(socket)
                .await?
                .request(acpmux::rpc::method::SESSION_CANCEL, json!({"sessionId": session}))
                .await?;
            Ok(())
        })
    }

    /// Changes the chat's active model (`session/set_model`).
    pub(in crate::cli) fn set_model(
        session: &str,
        model: &str,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        block_on(async {
            client(socket)
                .await?
                .request(
                    acpmux::rpc::method::SESSION_SET_MODEL,
                    json!({"sessionId": session, "modelId": model}),
                )
                .await
        })
    }

    /// Changes the chat's active mode (`session/set_mode`).
    pub(in crate::cli) fn set_mode(
        session: &str,
        mode: &str,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        block_on(async {
            client(socket)
                .await?
                .request(
                    acpmux::rpc::method::SESSION_SET_MODE,
                    json!({"sessionId": session, "modeId": mode}),
                )
                .await
        })
    }

    /// Changes an arbitrary ACP session config option (`session/set_config_option`).
    pub(in crate::cli) fn set_config_option(
        session: &str,
        config: &str,
        value: &str,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        block_on(async {
            client(socket)
                .await?
                .request(
                    acpmux::rpc::method::SESSION_SET_CONFIG_OPTION,
                    json!({"sessionId": session, "configId": config, "value": value}),
                )
                .await
        })
    }

    /// `_acpmux/wait` on `session` until its turn ended, it asks for a permission or it
    /// closed, at most `timeout`: the daemon answers on the chat's own events, as `acpmux wait`
    /// does, so the caller learns of the turn's end when acpmux records it (turn.rs).
    pub(in crate::cli) fn wait_turn(
        session: &str,
        timeout: std::time::Duration,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        let timeout_ms = u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX);
        read_on(socket, async |client| {
            client
                .request(
                    acpmux::rpc::method::MUX_WAIT,
                    json!({"sessions": [session], "until": ["ready", "permission", "closed"],
                           "timeoutMs": timeout_ms}),
                )
                .await
        })
    }

    /// `_acpmux/wait` on `session` until it reaches one of `until` (`running`, `ready`,
    /// `closed`, ...), at most `timeout`: the daemon answers on the chat's own events, so a
    /// waiter learns of a turn's start or end when acpmux records it, with no polling.
    pub(in crate::cli) fn wait_until(
        session: &str,
        until: &[&str],
        timeout: std::time::Duration,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        let timeout_ms = u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX);
        read_on(socket, async |client| {
            client
                .request(
                    acpmux::rpc::method::MUX_WAIT,
                    json!({"sessions": [session], "until": until, "timeoutMs": timeout_ms}),
                )
                .await
        })
    }

    /// Sets `session`'s tags `set` (`_acpmux/tag`), each living `ttl_seconds`.
    pub(in crate::cli) fn set_tags(
        session: &str,
        set: &Value,
        ttl_seconds: u64,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        read_on(socket, async |client| {
            client
                .request(
                    acpmux::rpc::method::MUX_TAG,
                    json!({"sessionId": session, "set": set, "ttlSeconds": ttl_seconds}),
                )
                .await
        })
    }

    /// The acpmux's harness catalog (`_acpmux/harnesses`: `harnesses`, `families`,
    /// `defaultHarness`, `defaults`), the one a new chat there resolves its agent from; the dial
    /// and the answer together at most `timeout` (a daemon still reading its login shell answers
    /// once it has; a dial waits for a daemon that is starting). Its own connection, as
    /// [`new_session`] has: it runs on a thread of its own beside the start's other reads.
    pub(in crate::cli) fn harnesses(
        socket: Option<&Path>,
        timeout: std::time::Duration,
    ) -> Result<Value, String> {
        block_on(async {
            tokio::time::timeout(timeout, async {
                client(socket).await?.request(acpmux::rpc::method::MUX_HARNESSES, json!({})).await
            })
            .await
            .map_err(|_| anyhow::anyhow!("no answer in {} ms", timeout.as_millis()))?
        })
    }

    /// Follows `session`'s live `session/update`s on a connection of its own (`_acpmux/attach`,
    /// hidden, no history: the attach subscribes it) and hands each update's params to `each`
    /// until `each` says stop, the daemon closes the connection, or `deadline` passes.
    pub(in crate::cli) fn follow_updates(
        session: &str,
        socket: Option<&Path>,
        deadline: std::time::Instant,
        mut each: impl FnMut(&Value) -> bool,
    ) -> Result<(), String> {
        use acpmux::rpc::{Message, method};
        block_on(async {
            let client = client(socket).await?;
            let mut notes = client
                .notifications()
                .await
                .ok_or_else(|| anyhow::anyhow!("notifications already taken"))?;
            client
                .request(
                    method::MUX_ATTACH,
                    json!({"sessionId": session, "limit": 0, "visible": false}),
                )
                .await?;
            let end = tokio::time::Instant::from_std(deadline);
            loop {
                let Ok(Some(note)) = tokio::time::timeout_at(end, notes.recv()).await else {
                    return Ok(());
                };
                let Message::Notification { method: name, params } = note else { continue };
                if name == method::MUX_DISCONNECTED {
                    return Ok(());
                }
                let params = params.unwrap_or(Value::Null);
                let ours = params.get("sessionId").and_then(Value::as_str) == Some(session);
                if name == method::SESSION_UPDATE && ours && !each(&params) {
                    return Ok(());
                }
            }
        })
    }

    /// One page of the session's events after `after_seq`.
    pub(in crate::cli) fn events(
        session: &str,
        after_seq: u64,
        limit: u64,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        read_on(socket, async |client| {
            client
                .request(
                    acpmux::rpc::method::MUX_EVENTS,
                    json!({"sessionId": session, "afterSeq": after_seq, "limit": limit,
                           "maxBytes": 4 << 20}),
                )
                .await
        })
    }

    /// The newest `limit` of the session's events before `before_seq` (newest first), as `acp last`
    /// reads back from the end.
    pub(in crate::cli) fn events_before(
        session: &str,
        before_seq: u64,
        limit: u64,
        socket: Option<&Path>,
    ) -> Result<Value, String> {
        read_on(socket, async |client| {
            client
                .request(
                    acpmux::rpc::method::MUX_EVENTS,
                    json!({"sessionId": session, "beforeSeq": before_seq, "limit": limit,
                           "maxBytes": 4 << 20}),
                )
                .await
        })
    }
