//! Request building, response parsing, status classification, and keychain
//! account formatting for batch dictation providers.

use serde::{Deserialize, Serialize};
use url::Url;

use super::{KeyRequirement, ProviderId, ResolveError, ResolvedProvider, Wire, validate_endpoint};

const MAX_AUDIO_BYTES: usize = 24 * 1024 * 1024;
const PATH_STACK_CAP: usize = 256;

fn push_u16(out: &mut String, mut n: u16) {
    let mut digits = [0u8; 5];
    let mut len: usize = 0;
    loop {
        let rem = n.wrapping_rem(10);
        n = n.wrapping_div(10);
        if let Ok(d) = u8::try_from(rem)
            && let Some(slot) = digits.get_mut(len)
        {
            *slot = b'0'.saturating_add(d);
            len = len.saturating_add(1);
        }
        if n == 0 {
            break;
        }
    }
    if let Some(used) = digits.get(..len) {
        for &b in used.iter().rev() {
            out.push(char::from(b));
        }
    }
}

/// The generic-password account used by the signed app for this provider and
/// origin. The path is excluded, so changing a URL cannot reuse a key saved
/// for another server.
pub fn keychain_account(provider: ProviderId, endpoint: &Url) -> String {
    let prefix = provider.as_str();
    let scheme = endpoint.scheme();
    if matches!(scheme, "http" | "https" | "ws" | "wss" | "ftp")
        && let Some(host) = endpoint.host_str()
    {
        let port = endpoint.port();
        let extra_port = if port.is_some() { 6 } else { 0 };
        let cap = prefix
            .len()
            .saturating_add(1)
            .saturating_add(scheme.len())
            .saturating_add(3)
            .saturating_add(host.len())
            .saturating_add(extra_port);
        let mut out = String::with_capacity(cap);
        out.push_str(prefix);
        out.push('@');
        out.push_str(scheme);
        out.push_str("://");
        out.push_str(host);
        if let Some(p) = port {
            out.push(':');
            push_u16(&mut out, p);
        }
        return out;
    }
    match endpoint.origin() {
        url::Origin::Opaque(_) => {
            let mut out = String::with_capacity(prefix.len().saturating_add(5));
            out.push_str(prefix);
            out.push_str("@null");
            out
        }
        origin => {
            let serialized = origin.ascii_serialization();
            let mut out = String::with_capacity(
                prefix.len().saturating_add(1).saturating_add(serialized.len()),
            );
            out.push_str(prefix);
            out.push('@');
            out.push_str(&serialized);
            out
        }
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

fn set_joined_path(url: &mut Url, suffix: &str) {
    let base_len = url.path().trim_end_matches('/').len();
    let total = base_len.saturating_add(1).saturating_add(suffix.len());
    if total <= PATH_STACK_CAP {
        let mut buf = [0u8; PATH_STACK_CAP];
        let base_bytes = url.path().trim_end_matches('/').as_bytes();
        if let Some((head, rest)) = buf.split_at_mut_checked(base_bytes.len()) {
            head.copy_from_slice(base_bytes);
            if let Some((slash, tail)) = rest.split_at_mut_checked(1) {
                slash.copy_from_slice(b"/");
                if let Some((end, _)) = tail.split_at_mut_checked(suffix.len()) {
                    end.copy_from_slice(suffix.as_bytes());
                    if let Some(joined) = buf.get(..total)
                        && let Ok(path_str) = std::str::from_utf8(joined)
                    {
                        url.set_path(path_str);
                        return;
                    }
                }
            }
        }
    }
    let base = url.path().trim_end_matches('/');
    let mut owned = String::with_capacity(total);
    owned.push_str(base);
    owned.push('/');
    owned.push_str(suffix);
    url.set_path(&owned);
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
    set_joined_path(&mut url, path);
    Ok(TranscriptionRequest {
        url,
        bearer_token: bearer_token.filter(|token| !token.is_empty()).map(str::to_owned),
        model: resolved.model.clone(),
        file_name: file_name.into(),
        audio: audio.to_vec(),
    })
}

fn trim_json_ws_end(mut bytes: &[u8]) -> &[u8] {
    while let Some((&last, rest)) = bytes.split_last() {
        if matches!(last, b' ' | b'\t' | b'\r' | b'\n') {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

fn fast_parse_text_object(
    body: &[u8],
) -> Option<Result<TranscriptionResponse, TranscriptionError>> {
    // Fast path for the canonical single-field `{"text":"..."}` reply returned
    // by OpenAI, Groq, and whisper.cpp. Any whitespace formatting, extra field,
    // escape sequence, control byte, or non-ASCII byte falls back to serde_json
    // for exact RFC 8259 semantics.
    let trimmed = trim_json_ws_end(body);
    let val_bytes = trimmed.strip_prefix(br#"{"text":""#)?.strip_suffix(br#""}"#)?;
    let mut special = false;
    let mut has_non_space = false;
    for &b in val_bytes {
        special |= !(0x20..0x80).contains(&b) | (b == b'"') | (b == b'\\');
        has_non_space |= b != b' ';
    }
    if special {
        return None;
    }
    if !has_non_space {
        return Some(Err(TranscriptionError::BadResponse));
    }
    let Ok(text) = std::str::from_utf8(val_bytes) else {
        return None;
    };
    Some(Ok(TranscriptionResponse { text: text.to_owned() }))
}

pub fn parse_response(body: &[u8]) -> Result<TranscriptionResponse, TranscriptionError> {
    if let Some(result) = fast_parse_text_object(body) {
        return result;
    }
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
