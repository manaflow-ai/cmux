//! The provider catalog and batch transcription wires for voice BYO.
//!
//! This module deliberately stops at request and response data. The daemon owns
//! network I/O and keychain reads in the next slice, while Swift owns the
//! microphone. Keeping endpoint resolution and wire parsing here gives every
//! surface the same provider names, safety rules, and error vocabulary.

use std::sync::OnceLock;

use serde::{Deserialize, Serialize};
use url::{Host, Url};

#[path = "providers_wire.rs"]
mod wire;

pub use wire::{
    DiscoveryStatus, ProviderStatus, TranscriptionError, TranscriptionRequest,
    TranscriptionResponse, build_request, classify_discovery_status, classify_status,
    keychain_account, parse_response,
};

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

const ON_DEVICE: ProviderDescriptor = ProviderDescriptor {
    id: ProviderId::OnDevice,
    label: "On This Mac",
    kind: ProviderKind::Local,
    wire: Wire::BuiltIn,
    key: KeyRequirement::None,
    default_url: None,
    default_model: None,
    capabilities: Capabilities::NONE,
};

const OPEN_AI: ProviderDescriptor = ProviderDescriptor {
    id: ProviderId::OpenAi,
    label: "OpenAI",
    kind: ProviderKind::Cloud,
    wire: Wire::OpenAiStyleTranscriptions,
    key: KeyRequirement::Required,
    default_url: Some("https://api.openai.com/v1"),
    default_model: Some("gpt-4o-mini-transcribe"),
    capabilities: Capabilities::BATCH,
};

const GROQ: ProviderDescriptor = ProviderDescriptor {
    id: ProviderId::Groq,
    label: "Groq",
    kind: ProviderKind::Cloud,
    wire: Wire::OpenAiStyleTranscriptions,
    key: KeyRequirement::Required,
    default_url: Some("https://api.groq.com/openai/v1"),
    default_model: Some("whisper-large-v3-turbo"),
    capabilities: Capabilities::BATCH,
};

const LOCAL_SERVER: ProviderDescriptor = ProviderDescriptor {
    id: ProviderId::LocalServer,
    label: "Local server",
    kind: ProviderKind::Local,
    wire: Wire::OpenAiStyleTranscriptions,
    key: KeyRequirement::Optional,
    default_url: Some("http://127.0.0.1:8000/v1"),
    default_model: None,
    capabilities: Capabilities::BATCH,
};

const WHISPER_CPP: ProviderDescriptor = ProviderDescriptor {
    id: ProviderId::WhisperCpp,
    label: "whisper.cpp",
    kind: ProviderKind::Local,
    wire: Wire::WhisperCpp,
    key: KeyRequirement::None,
    default_url: Some("http://127.0.0.1:8080"),
    default_model: None,
    capabilities: Capabilities::BATCH,
};

const CUSTOM: ProviderDescriptor = ProviderDescriptor {
    id: ProviderId::Custom,
    label: "Custom server",
    kind: ProviderKind::Cloud,
    wire: Wire::OpenAiStyleTranscriptions,
    key: KeyRequirement::Optional,
    default_url: None,
    default_model: None,
    capabilities: Capabilities::BATCH,
};

const CATALOG: [ProviderDescriptor; 6] =
    [ON_DEVICE, OPEN_AI, GROQ, LOCAL_SERVER, WHISPER_CPP, CUSTOM];

/// All providers exposed by slice 1. The order is the settings order.
pub const fn catalog() -> &'static [ProviderDescriptor] {
    &CATALOG
}

const fn descriptor(id: ProviderId) -> &'static ProviderDescriptor {
    match id {
        ProviderId::OnDevice => &ON_DEVICE,
        ProviderId::OpenAi => &OPEN_AI,
        ProviderId::Groq => &GROQ,
        ProviderId::LocalServer => &LOCAL_SERVER,
        ProviderId::WhisperCpp => &WHISPER_CPP,
        ProviderId::Custom => &CUSTOM,
    }
}

static DEFAULT_OPENAI_URL: OnceLock<Option<Url>> = OnceLock::new();
static DEFAULT_GROQ_URL: OnceLock<Option<Url>> = OnceLock::new();
static DEFAULT_LOCAL_SERVER_URL: OnceLock<Option<Url>> = OnceLock::new();
static DEFAULT_WHISPER_CPP_URL: OnceLock<Option<Url>> = OnceLock::new();

fn cached_default_url(id: ProviderId) -> Option<&'static Url> {
    let (slot, raw) = match id {
        ProviderId::OpenAi => (&DEFAULT_OPENAI_URL, "https://api.openai.com/v1"),
        ProviderId::Groq => (&DEFAULT_GROQ_URL, "https://api.groq.com/openai/v1"),
        ProviderId::LocalServer => (&DEFAULT_LOCAL_SERVER_URL, "http://127.0.0.1:8000/v1"),
        ProviderId::WhisperCpp => (&DEFAULT_WHISPER_CPP_URL, "http://127.0.0.1:8080"),
        ProviderId::OnDevice | ProviderId::Custom => return None,
    };
    slot.get_or_init(|| Url::parse(raw).ok()).as_ref()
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
        let provider = *descriptor(self.id);
        if provider.wire == Wire::BuiltIn {
            return Ok(ResolvedProvider { descriptor: provider, endpoint: None, model: None });
        }

        let endpoint = if let Some(raw_url) = self.url_override.as_deref() {
            let parsed = Url::parse(raw_url).map_err(|_| ResolveError::InvalidUrl)?;
            validate_endpoint(&parsed, self.has_key)?;
            parsed
        } else if let Some(default_url) = cached_default_url(self.id) {
            if provider.key == KeyRequirement::Required && !self.has_key {
                return Err(ResolveError::MissingKey);
            }
            let model_str = self.model_override.as_deref().or(provider.default_model);
            if matches!(provider.wire, Wire::OpenAiStyleTranscriptions)
                && model_str.is_some_and(str::is_empty)
            {
                return Err(ResolveError::EmptyModel);
            }
            let model =
                self.model_override.clone().or_else(|| provider.default_model.map(str::to_owned));
            return Ok(ResolvedProvider {
                descriptor: provider,
                endpoint: Some(default_url.clone()),
                model,
            });
        } else {
            return Err(ResolveError::MissingUrl);
        };

        if provider.key == KeyRequirement::Required && !self.has_key {
            return Err(ResolveError::MissingKey);
        }
        let model_str = self.model_override.as_deref().or(provider.default_model);
        if matches!(provider.wire, Wire::OpenAiStyleTranscriptions)
            && model_str.is_some_and(str::is_empty)
        {
            return Err(ResolveError::EmptyModel);
        }
        let model =
            self.model_override.clone().or_else(|| provider.default_model.map(str::to_owned));
        Ok(ResolvedProvider { descriptor: provider, endpoint: Some(endpoint), model })
    }
}

pub(super) fn validate_endpoint(url: &Url, has_key: bool) -> Result<(), ResolveError> {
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

#[cfg(test)]
#[path = "providers_tests.rs"]
mod tests;
