//! Shared server/Chief enrollment wire contract. No transport or filesystem.

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as B64;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::PairingCode;
use cmux_json::JsonSet as _;

pub const MAX_WAIT_MS: u64 = 10 * 60 * 1000;
pub const MAX_CLOCK_SKEW_MS: u64 = 5 * 60 * 1000;
pub const MAX_FRAME_BYTES: usize = 16 * 1024;

/// RFC 7638: only these four public members, in lexical order.
pub fn jwk_thumbprint(jwk: &Value) -> Result<String, String> {
    let coordinate = |key: &str| {
        let text = jwk.get(key).and_then(Value::as_str).ok_or("pairing.invalid_public_key")?;
        if text.len() != 43 {
            return Err("pairing.invalid_public_key");
        }
        let mut raw = [0u8; 33];
        let decoded = B64.decode_slice(text, &mut raw).map_err(|_| "pairing.invalid_public_key")?;
        if decoded != 32 {
            return Err("pairing.invalid_public_key");
        }
        let mut canonical = [0u8; 43];
        let encoded = B64
            .encode_slice(raw.get(..32).unwrap_or_default(), &mut canonical)
            .map_err(|_| "pairing.invalid_public_key")?;
        if encoded != 43 || canonical.as_slice() != text.as_bytes() {
            return Err("pairing.invalid_public_key");
        }
        Ok(text)
    };
    if jwk.get("kty").and_then(Value::as_str) != Some("EC")
        || jwk.get("crv").and_then(Value::as_str) != Some("P-256")
    {
        return Err("pairing.invalid_public_key".into());
    }
    let (x, y) = (coordinate("x")?, coordinate("y")?);
    // Exact canonical length: 31 + 43 + 7 + 43 + 2 = 126 bytes.
    let mut canonical = [0u8; 126];
    let parts: [&[u8]; 5] = [
        br#"{"crv":"P-256","kty":"EC","x":""#,
        x.as_bytes(),
        br#"","y":""#,
        y.as_bytes(),
        br#""}"#,
    ];
    let mut offset = 0usize;
    for part in parts {
        let end = offset.saturating_add(part.len());
        if let Some(dst) = canonical.get_mut(offset..end) {
            dst.copy_from_slice(part);
        }
        offset = end;
    }
    let digest = Sha256::digest(canonical);
    let mut encoded = [0u8; 43];
    let _ = B64.encode_slice(digest, &mut encoded);
    Ok(std::str::from_utf8(&encoded).unwrap_or_default().to_owned())
}

pub fn begin_proof(environment: &str, thumbprint: &str, wg_public: &str, issued_at: u64) -> String {
    format!("cmux-pair-begin\n{environment}\n{thumbprint}\n{wg_public}\n{issued_at}")
}

/// The request used by general servers and Chief hosts. Only the signer sees
/// the private key; it receives the same environment-bound proof as the API.
pub fn begin_request(
    public_jwk: &Value,
    wg_public: &str,
    info: Value,
    environment: &str,
    issued_at: u64,
    sign: impl FnOnce(&[u8]) -> Result<String, String>,
) -> Result<Value, String> {
    let thumbprint = jwk_thumbprint(public_jwk)?;
    if environment.is_empty()
        || environment.len() > 32
        || !environment.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        || super::native::decode_canonical_key::<32>(wg_public).is_none()
        || !valid_info(&info)
    {
        return Err("pairing.invalid_begin_request".into());
    }
    let proof = begin_proof(environment, &thumbprint, wg_public, issued_at);
    let signature = sign(proof.as_bytes())?;
    let mut info_obj = match info {
        Value::Object(map) => map,
        _ => serde_json::Map::new(),
    };
    let mut take = |key: &str| info_obj.remove(key).unwrap_or(Value::Null);
    let mut public_info = json!({
        "name": take("name"),
        "platform": take("platform"),
        "os_version": take("os_version"),
        "arch": take("arch"),
        "cmux_version": take("cmux_version"),
    });
    if let Some(capabilities) = info_obj.remove("capabilities") {
        public_info.set("capabilities", capabilities);
    }
    Ok(json!({"public_jwk":public_jwk,"wg_public_key":wg_public,"info":public_info,
        "issued_at":issued_at,"signature":signature}))
}

fn valid_info(info: &Value) -> bool {
    let bounded = |key: &str, min: usize, max: usize| {
        info.get(key).and_then(Value::as_str).is_some_and(|s| {
            let len = if s.is_ascii() { s.len() } else { s.encode_utf16().count() };
            (min..=max).contains(&len)
        })
    };
    let capability = |value: &Value| {
        value.as_str().is_some_and(|s| {
            !s.is_empty()
                && s.len() <= 40
                && s.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
                && s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        })
    };
    bounded("name", 1, 80)
        && bounded("os_version", 0, 80)
        && bounded("cmux_version", 0, 40)
        && matches!(
            info.get("platform").and_then(Value::as_str),
            Some("macos" | "ios" | "linux" | "windows" | "web")
        )
        && matches!(info.get("arch").and_then(Value::as_str), Some("x86_64" | "aarch64"))
        && info
            .get("capabilities")
            .is_none_or(|v| v.as_array().is_some_and(|a| a.len() <= 8 && a.iter().all(capability)))
}

/// Matches the approving app's four-word derivation from the JWK thumbprint.
pub fn fingerprint_words(thumbprint: &str) -> Option<[&'static str; 4]> {
    if thumbprint.len() != 43 {
        return None;
    }
    let mut bytes = [0u8; 33];
    let decoded = B64.decode_slice(thumbprint, &mut bytes).ok()?;
    (decoded == 32).then(|| super::fingerprint_words(bytes.get(..32).unwrap_or_default()))
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Paired {
    pub host: String,
    pub team: String,
    pub user: String,
    pub install: String,
    /// The join token the approval pushed with the result, for the same
    /// machine credential a pasted join line gives (`acpmux host join`).
    /// Read from the paired frame only: never written to the identity file or
    /// any public output.
    #[serde(default, skip_serializing, deserialize_with = "lenient_machine_join")]
    pub machine_join: Option<MachineJoin>,
}

/// A `machine_join` of the wrong shape reads as none: it never fails the pairing.
fn lenient_machine_join<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<MachineJoin>, D::Error> {
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(value.and_then(|v| serde_json::from_value::<MachineJoin>(v).ok()))
}

/// A single-use `cmj_` join token minted for the approver (the backend's
/// pair-machine-join.ts). Debug never shows it.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct MachineJoin {
    token: String,
    pub expires_at: u64,
}

impl std::fmt::Debug for MachineJoin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MachineJoin").field("expires_at", &self.expires_at).finish_non_exhaustive()
    }
}

impl MachineJoin {
    /// The token, for `acpmux host join`'s stdin only.
    pub fn token(&self) -> &str {
        &self.token
    }

    /// The platform's `cmj_` shape (MachineJoin.ts JoinToken).
    pub fn well_formed(&self) -> bool {
        self.token.strip_prefix("cmj_").is_some_and(|tail| {
            // acpmux's own cap is 512 bytes for the whole token (cloud_join.rs MAX_TOKEN_BYTES).
            (16..=508).contains(&tail.len())
                && tail.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        })
    }

    #[doc(hidden)]
    pub fn for_tests(token: &str, expires_at: u64) -> Self {
        Self { token: token.into(), expires_at }
    }
}

impl Paired {
    pub fn validate(&self) -> Result<(), String> {
        // backend/packages/protocol/src/schemas.ts prefixedId contract.
        let valid = |id: &str, prefix: &str| {
            id.strip_prefix(prefix).and_then(|rest| rest.strip_prefix('_')).is_some_and(|tail| {
                tail.len() == 20
                    && tail.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
            })
        };
        if valid(&self.host, "host")
            && valid(&self.team, "team")
            && valid(&self.user, "user")
            && valid(&self.install, "inst")
        {
            Ok(())
        } else {
            Err("pairing.invalid_result".into())
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Waited {
    Paired(Paired),
    NetworkPaired { paired: Paired, grant: Box<super::native::Grant> },
    Refused,
    Expired,
}

/// Read-only local enrollment state. It carries no execution authority or
/// serving/readiness claim, and never contains key or collection material.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum EnrollmentStatus {
    Unpaired,
    Pending { expires_at: u64 },
    Indeterminate { retry_not_before: u64 },
    Paired(Paired),
}

/// The collect secret is deliberately excluded from Debug and public output.
pub struct Begun {
    pub code: PairingCode,
    pub expires_at: u64,
    pub thumbprint: String,
    collect_secret: String,
}

impl std::fmt::Debug for Begun {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Begun")
            .field("code", &self.code)
            .field("expires_at", &self.expires_at)
            .field("thumbprint", &self.thumbprint)
            .finish_non_exhaustive()
    }
}

impl Begun {
    pub fn parse(value: &Value, expected_thumbprint: &str, now_ms: u64) -> Result<Self, String> {
        let text = |key: &str| value[key].as_str().ok_or("pairing.invalid_begin");
        let raw_code = text("code")?;
        let code = PairingCode::normalize(raw_code).map_err(|_| "pairing.invalid_begin")?;
        let thumbprint = text("thumbprint")?;
        let collect_secret = text("collect_secret")?;
        let expires_at = value["expires_at"].as_u64().ok_or("pairing.invalid_begin")?;
        if code.as_str() != raw_code
            || thumbprint != expected_thumbprint
            || fingerprint_words(thumbprint).is_none()
            || !valid_collect_secret(collect_secret)
            || expires_at.saturating_add(MAX_CLOCK_SKEW_MS) <= now_ms
            || expires_at.saturating_sub(now_ms) > MAX_WAIT_MS + MAX_CLOCK_SKEW_MS
        {
            return Err("pairing.invalid_begin".into());
        }
        Ok(Self {
            code,
            expires_at,
            thumbprint: thumbprint.into(),
            collect_secret: collect_secret.into(),
        })
    }

    pub fn collect_secret(&self) -> &str {
        &self.collect_secret
    }

    /// No secret, arbitrary server URL or key material is shown to a person.
    pub fn public_progress(&self) -> Value {
        json!({"state":"pending", "code":self.code.display(), "expires_at":self.expires_at,
            "words":fingerprint_words(&self.thumbprint), "thumbprint":self.thumbprint})
    }
}

/// pair-collect.ts: a 16-byte nonce, dot, 32-byte lowercase hex HMAC.
pub fn valid_collect_secret(secret: &str) -> bool {
    let Some((nonce, mac)) = secret.split_once('.') else { return false };
    if nonce.len() != 22
        || mac.len() != 64
        || !mac.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return false;
    }
    let mut raw = [0u8; 18];
    if B64.decode_slice(nonce, &mut raw).ok() != Some(16) {
        return false;
    }
    let Some(bytes) = raw.get(..16) else {
        return false;
    };
    let mut reencoded = [0u8; 24];
    let Some(dst) = reencoded.get_mut(..22) else {
        return false;
    };
    B64.encode_slice(bytes, dst).ok() == Some(22) && reencoded.get(..22) == Some(nonce.as_bytes())
}

/// One pushed message; `None` means pending, never a successful enrollment.
pub fn read_frame(text: &str) -> Result<Option<Waited>, String> {
    if text.len() > MAX_FRAME_BYTES {
        return Err("pairing.invalid_frame".into());
    }
    let frame: Value = serde_json::from_str(text).map_err(|_| "pairing.invalid_frame")?;
    match frame.get("t").and_then(Value::as_str) {
        Some("paired") => {
            let network = match (frame.get("network"), frame.get("network_enrollment")) {
                (None, None) => None,
                (Some(reservation), Some(value)) => {
                    let grant = super::native::Grant::parse(value)?;
                    if !grant.matches_reservation(reservation) {
                        return Err("pairing.invalid_network_enrollment".into());
                    }
                    Some(grant)
                }
                _ => return Err("pairing.invalid_network_enrollment".into()),
            };
            let mut paired: Paired =
                serde_json::from_value(frame).map_err(|_| "pairing.invalid_result")?;
            paired.validate()?;
            // A malformed token is dropped, never fatal: the pairing itself stands.
            if paired.machine_join.as_ref().is_some_and(|join| !join.well_formed()) {
                paired.machine_join = None;
            }
            Ok(Some(match network {
                Some(grant) => Waited::NetworkPaired { paired, grant: Box::new(grant) },
                None => Waited::Paired(paired),
            }))
        }
        Some("refused") => Ok(Some(Waited::Refused)),
        // Pending, or a type a newer backend added: keep waiting, as Chief did.
        Some(_) => Ok(None),
        None => Err("pairing.invalid_frame".into()),
    }
}
