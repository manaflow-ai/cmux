//! The daemon's hosted-forum owner: the `cmux-forum-hosted` client set up from the env on first
//! use, its runtime, and how a failed call reads. The routed `forum.*` ops that use it are in
//! `server/forum_routed.rs`; the owner sits below `server` so `Mux` (`CloudServices.forum`) names
//! no server type (RFD 0174 slice 5, breaking cmux-tui-core's cycle at `server`).

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use cmux_forum_hosted::{
    Credential, ForumClient, ForumError, Request, Response, Transport, TransportError,
};
use serde_json::json;

use crate::resource::ResourceError;

pub(crate) const URL_ENV: &str = "CMUX_FORUM_URL";
pub(crate) const TEAM_ENV: &str = "CMUX_FORUM_TEAM";
pub(crate) const KEY_ENV: &str = "CMUX_FORUM_KEY";
/// Longest one op waits on the hosted forum, every request it makes included.
pub(crate) const CALL_TIMEOUT: Duration = Duration::from_secs(15);

type Sent<'a> = Pin<Box<dyn Future<Output = Result<Response, TransportError>> + Send + 'a>>;

trait Erased: Send + Sync {
    fn send_boxed(&self, request: Request) -> Sent<'_>;
}

impl<T: Transport> Erased for T {
    fn send_boxed(&self, request: Request) -> Sent<'_> {
        Box::pin(self.send(request))
    }
}

/// Any [`Transport`]: reqwest in the daemon, a fake in tests.
#[derive(Clone)]
pub(crate) struct AnyTransport(Arc<dyn Erased>);

impl AnyTransport {
    pub(crate) fn new<T: Transport + 'static>(transport: T) -> Self {
        Self(Arc::new(transport))
    }
}

impl Transport for AnyTransport {
    async fn send(&self, request: Request) -> Result<Response, TransportError> {
        self.0.send_boxed(request).await
    }
}

/// The hosted forum the page reads, or why there is none.
pub(crate) struct ForumOwner {
    pub(crate) forum: Result<Hosted, &'static str>,
    runtime: OnceLock<Option<tokio::runtime::Runtime>>,
}

pub(crate) struct Hosted {
    pub(crate) client: ForumClient<AnyTransport>,
    pub(crate) team: String,
    key: String,
}

/// Never shows the key.
impl std::fmt::Debug for ForumOwner {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let team = self.forum.as_ref().map(|h| h.team.as_str()).ok();
        f.debug_struct("ForumOwner").field("team", &team).finish_non_exhaustive()
    }
}

impl ForumOwner {
    /// A forum over `transport` for `team`, signing with the agent key `key`.
    pub(crate) fn new(transport: AnyTransport, team: &str, key: &str) -> Self {
        let client =
            ForumClient::new(transport, team, Credential::AgentKey { key: key.to_owned() });
        Self {
            forum: Ok(Hosted { client, team: team.to_owned(), key: key.to_owned() }),
            runtime: OnceLock::new(),
        }
    }

    pub(crate) fn not_set_up() -> Self {
        Self { forum: Err("not_set_up"), runtime: OnceLock::new() }
    }

    /// The forum the env sets up, or none.
    pub(crate) fn from_env() -> Self {
        let var =
            |k: &str| std::env::var(k).ok().map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
        let (Some(team), Some(key)) = (var(TEAM_ENV), var(KEY_ENV)) else {
            return Self::not_set_up();
        };
        let url = var(URL_ENV).unwrap_or_else(|| cmux_forum_hosted::DEVELOPMENT_BASE_URL.into());
        Self::at(url, &team, &key)
    }

    /// The forum at `url` for `team`, signing with the agent key `key`.
    pub(crate) fn at(url: String, team: &str, key: &str) -> Self {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let Ok(headers) = cmux_build_space::headers() else {
            return Self { forum: Err("build_space"), runtime: OnceLock::new() };
        };
        let http = cmux_egress::client_builder("cmux_tui_core::server::forum_routed")
            .default_headers(headers)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("cmux-tui/", env!("CARGO_PKG_VERSION")))
            .timeout(CALL_TIMEOUT)
            .build();
        let Ok(http) = http else {
            return Self { forum: Err("http_client"), runtime: OnceLock::new() };
        };
        let transport = AnyTransport::new(cmux_forum_hosted::HttpTransport::new(url, http));
        Self::new(transport, team, key)
    }

    /// Runs `call` to its end on the owner's runtime, within [`CALL_TIMEOUT`].
    pub(crate) fn block_on<R>(
        &self,
        operation: &str,
        call: impl Future<Output = Result<R, ForumError>>,
    ) -> Result<R, ResourceError> {
        let runtime = self.runtime.get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(1)
                .thread_name("cmux-forum")
                .enable_all()
                .build()
                .ok()
        });
        let Some(runtime) = runtime else {
            return Err(failed(
                operation,
                "forum.unavailable",
                "the forum's runtime did not start",
            ));
        };
        match runtime.block_on(async { tokio::time::timeout(CALL_TIMEOUT, call).await }) {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(error)) => Err(self.refusal(operation, &error)),
            Err(_) => Err(failed(
                operation,
                "forum.timeout",
                &format!("The hosted forum did not answer within {} s.", CALL_TIMEOUT.as_secs()),
            )),
        }
    }

    /// A failed call as the page reads it: `extra.code` names the class, the text never the key.
    fn refusal(&self, operation: &str, error: &ForumError) -> ResourceError {
        let code = match error {
            ForumError::NotEnabled { .. } => "forum.not_enabled",
            ForumError::Unauthorized { .. } => "forum.unauthorized",
            ForumError::Forbidden { .. } => "forum.forbidden",
            ForumError::NotFound { .. } => "forum.not_found",
            ForumError::Invalid { .. } => "forum.invalid",
            ForumError::Conflict { .. } => "forum.conflict",
            ForumError::Gone { .. } => "forum.gone",
            ForumError::Unavailable { .. } => "forum.unavailable",
            ForumError::Api { .. } => "forum.error",
            ForumError::Transport(_) => "forum.unreachable",
            ForumError::Decode(_) => "forum.decode",
        };
        let mut text = error.to_string();
        if let Ok(hosted) = &self.forum
            && !hosted.key.is_empty()
        {
            text = text.replace(&hosted.key, "<redacted>");
        }
        failed(operation, code, &text)
    }
}

pub(crate) fn failed(operation: &str, code: &str, message: &str) -> ResourceError {
    ResourceError::operation_failed(operation, message, json!({"code": code}))
}
