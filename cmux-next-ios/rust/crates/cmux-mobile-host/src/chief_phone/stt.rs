//! Speech to text for a call: the caller's segment as a WAV, posted to an OpenAI-style
//! transcriptions endpoint through cmux-voice's wire (`cmux_voice::providers`: the endpoint
//! rules, the request path and the answer's parsing are the dictation catalog's own).
//!
//! Which provider: the dictation setting is not stored anywhere hostd can read yet (cmux-voice
//! has the catalog and the wire, no settings store), so a call reads its own variables:
//!
//! - `CMUX_CHIEF_PHONE_STT_PROVIDER`: a cmux-voice provider id (`localServer` by default,
//!   `whisperCpp`, `openai`, `groq`, `custom`);
//! - `CMUX_CHIEF_PHONE_STT_URL`: the base URL (default `http://127.0.0.1:8178/v1`, a local
//!   whisper.cpp server started with `--inference-path /v1/audio/transcriptions`);
//! - `CMUX_CHIEF_PHONE_STT_MODEL`, `CMUX_CHIEF_PHONE_STT_KEY` (never logged).
//!
//! Audio goes up as 16 kHz WAV: whisper.cpp takes only that rate, the hosted ones any.

use std::time::Duration;

use anyhow::{Context, Result, anyhow};
use cmux_voice::providers::{self, ProviderConfig, ProviderId, ResolvedProvider};

use super::BoxFuture;

/// The default endpoint: a local whisper.cpp server (`whisper-server --port 8178
/// --inference-path /v1/audio/transcriptions`).
pub const DEFAULT_URL: &str = "http://127.0.0.1:8178/v1";
/// The rate the transcriber gets.
const UPLOAD_RATE: u32 = 16_000;
/// One segment's transcription may take this long.
const TIMEOUT: Duration = Duration::from_secs(30);

/// Speech to text.
pub trait Transcriber: Send + Sync {
    /// The words in `samples` (mono PCM16 at `rate` Hz); empty when it heard none.
    fn transcribe(&self, samples: Vec<i16>, rate: u32) -> BoxFuture<'_, Result<String>>;
}

/// The settings a call's transcriber resolves.
#[derive(Clone)]
pub struct SttConfig {
    pub provider: ProviderId,
    pub url: Option<String>,
    pub model: Option<String>,
    pub key: Option<String>,
}

impl std::fmt::Debug for SttConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SttConfig")
            .field("provider", &self.provider)
            .field("url", &self.url)
            .field("model", &self.model)
            .field("key", &self.key.as_ref().map(|_| "<set>"))
            .finish()
    }
}

/// A provider id as `CMUX_CHIEF_PHONE_STT_PROVIDER` names it.
pub fn provider_id(name: &str) -> Option<ProviderId> {
    [
        ProviderId::OpenAi,
        ProviderId::Groq,
        ProviderId::LocalServer,
        ProviderId::WhisperCpp,
        ProviderId::Custom,
    ]
    .into_iter()
    .find(|id| id.as_str().eq_ignore_ascii_case(name))
}

impl SttConfig {
    pub fn from_env() -> Self {
        let var = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
        let provider = var("CMUX_CHIEF_PHONE_STT_PROVIDER")
            .and_then(|name| provider_id(&name))
            .unwrap_or(ProviderId::LocalServer);
        let url = var("CMUX_CHIEF_PHONE_STT_URL")
            .or_else(|| (provider == ProviderId::LocalServer).then(|| DEFAULT_URL.to_owned()));
        Self { provider, url, model: var("CMUX_CHIEF_PHONE_STT_MODEL"), key: var("CMUX_CHIEF_PHONE_STT_KEY") }
    }

    pub fn resolve(&self) -> Result<ResolvedProvider> {
        ProviderConfig {
            id: self.provider,
            url_override: self.url.clone(),
            model_override: self.model.clone(),
            has_key: self.key.is_some(),
        }
        .resolve()
        .map_err(|error| anyhow!("chief phone transcription provider: {error}"))
    }
}

/// The transcriber over HTTP.
pub struct HttpTranscriber {
    config: SttConfig,
    resolved: ResolvedProvider,
    http: reqwest::Client,
}

impl HttpTranscriber {
    pub fn new(config: SttConfig) -> Result<Self> {
        let resolved = config.resolve()?;
        if let Some(endpoint) = &resolved.endpoint {
            // A server the person named passes the egress gate (loopback always does).
            cmux_egress::allow_named(endpoint.as_str());
        }
        let http = cmux_mobile_link::egress::http_client_builder("cmux_mobile_host::chief_phone::stt")
            .timeout(TIMEOUT)
            .build()
            .context("transcription HTTP client")?;
        Ok(Self { config, resolved, http })
    }

    async fn post(&self, samples: Vec<i16>, rate: u32) -> Result<String> {
        if samples.is_empty() {
            return Ok(String::new());
        }
        let samples = super::media::resample(&samples, rate, UPLOAD_RATE);
        let wav = super::wav::encode(&samples, UPLOAD_RATE);
        let request =
            providers::build_request(&self.resolved, self.config.key.as_deref(), "speech.wav", &wav)
                .map_err(|error| anyhow!("transcription request: {error}"))?;
        let (content_type, body) = multipart(&request);
        let mut builder =
            self.http.post(request.url.as_str()).header("content-type", content_type).body(body);
        if let Some(token) = &request.bearer_token {
            builder = builder.bearer_auth(token);
        }
        let response = builder.send().await.context("transcription request")?;
        let status = response.status().as_u16();
        let body = response.bytes().await.context("transcription answer")?;
        providers::classify_status(status).map_err(|error| anyhow!("transcription: {error}"))?;
        match providers::parse_response(&body) {
            Ok(answer) => Ok(answer.text.trim().to_owned()),
            // The provider heard nothing it could write down.
            Err(providers::TranscriptionError::BadResponse) => Ok(String::new()),
            Err(error) => Err(anyhow!("transcription: {error}")),
        }
    }
}

impl Transcriber for HttpTranscriber {
    fn transcribe(&self, samples: Vec<i16>, rate: u32) -> BoxFuture<'_, Result<String>> {
        Box::pin(self.post(samples, rate))
    }
}

/// The multipart body of an OpenAI-style transcription: `file`, `model` when set, and
/// `response_format=json`.
pub fn multipart(request: &providers::TranscriptionRequest) -> (String, Vec<u8>) {
    let boundary = format!("cmux-chief-phone-{}", uuid::Uuid::new_v4().simple());
    let mut body = Vec::with_capacity(request.audio.len() + 512);
    let mut field = |name: &str, value: &str| {
        body.extend_from_slice(
            format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n")
                .as_bytes(),
        );
    };
    if let Some(model) = &request.model {
        field("model", model);
    }
    field("response_format", "json");
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{}\"\r\nContent-Type: audio/wav\r\n\r\n",
            request.file_name.replace('"', "")
        )
        .as_bytes(),
    );
    body.extend_from_slice(&request.audio);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    (format!("multipart/form-data; boundary={boundary}"), body)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_default_is_a_local_server_and_providers_resolve_through_cmux_voice() {
        let local = SttConfig {
            provider: ProviderId::LocalServer,
            url: Some(DEFAULT_URL.into()),
            model: None,
            key: None,
        };
        let resolved = local.resolve().unwrap();
        assert_eq!(resolved.endpoint.unwrap().as_str(), "http://127.0.0.1:8178/v1");
        // A hosted provider needs the person's key; plain HTTP to a remote host never passes.
        let openai = SttConfig { provider: ProviderId::OpenAi, url: None, model: None, key: None };
        assert!(openai.resolve().is_err());
        let remote = SttConfig {
            provider: ProviderId::Custom,
            url: Some("http://voice.example.com/v1".into()),
            model: None,
            key: Some("k".into()),
        };
        assert!(remote.resolve().is_err());
        assert_eq!(provider_id("whispercpp"), Some(ProviderId::WhisperCpp));
        assert_eq!(provider_id("onDevice"), None);
        assert!(!format!("{remote:?}").contains("\"k\""));
    }

    #[test]
    fn the_multipart_body_carries_the_wav_and_the_model() {
        let resolved = SttConfig {
            provider: ProviderId::LocalServer,
            url: Some(DEFAULT_URL.into()),
            model: Some("base.en".into()),
            key: None,
        }
        .resolve()
        .unwrap();
        let request = providers::build_request(&resolved, None, "speech.wav", b"RIFFdata").unwrap();
        assert_eq!(request.url.as_str(), "http://127.0.0.1:8178/v1/audio/transcriptions");
        let (content_type, body) = multipart(&request);
        let boundary = content_type.strip_prefix("multipart/form-data; boundary=").unwrap();
        let text = String::from_utf8_lossy(&body);
        assert!(text.contains("name=\"model\"\r\n\r\nbase.en\r\n"));
        assert!(text.contains("filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFFdata\r\n"));
        assert!(text.ends_with(&format!("--{boundary}--\r\n")));
    }
}
