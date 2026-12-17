//! Calls to the owner's Chief phone number, answered on this Mac
//! (plans/cmux-next/chief-phone-call-DESIGN.md sections 1, 3.3, 3.4 and 4).
//!
//! The backend sends `chief_call` on the signaling socket (to a Mac whose registration listed
//! [`CAPABILITY`]); hostd joins the call room and runs the call ([`call`]): the caller's audio
//! through a VAD to the person's transcription provider ([`stt`]), each settled line into the
//! local Chief conversation ([`chief`]), the reply spoken with macOS `say` ([`tts`]) as paced
//! μ-law frames ([`media`]). One call at a time: a second is declined at once, which the backend
//! sends to voicemail. `chief_voicemail` drains the voicemails left while the Mac was offline
//! ([`voicemail`]). With the person's own OpenAI key and `CMUX_CHIEF_PHONE_ENGINE=realtime`, a
//! call runs on [`realtime`] instead.
//!
//! Configuration (environment, read per call): `CMUX_CHIEF_PHONE=0` turns calls off (the Mac
//! does not list the capability); the transcriber's variables are in [`stt`]; the voice is
//! `CMUX_CHIEF_PHONE_VOICE`; the realtime engine's in [`realtime`].

pub mod call;
pub mod chief;
pub mod media;
pub mod realtime;
pub mod room;
pub mod stt;
pub mod tts;
pub mod vad;
pub mod voicemail;
pub mod wav;

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use cmux_mobile_link::BuildSpace;
use cmux_mobile_link::signaling::{ChiefCall, ChiefPhoneSignal};

pub use cmux_mobile_link::signaling::CHIEF_PHONE_CAPABILITY as CAPABILITY;

/// A boxed, sendable future (the bridge's traits are object safe).
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Whether this Mac takes calls: on unless `CMUX_CHIEF_PHONE=0`.
pub fn enabled() -> bool {
    std::env::var("CMUX_CHIEF_PHONE").as_deref() != Ok("0")
}

/// What `POST /v1/devices` lists for this Mac.
pub fn capabilities() -> Vec<String> {
    if enabled() { vec![CAPABILITY.to_owned()] } else { Vec::new() }
}

/// What a call needs from the host: the Chief's owner and the service's API.
#[derive(Clone)]
pub struct HostContext {
    /// The Chief owner's socket hostd was started with (`None`: Chief is not set up here).
    pub chief_socket: Option<PathBuf>,
    pub base_url: String,
    pub build_space: Option<BuildSpace>,
    pub tokens: Arc<crate::auth::Tokens>,
}

static HOST: OnceLock<Mutex<Option<HostContext>>> = OnceLock::new();
/// A call is on (one at a time, for the whole process).
static ON_A_CALL: AtomicBool = AtomicBool::new(false);
/// A voicemail drain runs.
static DRAINING: AtomicBool = AtomicBool::new(false);

/// The host's context for calls, set on each signaling connection.
pub fn install(context: HostContext) {
    *HOST.get_or_init(Mutex::default).lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
        Some(context);
}

fn host() -> Option<HostContext> {
    HOST.get()?.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
}

/// The call is this process's only one while the guard lives.
struct OnACall;

impl OnACall {
    fn take() -> Option<Self> {
        ON_A_CALL.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_ok().then_some(Self)
    }
}

impl Drop for OnACall {
    fn drop(&mut self) {
        ON_A_CALL.store(false, Ordering::Release);
    }
}

/// The parts of a call, from this host's settings.
fn deps(chief_socket: PathBuf) -> anyhow::Result<call::Deps> {
    Ok(call::Deps {
        stt: Arc::new(stt::HttpTranscriber::new(stt::SttConfig::from_env())?),
        tts: Arc::new(tts::Say::default()),
        chief: Arc::new(chief::DaemonChief::new(chief_socket)),
        limits: call::Limits::default(),
    })
}

/// One frame from the backend.
pub fn handle(signal: ChiefPhoneSignal) {
    if !enabled() {
        return;
    }
    match signal {
        ChiefPhoneSignal::Call(call) => {
            tokio::spawn(answer(call));
        }
        ChiefPhoneSignal::Voicemail { waiting } => {
            tokio::spawn(drain_voicemail(waiting));
        }
    }
}

/// Answers one call (or declines it while another is on).
pub async fn answer(call: ChiefCall) {
    let Some(guard) = OnACall::take() else {
        tracing::info!(target: "chief_phone", call = call.call_id, "on another call: declining, the call goes to voicemail");
        if let Err(error) = room::decline(&call.room_url, &call.ticket).await {
            tracing::warn!(target: "chief_phone", "declining the call room failed: {error:#}");
        }
        return;
    };
    let chief_socket = host().and_then(|host| host.chief_socket);
    let Some(chief_socket) = chief_socket else {
        // Not joining sends the call to voicemail after the backend's wait.
        tracing::warn!(target: "chief_phone", "a call came in, but Chief is not set up on this Mac");
        let _ = room::decline(&call.room_url, &call.ticket).await;
        return;
    };
    tracing::info!(target: "chief_phone", call = call.call_id, from = call.from_masked, "answering a call");
    let joined = match room::join(&call.room_url, &call.ticket).await {
        Ok(joined) => joined,
        Err(error) => {
            tracing::warn!(target: "chief_phone", "could not join the call room: {error:#}");
            return;
        }
    };
    let room::Joined { incoming, out, done } = joined;
    let ended = if let Some(config) = realtime::RealtimeConfig::from_env() {
        realtime::run(incoming, out, Arc::new(chief::DaemonChief::new(chief_socket)), config).await
    } else {
        match deps(chief_socket) {
            Ok(deps) => call::run(incoming, out, deps).await,
            Err(error) => {
                tracing::warn!(target: "chief_phone", "the call bridge is not configured: {error:#}");
                let _ = out.send(media::hangup()).await;
                drop(out);
                call::Ended::RoomClosed
            }
        }
    };
    let _ = tokio::time::timeout(std::time::Duration::from_secs(5), done).await;
    tracing::info!(target: "chief_phone", call = call.call_id, ?ended, "call over");
    drop(guard);
}

/// Delivers the voicemails waiting on the server.
pub async fn drain_voicemail(waiting: u32) {
    if waiting == 0 || DRAINING.swap(true, Ordering::AcqRel) {
        return;
    }
    let result = async {
        let host = host().ok_or_else(|| anyhow::anyhow!("not connected"))?;
        let chief_socket =
            host.chief_socket.ok_or_else(|| anyhow::anyhow!("Chief is not set up on this Mac"))?;
        let token = host.tokens.access_token().await?;
        let api =
            cmux_mobile_link::api::ApiClient::new(&host.base_url, &token).with_build_space(host.build_space);
        let stt: Arc<dyn stt::Transcriber> = Arc::new(stt::HttpTranscriber::new(stt::SttConfig::from_env())?);
        let chief: Arc<dyn chief::Chief> = Arc::new(chief::DaemonChief::new(chief_socket));
        voicemail::drain(&api, &stt, &chief).await
    }
    .await;
    match result {
        Ok(drained) => tracing::info!(target: "chief_phone", waiting, ?drained, "voicemails delivered"),
        Err(error) => tracing::warn!(target: "chief_phone", waiting, "voicemails not delivered: {error:#}"),
    }
    DRAINING.store(false, Ordering::Release);
}
