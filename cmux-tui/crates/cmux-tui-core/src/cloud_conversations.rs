//! Stubbed cloud conversations module (Cloud VM crates removed).

use std::fmt;
use std::fs::File;
use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeroize::Zeroizing;

pub const CLOUD_CONVERSATIONS_CAPABILITY: &str = "cloud-conversations-v1";
pub const CLOUD_ATTACHMENTS_CAPABILITY: &str = "cloud-attachments-v1";
pub const CLOUD_SELFHOST_CAPABILITY: &str = "cloud-selfhost-v1";
pub const CLOUD_HOST_REPLICA_CAPABILITY: &str = "cloud-host-replica-v1";
pub const INBOX_ALL_BUDGET: Duration = Duration::from_secs(10);

pub mod platform {
    pub const DEVELOPMENT: &str = "https://cmux-platform-development.debussy.workers.dev";
    pub const STAGING: &str = "https://cmux-platform-staging.debussy.workers.dev";
    pub const PRODUCTION: &str = "https://cmux-platform-production.debussy.workers.dev";
    pub const DEVELOPMENT_SHARE: &str = "https://share-dev.cmux.dev";
    pub const STAGING_SHARE: &str = "https://share-staging.cmux.dev";
    pub const PRODUCTION_SHARE: &str = "https://share.cmux.dev";

    pub fn share_deployment(origin: &str) -> Option<&'static str> {
        match origin {
            DEVELOPMENT | DEVELOPMENT_SHARE => Some(DEVELOPMENT),
            STAGING | STAGING_SHARE => Some(STAGING),
            PRODUCTION | PRODUCTION_SHARE => Some(PRODUCTION),
            _ => None,
        }
    }

    pub fn share_owner_api(room: &str) -> Option<&'static str> {
        match share_deployment(room)? {
            DEVELOPMENT => Some("https://cmux-api-development.debussy.workers.dev"),
            STAGING => Some("https://cloud-api-staging.cmux.dev"),
            _ => Some("https://cloud-api.cmux.dev"),
        }
    }

    pub fn share_host(origin: &str) -> Option<&'static str> {
        match share_deployment(origin)? {
            DEVELOPMENT => Some(DEVELOPMENT_SHARE),
            STAGING => Some(STAGING_SHARE),
            _ => Some(PRODUCTION_SHARE),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CloudError {
    Rejected { code: String, message: String, retryable: bool },
    SignedOut,
    SessionExpired,
    Unauthenticated,
    Unavailable(String),
    BadRequest(String),
}

impl CloudError {
    pub const REJECTED: &'static str = "cloud_conversation_rejected";

    pub fn error_code(&self) -> Option<&'static str> {
        match self {
            Self::Rejected { .. } => Some(Self::REJECTED),
            Self::SignedOut => Some("cloud_signed_out"),
            Self::SessionExpired => Some("cloud_session_expired"),
            Self::Unauthenticated => Some("cloud_unauthenticated"),
            Self::Unavailable(_) => Some("cloud_unavailable"),
            Self::BadRequest(_) => None,
        }
    }

    pub fn reason(&self) -> Option<String> {
        match self {
            Self::Rejected { code, .. } => Some(code.clone()),
            Self::SignedOut => Some("missing".into()),
            Self::SessionExpired => Some("expired".into()),
            Self::Unauthenticated => Some("unauthenticated".into()),
            Self::Unavailable(_) => Some("unavailable".into()),
            Self::BadRequest(_) => None,
        }
    }

    pub fn retryable(&self) -> Option<bool> {
        match self {
            Self::Rejected { retryable, .. } => Some(*retryable),
            Self::SignedOut => Some(false),
            Self::SessionExpired | Self::Unauthenticated | Self::Unavailable(_) => Some(true),
            Self::BadRequest(_) => None,
        }
    }
}

impl fmt::Display for CloudError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Rejected { code, message, .. } => write!(f, "cloud rejected ({code}): {message}"),
            Self::SignedOut => f.write_str("cloud signed out"),
            Self::SessionExpired => f.write_str("cloud session expired"),
            Self::Unauthenticated => f.write_str("cloud unauthenticated"),
            Self::Unavailable(msg) => write!(f, "cloud unavailable: {msg}"),
            Self::BadRequest(msg) => write!(f, "bad request: {msg}"),
        }
    }
}

impl std::error::Error for CloudError {}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Target {
    Inbox,
    Conversation(String),
    Mux(String),
    AppKv,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppKvRow {
    #[serde(default)]
    pub row_key: String,
    pub app: String,
    pub key: String,
    pub value: Option<Value>,
    pub revision: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum AppKvWrite {
    Upsert(AppKvRow),
    Delete { row_key: String, revision: Option<u64> },
}

pub fn appkv_list_page(value: &Value) -> Result<(Vec<AppKvRow>, Option<u64>, u64), CloudError> {
    let rows: Vec<AppKvRow> =
        serde_json::from_value(value.get("rows").cloned().unwrap_or(Value::Array(Vec::new())))
            .map_err(|error| CloudError::BadRequest(error.to_string()))?;
    let next_cursor = value.get("next_cursor").and_then(Value::as_u64);
    let revision = value.get("revision").and_then(Value::as_u64).unwrap_or(0);
    Ok((rows, next_cursor, revision))
}

#[derive(Debug, Clone, PartialEq)]
pub enum CloudEvent {
    SubscriptionState {
        target: Target,
        state: String,
        account: Option<String>,
        reason: Option<String>,
    },
    AppKvReset {
        rows: Option<Vec<AppKvRow>>,
        revision: u64,
        complete: bool,
        account: Option<String>,
    },
    AppKvChanged {
        writes: Vec<AppKvWrite>,
        account: Option<String>,
    },
    RunChanged {
        conversation: String,
        run: Value,
        account: Option<String>,
    },
    Live {
        conversation: String,
        frame: Value,
        account: Option<String>,
    },
    Typing {
        conversation: String,
        typing: Value,
        account: Option<String>,
    },
    Presence {
        conversation: String,
        presence: Value,
        account: Option<String>,
    },
    HostReplicaNeeded {
        reason: String,
    },
    Other(Value),
}

impl CloudEvent {
    pub fn wire_name(&self) -> &'static str {
        match self {
            Self::SubscriptionState { .. } => "cloud-subscription-state",
            Self::AppKvReset { .. } => "cloud-appkv-reset",
            Self::AppKvChanged { .. } => "cloud-appkv-changed",
            Self::RunChanged { .. } => "cloud-conversation-run-changed",
            Self::Live { .. } => "cloud-conversation-live",
            Self::Typing { .. } => "cloud-conversation-typing",
            Self::Presence { .. } => "cloud-conversation-presence",
            Self::HostReplicaNeeded { .. } => "cloud-host-replica-needed",
            Self::Other(_) => "cloud-conversation-event",
        }
    }

    pub fn wire_json(&self) -> Value {
        json!({ "event": self.wire_name() })
    }

    pub fn to_wire(&self) -> Value {
        self.wire_json()
    }

    pub fn account(&self) -> Option<&str> {
        match self {
            Self::SubscriptionState { account, .. }
            | Self::AppKvReset { account, .. }
            | Self::AppKvChanged { account, .. }
            | Self::RunChanged { account, .. }
            | Self::Live { account, .. }
            | Self::Typing { account, .. }
            | Self::Presence { account, .. } => account.as_deref(),
            _ => None,
        }
    }

    pub fn conversation(&self) -> Option<&str> {
        match self {
            Self::RunChanged { conversation, .. }
            | Self::Live { conversation, .. }
            | Self::Typing { conversation, .. }
            | Self::Presence { conversation, .. } => Some(conversation),
            Self::SubscriptionState { target: Target::Conversation(c), .. } => Some(c),
            _ => None,
        }
    }

    pub fn is_session_lease(&self) -> bool {
        false
    }
}

#[derive(Deserialize)]
pub struct SessionParams {
    pub api_base_url: String,
    #[serde(default)]
    pub auth: Option<String>,
    #[serde(default)]
    pub access_token: String,
    #[serde(default)]
    pub expires_at: u64,
    #[serde(default)]
    pub client_version: Option<String>,
}

pub struct OpRequest {
    pub conversation: Option<String>,
    pub idempotency_key: String,
    pub origin: Option<String>,
    pub op: Value,
}

pub struct InboxOpRequest {
    pub conversation: String,
    pub idempotency_key: String,
    pub op: Value,
}

pub enum PutBody {
    Bytes(Vec<u8>),
    File { file: File, len: u64 },
}

pub struct RangeReply {
    pub body: Vec<u8>,
    pub content_type: Option<String>,
    pub total: Option<u64>,
}

pub struct RequestPermit;

pub type EventSink = Arc<dyn Fn(CloudEvent) + Send + Sync>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OwnerWireError {
    SignedOut,
    Expired,
    Unauthenticated,
    Forbidden,
    Unavailable(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WireRecv {
    Text(String),
    Idle,
    Closed { code: Option<u16> },
}

pub type WireInterrupt = Arc<dyn Fn() + Send + Sync>;

pub trait CloudWire: Send {
    fn send(&mut self, text: &str) -> Result<(), String>;
    fn recv(&mut self, timeout: Duration) -> WireRecv;
    fn interrupter(&self) -> Option<WireInterrupt> {
        None
    }
}

pub struct OwnerWire {
    pub wire: Box<dyn CloudWire>,
    pub generation: u64,
}

pub fn wipe_value(value: &mut Value) {
    *value = Value::Null;
}

#[derive(Clone, Default)]
pub struct CloudConversations;

impl CloudConversations {
    fn disabled() -> CloudError {
        CloudError::Unavailable("cloud conversations are not enabled".to_owned())
    }

    pub fn set_sink(&self, _sink: EventSink) {}
    pub fn client_closed(&self, _client: u64) {}
    pub fn app_holds_lease(&self) -> bool {
        false
    }
    pub fn delivers_to(&self, _is_app: bool) -> bool {
        false
    }
    pub fn set_session_by(&self, _params: SessionParams, _app: bool) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn clear_session_by(&self, _app: bool) -> Result<Value, CloudError> {
        Ok(json!({"ok": true}))
    }
    pub fn session_set(&self, _params: SessionParams, _app: bool) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn session_clear(&self) -> Value {
        json!({"ok": true})
    }
    pub fn session_status(&self) -> Value {
        json!({"signed_in": false})
    }
    pub fn lease_account(&self) -> Option<String> {
        None
    }
    pub fn lease_person(&self) -> Option<(String, String)> {
        None
    }
    pub fn lease_selfhost(&self) -> Option<(String, Option<String>)> {
        None
    }
    pub fn lease_bearer(&self) -> Result<Zeroizing<String>, CloudError> {
        Err(CloudError::SignedOut)
    }
    pub fn lease_generation(&self) -> u64 {
        0
    }
    pub fn wait_lease_change(&self, _generation: u64, _timeout: Duration) {}
    pub fn wake_lease_waiters(&self) {}
    pub fn report_unauthenticated(&self, _generation: u64) {}
    pub fn note_unauthenticated(&self, _generation: u64) {}
    pub fn begin_request(&self) -> Result<RequestPermit, CloudError> {
        Err(Self::disabled())
    }
    pub fn check_op(&self, _req: &OpRequest) -> Result<(), CloudError> {
        Err(Self::disabled())
    }
    pub fn check_inbox_op(&self, _req: &InboxOpRequest) -> Result<(), CloudError> {
        Err(Self::disabled())
    }
    pub fn op(&self, _req: &OpRequest) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn inbox_op(&self, _req: &InboxOpRequest) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn inbox_list(
        &self,
        _limit: Option<u32>,
        _include_archived: bool,
        _cursor: Option<&str>,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn inbox_list_all(&self, _archived: bool, _budget: Duration) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn requests_list(&self) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn selfhost_info(&self) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn environment(
        &self,
        _action: &str,
        _params: &Value,
        _platform_origin: &str,
        _access_token: &str,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn vault_env(
        &self,
        _action: &str,
        _params: &Value,
        _platform_origin: &str,
        _access_token: &str,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn snapshot(&self, _conversation: &str, _tail: u32) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn history(
        &self,
        _conversation: &str,
        _before_seq: u64,
        _limit: u32,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn thread(
        &self,
        _conversation: &str,
        _root: &str,
        _after_seq: Option<u64>,
        _limit: Option<u32>,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn chief_runs(
        &self,
        _agent: &str,
        _conversation: &str,
        _before_started_at: Option<u64>,
        _limit: Option<u32>,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn chief_run(
        &self,
        _agent: &str,
        _conversation: &str,
        _run: &str,
        _after_seq: Option<u64>,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn participant_avatar(
        &self,
        _participant_id: &str,
        _conversation: Option<&str>,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn subscribe(&self, _client: u64, _target: Target) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn request_live(&self, _client: u64, _conversation: &str) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn typing(
        &self,
        _client: u64,
        _conversation: &str,
        _on: bool,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn presence(
        &self,
        _client: u64,
        _conversation: &str,
        _viewing: bool,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn unsubscribe(&self, _client: u64, _target: &Target) {}
    pub fn resync(&self, _target: &Target) {}
    pub fn announce_state(&self, _target: &Target) {}
    pub fn mux_target(&self) -> Result<Target, CloudError> {
        Err(Self::disabled())
    }
    pub fn mux_ack(&self, _conversation: &str, _seq: u64) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn appkv_op(
        &self,
        _account: &str,
        _app: &str,
        _key: &str,
        _value: Option<&Value>,
        _idempotency_key: &str,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn appkv_list(&self, _after_revision: u64, _limit: u32) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn attachment_url(
        &self,
        _conversation: &str,
        _hash: &str,
        _variant: Option<&str>,
    ) -> Result<String, CloudError> {
        Err(Self::disabled())
    }
    pub fn attachment_range(
        &self,
        _url: &str,
        _offset: u64,
        _length: u64,
    ) -> Result<RangeReply, CloudError> {
        Err(Self::disabled())
    }
    pub fn attachment_intent(
        &self,
        _conversation: &str,
        _intent: &Value,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn attachment_put(
        &self,
        _url: &str,
        _headers: &[(String, String)],
        _body: PutBody,
        _presigned: bool,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn attachment_multipart(
        &self,
        _conversation: &str,
        _plan: &Value,
        _body: PutBody,
    ) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn attachment_commit(&self, _conversation: &str, _slot: &str) -> Result<Value, CloudError> {
        Err(Self::disabled())
    }
    pub fn open_owner_wire(&self, _path: &str) -> Result<OwnerWire, (OwnerWireError, u64)> {
        Err((OwnerWireError::SignedOut, 0))
    }
}

#[derive(Debug, Clone)]
pub struct HostOpRefusal {
    pub code: String,
    pub message: String,
    pub retryable: bool,
}

pub struct HostReplicaParams {
    pub api_base_url: String,
    pub install_token: String,
    pub expires_at: u64,
    pub client_version: Option<String>,
    pub host_name: String,
    pub seal: Option<Value>,
}

pub trait HostSource: Send + Sync + 'static {
    fn chief_state(&self) -> Option<Value>;
    fn session_state(&self) -> Value;
    fn apply(
        &self,
        op: &str,
        params: &Value,
        idempotency_key: &str,
        user: &str,
    ) -> Result<Value, HostOpRefusal>;
}

#[derive(Clone, Default)]
pub struct HostReplica;

impl HostReplica {
    pub fn set_sink(&self, _sink: EventSink) {}
    pub fn start(&self, _source: Arc<dyn HostSource>) -> Result<(), CloudError> {
        Ok(())
    }
    pub fn set_lease(&self, _params: HostReplicaParams) -> Result<Value, CloudError> {
        Err(CloudError::Unavailable("cloud host replica is not enabled".to_owned()))
    }
    pub fn clear(&self, _purge: bool) -> Value {
        json!({"ok": true})
    }
    pub fn status(&self) -> Value {
        json!({"connected": false})
    }
    pub fn running(&self) -> bool {
        false
    }
    pub fn mark_changed(&self) {}
}
