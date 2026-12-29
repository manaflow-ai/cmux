//! The provider catalog and batch transcription wires for voice BYO.
//!
//! This module deliberately stops at request and response data. The daemon owns
//! network I/O and keychain reads in the next slice, while Swift owns the
//! microphone. Keeping endpoint resolution and wire parsing here gives every
//! surface the same provider names, safety rules, and error vocabulary.

use serde::{Deserialize, Serialize};
use url::{Host, Url};

const MAX_AUDIO_BYTES: usize = 24 * 1024 * 1024;

/// The provider selected in the dictation setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ProviderId {
    OnDevice,
    OpenAi,
    Groq,
    LocalServer,
    WhisperCpp,
    Custom,
}

impl ProviderId {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::OnDevice => "onDevice",
            Self::OpenAi => "openai",
            Self::Groq => "groq",
            Self::LocalServer => "localServer",
            Self::WhisperCpp => "whisperCpp",
            Self::Custom => "custom",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderKind {
    Local,
    Cloud,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wire {
    BuiltIn,
    OpenAiStyleTranscriptions,
    WhisperCpp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyRequirement {
    None,
    Optional,
    Required,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Capabilities {
    pub dictation_batch: bool,
    pub dictation_streaming: bool,
    pub speech: bool,
    pub realtime_voice: bool,
}

impl Capabilities {
    const BATCH: Self = Self {
        dictation_batch: true,
        dictation_streaming: false,
        speech: false,
        realtime_voice: false,
    };

    const NONE: Self = Self {
        dictation_batch: false,
        dictation_streaming: false,
        speech: false,
        realtime_voice: false,
    };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProviderDescriptor {
    pub id: ProviderId,
    pub label: &'static str,
    pub kind: ProviderKind,
    pub wire: Wire,
    pub key: KeyRequirement,
    pub default_url: Option<&'static str>,
    pub default_model: Option<&'static str>,
    pub capabilities: Capabilities,
}

const CATALOG: [ProviderDescriptor; 6] = [
    ProviderDescriptor {
        id: ProviderId::OnDevice,
        label: "On This Mac",
        kind: ProviderKind::Local,
        wire: Wire::BuiltIn,
        key: KeyRequirement::None,
        default_url: None,
        default_model: None,
        capabilities: Capabilities::NONE,
    },
    ProviderDescriptor {
        id: ProviderId::OpenAi,
        label: "OpenAI",
        kind: ProviderKind::Cloud,
        wire: Wire::OpenAiStyleTranscriptions,
        key: KeyRequirement::Required,
        default_url: Some("https://api.openai.com/v1"),
        default_model: Some("gpt-4o-mini-transcribe"),
        capabilities: Capabilities::BATCH,
    },
    ProviderDescriptor {
        id: ProviderId::Groq,
        label: "Groq",
        kind: ProviderKind::Cloud,
        wire: Wire::OpenAiStyleTranscriptions,
        key: KeyRequirement::Required,
        default_url: Some("https://api.groq.com/openai/v1"),
        default_model: Some("whisper-large-v3-turbo"),
        capabilities: Capabilities::BATCH,
    },
    ProviderDescriptor {
        id: ProviderId::LocalServer,
        label: "Local server",
        kind: ProviderKind::Local,
        wire: Wire::OpenAiStyleTranscriptions,
        key: KeyRequirement::Optional,
        default_url: Some("http://127.0.0.1:8000/v1"),
        default_model: None,
        capabilities: Capabilities::BATCH,
    },
    ProviderDescriptor {
        id: ProviderId::WhisperCpp,
        label: "whisper.cpp",
        kind: ProviderKind::Local,
        wire: Wire::WhisperCpp,
        key: KeyRequirement::None,
        default_url: Some("http://127.0.0.1:8080"),
        default_model: None,
        capabilities: Capabilities::BATCH,
    },
    ProviderDescriptor {
        id: ProviderId::Custom,
        label: "Custom server",
        kind: ProviderKind::Cloud,
        wire: Wire::OpenAiStyleTranscriptions,
        key: KeyRequirement::Optional,
        default_url: None,
        default_model: None,
        capabilities: Capabilities::BATCH,
    },
];

/// All providers exposed by slice 1. The order is the settings order.
pub const fn catalog() -> &'static [ProviderDescriptor] {
    &CATALOG
}

const fn descriptor(id: ProviderId) -> ProviderDescriptor {
    let [on_device, openai, groq, local_server, whisper_cpp, custom] = CATALOG;
    match id {
        ProviderId::OnDevice => on_device,
        ProviderId::OpenAi => openai,
        ProviderId::Groq => groq,
        ProviderId::LocalServer => local_server,
        ProviderId::WhisperCpp => whisper_cpp,
        ProviderId::Custom => custom,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderConfig {
    pub id: ProviderId,
    pub url_override: Option<String>,
    pub model_override: Option<String>,
    pub has_key: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedProvider {
    pub descriptor: ProviderDescriptor,
    pub endpoint: Option<Url>,
    pub model: Option<String>,
}

/// The generic-password account used by the signed app for this provider and
/// origin. The path is excluded, so changing a URL cannot reuse a key saved
/// for another server.
pub fn keychain_account(provider: ProviderId, endpoint: &Url) -> String {
    use std::fmt::Write as _;
    let name = provider.as_str();
    match endpoint.origin() {
        url::Origin::Tuple(scheme, host, port) => {
            let default_port = match scheme.as_str() {
                "http" | "ws" => Some(80),
                "https" | "wss" => Some(443),
                "ftp" => Some(21),
                _ => None,
            };
            let include_port = default_port != Some(port);
            let mut out = String::with_capacity(
                name.len()
                    .saturating_add(1)
                    .saturating_add(scheme.len())
                    .saturating_add(3)
                    .saturating_add(48),
            );
            out.push_str(name);
            out.push('@');
            out.push_str(&scheme);
            out.push_str("://");
            let _ = write!(out, "{host}");
            if include_port {
                out.push(':');
                let _ = write!(out, "{port}");
            }
            out
        }
        url::Origin::Opaque(_) => {
            let mut out = String::with_capacity(name.len().saturating_add(5));
            out.push_str(name);
            out.push_str("@null");
            out
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ResolveError {
    #[error("the custom provider needs a server URL")]
    MissingUrl,
    #[error("the provider URL is invalid")]
    InvalidUrl,
    #[error("plain HTTP is allowed only for loopback servers")]
    InsecureRemoteUrl,
    #[error("the provider needs an API key")]
    MissingKey,
    #[error("the provider model cannot be empty")]
    EmptyModel,
}

impl ProviderConfig {
    pub fn resolve(&self) -> Result<ResolvedProvider, ResolveError> {
        let provider = descriptor(self.id);
        if provider.wire == Wire::BuiltIn {
            return Ok(ResolvedProvider { descriptor: provider, endpoint: None, model: None });
        }

        let raw_url = self
            .url_override
            .as_deref()
            .or(provider.default_url)
            .ok_or(ResolveError::MissingUrl)?;
        let endpoint = Url::parse(raw_url).map_err(|_| ResolveError::InvalidUrl)?;
        validate_endpoint(&endpoint, self.has_key)?;

        if provider.key == KeyRequirement::Required && !self.has_key {
            return Err(ResolveError::MissingKey);
        }
        let model =
            self.model_override.clone().or_else(|| provider.default_model.map(str::to_owned));
        if matches!(provider.wire, Wire::OpenAiStyleTranscriptions)
            && model.as_deref().is_some_and(str::is_empty)
        {
            return Err(ResolveError::EmptyModel);
        }
        Ok(ResolvedProvider { descriptor: provider, endpoint: Some(endpoint), model })
    }
}

fn validate_endpoint(url: &Url, has_key: bool) -> Result<(), ResolveError> {
    if !url.username().is_empty() || url.password().is_some() {
        return Err(ResolveError::InvalidUrl);
    }
    match url.scheme() {
        "https" => Ok(()),
        "http" if is_loopback(url) => Ok(()),
        "http" if !has_key && is_private_network(url) => Ok(()),
        "http" => Err(ResolveError::InsecureRemoteUrl),
        _ => Err(ResolveError::InvalidUrl),
    }
}

fn is_loopback(url: &Url) -> bool {
    match url.host() {
        Some(Host::Domain(host)) => host.eq_ignore_ascii_case("localhost"),
        Some(Host::Ipv4(address)) => address.is_loopback(),
        Some(Host::Ipv6(address)) => address.is_loopback(),
        None => false,
    }
}

fn is_private_network(url: &Url) -> bool {
    match url.host() {
        Some(Host::Ipv4(address)) => {
            let [first, second, ..] = address.octets();
            address.is_loopback()
                || first == 10
                || (first == 172 && (16..=31).contains(&second))
                || (first == 192 && second == 168)
        }
        Some(Host::Ipv6(address)) => {
            let [first, ..] = address.segments();
            address.is_loopback() || first & 0xfe00 == 0xfc00
        }
        Some(Host::Domain(_)) | None => false,
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct TranscriptionRequest {
    pub url: Url,
    pub bearer_token: Option<String>,
    pub model: Option<String>,
    pub file_name: String,
    pub audio: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TranscriptionResponse {
    pub text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderStatus {
    Unauthorized,
    BadEndpoint,
    Rejected,
    TooLarge,
    RateLimited,
    ProviderError,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscoveryStatus {
    Unsupported,
    Provider(ProviderStatus),
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum TranscriptionError {
    #[error(transparent)]
    InvalidProvider(#[from] ResolveError),
    #[error("recording is empty")]
    EmptyAudio,
    #[error("recording is larger than 24 MiB")]
    TooLarge,
    #[error("provider returned HTTP {0:?}")]
    Provider(ProviderStatus),
    #[error("provider response did not contain transcription text")]
    BadResponse,
    #[error("response JSON was invalid")]
    InvalidJson,
}

pub fn build_request(
    resolved: &ResolvedProvider,
    bearer_token: Option<&str>,
    file_name: impl Into<String>,
    audio: &[u8],
) -> Result<TranscriptionRequest, TranscriptionError> {
    if audio.is_empty() {
        return Err(TranscriptionError::EmptyAudio);
    }
    if audio.len() > MAX_AUDIO_BYTES {
        return Err(TranscriptionError::TooLarge);
    }
    let Some(endpoint) = resolved.endpoint.as_ref() else {
        return Err(TranscriptionError::BadResponse);
    };
    let has_key = bearer_token.is_some_and(|token| !token.is_empty());
    validate_endpoint(endpoint, has_key)?;
    if resolved.descriptor.key == KeyRequirement::Required && !has_key {
        return Err(ResolveError::MissingKey.into());
    }
    let path = match resolved.descriptor.wire {
        Wire::OpenAiStyleTranscriptions => "audio/transcriptions",
        Wire::WhisperCpp => "inference",
        Wire::BuiltIn => return Err(TranscriptionError::BadResponse),
    };
    let mut url = endpoint.clone();
    let base = url.path().trim_end_matches('/');
    let mut joined = String::with_capacity(base.len().saturating_add(1).saturating_add(path.len()));
    joined.push_str(base);
    joined.push('/');
    joined.push_str(path);
    url.set_path(&joined);
    Ok(TranscriptionRequest {
        url,
        bearer_token: bearer_token.filter(|token| !token.is_empty()).map(str::to_owned),
        model: resolved.model.clone(),
        file_name: file_name.into(),
        audio: audio.to_vec(),
    })
}

pub fn parse_response(body: &[u8]) -> Result<TranscriptionResponse, TranscriptionError> {
    let response: TranscriptionResponse =
        serde_json::from_slice(body).map_err(|_| TranscriptionError::InvalidJson)?;
    if response.text.trim().is_empty() {
        return Err(TranscriptionError::BadResponse);
    }
    Ok(response)
}

pub fn classify_status(status: u16) -> Result<(), TranscriptionError> {
    let failure = match status {
        200..=299 => return Ok(()),
        401 | 403 => ProviderStatus::Unauthorized,
        404 | 405 => ProviderStatus::BadEndpoint,
        413 => ProviderStatus::TooLarge,
        422 | 400 => ProviderStatus::Rejected,
        429 => ProviderStatus::RateLimited,
        500..=599 => ProviderStatus::ProviderError,
        _ => ProviderStatus::ProviderError,
    };
    Err(TranscriptionError::Provider(failure))
}

pub fn classify_discovery_status(status: u16) -> Result<(), DiscoveryStatus> {
    let failure = match status {
        200..=299 => return Ok(()),
        404 | 405 => return Err(DiscoveryStatus::Unsupported),
        401 | 403 => ProviderStatus::Unauthorized,
        413 => ProviderStatus::TooLarge,
        422 | 400 => ProviderStatus::Rejected,
        429 => ProviderStatus::RateLimited,
        500..=599 => ProviderStatus::ProviderError,
        _ => ProviderStatus::ProviderError,
    };
    Err(DiscoveryStatus::Provider(failure))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_matches_slice_one() {
        assert_eq!(catalog().len(), 6);
        assert_eq!(catalog()[1].default_url, Some("https://api.openai.com/v1"));
        assert_eq!(catalog()[4].wire, Wire::WhisperCpp);
    }

    #[test]
    fn resolves_default_hosted_provider() {
        let resolved = ProviderConfig {
            id: ProviderId::OpenAi,
            url_override: None,
            model_override: None,
            has_key: true,
        }
        .resolve()
        .expect("default OpenAI endpoint resolves");
        assert_eq!(resolved.endpoint.as_ref().map(Url::as_str), Some("https://api.openai.com/v1"));
        assert_eq!(resolved.model.as_deref(), Some("gpt-4o-mini-transcribe"));
    }

    #[test]
    fn refuses_key_on_remote_http() {
        let result = ProviderConfig {
            id: ProviderId::Custom,
            url_override: Some("http://voice.example.test/v1".into()),
            model_override: None,
            has_key: true,
        }
        .resolve();
        assert_eq!(result, Err(ResolveError::InsecureRemoteUrl));
    }

    #[test]
    fn allows_keyless_private_http() {
        let resolved = ProviderConfig {
            id: ProviderId::Custom,
            url_override: Some("http://192.168.1.9:8000/v1".into()),
            model_override: None,
            has_key: false,
        }
        .resolve()
        .expect("keyless private server is allowed");
        assert_eq!(resolved.endpoint.as_ref().map(Url::as_str), Some("http://192.168.1.9:8000/v1"));
        assert!(build_request(&resolved, None, "clip.wav", b"RIFF").is_ok());
        assert_eq!(
            build_request(&resolved, Some("secret"), "clip.wav", b"RIFF").err(),
            Some(TranscriptionError::InvalidProvider(ResolveError::InsecureRemoteUrl))
        );
    }

    #[test]
    fn refuses_keyless_remote_http() {
        let result = ProviderConfig {
            id: ProviderId::Custom,
            url_override: Some("http://voice.example.test/v1".into()),
            model_override: None,
            has_key: false,
        }
        .resolve();
        assert_eq!(result, Err(ResolveError::InsecureRemoteUrl));
    }

    #[test]
    fn refuses_keyless_link_local_http() {
        for url in ["http://169.254.1.1/v1", "http://[fe80::1]/v1"] {
            let result = ProviderConfig {
                id: ProviderId::Custom,
                url_override: Some(url.into()),
                model_override: None,
                has_key: false,
            }
            .resolve();
            assert_eq!(result, Err(ResolveError::InsecureRemoteUrl), "{url}");
        }
    }

    #[test]
    fn builds_openai_style_request_and_parses_text() {
        let resolved = ProviderConfig {
            id: ProviderId::OpenAi,
            url_override: None,
            model_override: None,
            has_key: true,
        }
        .resolve()
        .expect("provider resolves");
        assert_eq!(
            build_request(&resolved, None, "clip.wav", b"RIFF").err(),
            Some(TranscriptionError::InvalidProvider(ResolveError::MissingKey))
        );
        let request =
            build_request(&resolved, Some("secret"), "clip.wav", b"RIFF").expect("request builds");
        assert_eq!(request.url.as_str(), "https://api.openai.com/v1/audio/transcriptions");
        assert_eq!(request.model.as_deref(), Some("gpt-4o-mini-transcribe"));
        assert_eq!(parse_response(br#"{"text":"hello"}"#).expect("response parses").text, "hello");
        assert_eq!(parse_response(br#"{"text":"   "}"#), Err(TranscriptionError::BadResponse));
        assert_eq!(
            resolved
                .endpoint
                .as_ref()
                .map(|endpoint| keychain_account(ProviderId::OpenAi, endpoint)),
            Some("openai@https://api.openai.com".to_owned())
        );
    }

    #[test]
    fn maps_provider_failures_to_closed_set() {
        assert_eq!(
            classify_status(401),
            Err(TranscriptionError::Provider(ProviderStatus::Unauthorized))
        );
        assert_eq!(
            classify_status(429),
            Err(TranscriptionError::Provider(ProviderStatus::RateLimited))
        );
        assert_eq!(
            classify_status(503),
            Err(TranscriptionError::Provider(ProviderStatus::ProviderError))
        );
    }

    #[test]
    fn discovery_404_and_405_are_optional_unsupported() {
        assert_eq!(classify_discovery_status(404), Err(DiscoveryStatus::Unsupported));
        assert_eq!(classify_discovery_status(405), Err(DiscoveryStatus::Unsupported));
    }

    #[test]
    fn discovery_success_accepts_successful_responses() {
        assert_eq!(classify_discovery_status(200), Ok(()));
        assert_eq!(classify_discovery_status(204), Ok(()));
    }

    #[test]
    fn discovery_failures_preserve_provider_categories() {
        assert_eq!(
            classify_discovery_status(401),
            Err(DiscoveryStatus::Provider(ProviderStatus::Unauthorized))
        );
        assert_eq!(
            classify_discovery_status(429),
            Err(DiscoveryStatus::Provider(ProviderStatus::RateLimited))
        );
        assert_eq!(
            classify_discovery_status(503),
            Err(DiscoveryStatus::Provider(ProviderStatus::ProviderError))
        );
    }

    #[test]
    fn transcription_404_and_405_remain_bad_endpoint() {
        assert_eq!(
            classify_status(404),
            Err(TranscriptionError::Provider(ProviderStatus::BadEndpoint))
        );
        assert_eq!(
            classify_status(405),
            Err(TranscriptionError::Provider(ProviderStatus::BadEndpoint))
        );
    }

    #[test]
    fn keychain_account_matches_origin_ascii_serialization_across_schemes_ports_and_hosts() {
        for raw in [
            "https://api.openai.com/v1",
            "https://api.openai.com:443/v1",
            "https://api.openai.com:8443/v1",
            "http://127.0.0.1:8000/v1",
            "http://127.0.0.1:80/v1",
            "http://[::1]:8080/inference",
            "data:text/plain,opaque",
        ] {
            let url = Url::parse(raw).expect("valid test url");
            let expected = format!("openai@{}", url.origin().ascii_serialization());
            assert_eq!(keychain_account(ProviderId::OpenAi, &url), expected, "{raw}");
        }
    }
}
