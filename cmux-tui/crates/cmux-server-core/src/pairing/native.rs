//! The private invitation delivered by backend pairing. These public bindings
//! describe a reservation; neither the code nor a registration activates a role.
use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use cmux_json::JsonSet as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct WireGrant {
    origin: String,
    code: String,
    tenant_id: String,
    mesh_id: String,
    device_id: String,
    expires_at: String,
    binding: Binding,
}
#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Binding {
    name: String,
    wg_public_key: String,
    install_public_key: String,
}

/// No Serialize or secret-bearing Debug implementation. Persist only through
/// `private_record`, inside the OS-protected enrollment record.
#[derive(Clone, PartialEq, Eq)]
pub struct Grant {
    wire: WireGrant,
    expires_ms: u64,
}
impl std::fmt::Debug for Grant {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NativeGrant").field("device", &self.wire.device_id).finish_non_exhaustive()
    }
}
const INVALID: &str = "pairing.invalid_network_enrollment";
#[inline]
fn is_crockford_lower(b: u8) -> bool {
    matches!(
        b,
        b'0'..=b'9'
            | b'a'..=b'h'
            | b'j'
            | b'k'
            | b'm'
            | b'n'
            | b'p'..=b't'
            | b'v'..=b'z'
    )
}

fn opaque(value: &str, prefix: &str) -> bool {
    value
        .strip_prefix(prefix)
        .is_some_and(|tail| tail.len() == 26 && tail.bytes().all(is_crockford_lower))
}

fn origin(value: &str) -> bool {
    // Coarse wire shape; the I/O adapter additionally requires URL-parser canonicalization.
    let Some(authority) = value.strip_prefix("https://") else { return false };
    !authority.is_empty()
        && !authority.bytes().any(|b| {
            b.is_ascii_whitespace()
                || b < 0x20
                || b == 0x7f
                || matches!(b, b'/' | b'@' | b'?' | b'#' | b'\\')
        })
}

fn tenant(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn public_point(jwk: &Value) -> Option<String> {
    if jwk.get("kty").and_then(Value::as_str) != Some("EC")
        || jwk.get("crv").and_then(Value::as_str) != Some("P-256")
    {
        return None;
    }
    let x_str = jwk.get("x").and_then(Value::as_str)?;
    let y_str = jwk.get("y").and_then(Value::as_str)?;
    if x_str.len() != 43 || y_str.len() != 43 {
        return None;
    }
    let mut point = [0u8; 65];
    if let Some(first) = point.first_mut() {
        *first = 4;
    }
    let mut coord = [0u8; 34];
    if URL_SAFE_NO_PAD.decode_slice(x_str, &mut coord).ok()? != 32 {
        return None;
    }
    point.get_mut(1..33)?.copy_from_slice(coord.get(..32)?);
    if URL_SAFE_NO_PAD.decode_slice(y_str, &mut coord).ok()? != 32 {
        return None;
    }
    point.get_mut(33..65)?.copy_from_slice(coord.get(..32)?);
    Some(STANDARD.encode(point))
}

/// Decodes `text` as canonical standard base64 of exact byte length `N` into a stack buffer.
#[inline]
pub(super) fn decode_canonical_key<const N: usize>(text: &str) -> Option<[u8; N]> {
    let expected_b64_len = N.div_ceil(3).saturating_mul(4);
    if text.len() != expected_b64_len || N > 96 {
        return None;
    }
    let mut scratch = [0u8; 100];
    let n = STANDARD.decode_slice(text, &mut scratch).ok()?;
    if n != N {
        return None;
    }
    let decoded = scratch.get(..N)?;
    let mut reencoded = [0u8; 132];
    let enc_slice = reencoded.get_mut(..expected_b64_len)?;
    let enc_n = STANDARD.encode_slice(decoded, enc_slice).ok()?;
    if enc_n != expected_b64_len || reencoded.get(..enc_n) != Some(text.as_bytes()) {
        return None;
    }
    let mut out = [0u8; N];
    out.copy_from_slice(decoded);
    Some(out)
}

impl Grant {
    pub fn parse(value: &Value) -> Result<Self, String> {
        let wire = WireGrant::deserialize(value).map_err(|_| INVALID)?;
        let expiry = OffsetDateTime::parse(&wire.expires_at, &Rfc3339)
            .map_err(|_| INVALID)?
            .unix_timestamp_nanos()
            / 1_000_000;
        let expires_ms = u64::try_from(expiry).map_err(|_| INVALID)?;
        let name = &wire.binding.name;
        let valid_install = decode_canonical_key::<65>(&wire.binding.install_public_key)
            .is_some_and(|p| p.first() == Some(&4));
        if !origin(&wire.origin)
            || !opaque(&wire.code, "msc_")
            || !opaque(&wire.mesh_id, "mesh_")
            || !opaque(&wire.device_id, "dev_")
            || !tenant(&wire.tenant_id)
            || name.is_empty()
            || name.len() > 63
            || !name.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b' ' | b'-'))
            || decode_canonical_key::<32>(&wire.binding.wg_public_key).is_none()
            || !valid_install
            || expires_ms == 0
        {
            return Err(INVALID.into());
        }
        Ok(Self { wire, expires_ms })
    }
    pub fn private_record(&self) -> Result<Value, String> {
        serde_json::to_value(&self.wire).map_err(|_| INVALID.into())
    }
    pub fn matches_reservation(&self, value: &Value) -> bool {
        value["state"] == "reserved"
            && value["tenant"] == self.wire.tenant_id
            && value["mesh"] == self.wire.mesh_id
            && value["device"] == self.wire.device_id
    }
    pub fn matches_keys(&self, jwk: &Value, wg: &str) -> bool {
        public_point(jwk).as_deref() == Some(self.wire.binding.install_public_key.as_str())
            && wg == self.wire.binding.wg_public_key
    }
    pub fn expires_ms(&self) -> u64 {
        self.expires_ms
    }
    pub fn origin(&self) -> &str {
        &self.wire.origin
    }
    pub fn enrollment_path(&self) -> String {
        format!("/v1/meshes/{}/overlay-server-enrollments", self.wire.mesh_id)
    }
    pub fn policy_path(&self) -> String {
        format!("/v1/overlay-servers/{}/signed/policy", self.wire.device_id)
    }
    pub fn public_pending(&self) -> Value {
        json!({"state":"pending","tenant":self.wire.tenant_id,"mesh":self.wire.mesh_id,"device":self.wire.device_id})
    }

    /// Native's eight-line signature, with a fresh caller-supplied nonce/time.
    /// The install signer returns base64url r||s; Native uses standard base64.
    pub fn request(
        &self,
        enroll: bool,
        at: u64,
        nonce: [u8; 16],
        sign: impl FnOnce(&[u8]) -> Result<String, String>,
    ) -> Result<Value, String> {
        let (purpose, target, wg, name) = if enroll {
            (
                "enroll-overlay-server",
                self.wire.mesh_id.as_str(),
                self.wire.binding.wg_public_key.as_str(),
                format!("{}:{}", self.wire.code, self.wire.binding.name),
            )
        } else {
            ("overlay-server-policy", self.wire.device_id.as_str(), "", String::new())
        };
        let mut body = signed_proof(
            [purpose, target, wg, &self.wire.binding.install_public_key, &name],
            at,
            nonce,
            sign,
        )?;
        if enroll {
            body.set("code", self.wire.code.clone().into());
            body.set("name", self.wire.binding.name.clone().into());
            body.set("wgPublicKey", self.wire.binding.wg_public_key.clone().into());
            body.set("installPublicKey", self.wire.binding.install_public_key.clone().into());
        }
        Ok(body)
    }
    pub fn accepts_enrollment(&self, value: &Value) -> bool {
        value["id"] == self.wire.device_id
            && value["meshId"] == self.wire.mesh_id
            && value["name"] == self.wire.binding.name
            && value["wgPublicKey"] == self.wire.binding.wg_public_key
            && value["installPublicKey"] == self.wire.binding.install_public_key
            && value["kind"] == "server"
            && value["transport"] == "overlay"
    }
    pub fn registration(&self, policy: &Value) -> Result<Registration, String> {
        if policy["tenantId"] != self.wire.tenant_id
            || policy["meshId"] != self.wire.mesh_id
            || policy["deviceId"] != self.wire.device_id
            || policy["wgPublicKey"] != self.wire.binding.wg_public_key
            || policy["installPublicKey"] != self.wire.binding.install_public_key
        {
            return Err(INVALID.into());
        }
        Ok(Registration {
            origin: self.wire.origin.clone(),
            tenant: self.wire.tenant_id.clone(),
            mesh: self.wire.mesh_id.clone(),
            device: self.wire.device_id.clone(),
            wg_public_key: self.wire.binding.wg_public_key.clone(),
            install_public_key: self.wire.binding.install_public_key.clone(),
        })
    }
}

/// Public identity metadata only. This does not attest current policy freshness,
/// peer enforcement, relay admission, role activation or execution authority.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Registration {
    pub origin: String,
    pub tenant: String,
    pub mesh: String,
    pub device: String,
    wg_public_key: String,
    install_public_key: String,
}
impl Registration {
    /// A fresh policy proof for this saved identity. The consumer forwards it
    /// once to Native, directly or through the authenticated backend.
    pub fn policy_proof(
        &self,
        at: u64,
        nonce: [u8; 16],
        sign: impl FnOnce(&[u8]) -> Result<String, String>,
    ) -> Result<Value, String> {
        if !opaque(&self.device, "dev_")
            || decode_canonical_key::<65>(&self.install_public_key)
                .is_none_or(|p| p.first() != Some(&4))
        {
            return Err(INVALID.into());
        }
        signed_proof(
            ["overlay-server-policy", &self.device, "", &self.install_public_key, ""],
            at,
            nonce,
            sign,
        )
    }
    pub fn matches_keys(&self, jwk: &Value, wg: &str) -> bool {
        origin(&self.origin)
            && opaque(&self.mesh, "mesh_")
            && opaque(&self.device, "dev_")
            && tenant(&self.tenant)
            && self.wg_public_key == wg
            && public_point(jwk).as_deref() == Some(self.install_public_key.as_str())
    }
    pub fn public_status(&self) -> Value {
        json!({"state":"registered","tenant":self.tenant,"mesh":self.mesh,"device":self.device})
    }
}

/// A device's own `cmux-mesh-v1` proof (VM API `signed-request.ts`): the
/// signature over `purpose`, `target`, the WireGuard key, the install public
/// key (standard base64 of the 65-byte point) and the name line, at `at` unix
/// ms with `nonce`. Answers `{signedAt, nonce, signature}`, the signature in
/// standard base64 as the VM API reads it; `sign` returns base64url `r||s`
/// (`crate::install_key::InstallKey::sign`).
pub fn mesh_proof(
    lines: [&str; 5],
    at: u64,
    nonce: [u8; 16],
    sign: impl FnOnce(&[u8]) -> Result<String, String>,
) -> Result<Value, String> {
    signed_proof(lines, at, nonce, sign)
}

fn signed_proof(
    lines: [&str; 5],
    at: u64,
    nonce: [u8; 16],
    sign: impl FnOnce(&[u8]) -> Result<String, String>,
) -> Result<Value, String> {
    use std::fmt::Write as _;
    if at == 0 || at > 9_007_199_254_740_991 {
        return Err(INVALID.into());
    }
    let nonce = URL_SAFE_NO_PAD.encode(nonce);
    let lines_len: usize = lines.iter().map(|line| line.len()).sum();
    let mut message =
        String::with_capacity(lines_len.saturating_add(nonce.len()).saturating_add(48));
    message.push_str("cmux-mesh-v1\n");
    for line in lines {
        message.push_str(line);
        message.push('\n');
    }
    let _ = write!(message, "{at}\n{nonce}");
    let sig_b64 = sign(message.as_bytes())?;
    if sig_b64.len() != 86 {
        return Err(INVALID.into());
    }
    let mut sig_buf = [0u8; 68];
    let n = URL_SAFE_NO_PAD.decode_slice(&sig_b64, &mut sig_buf).map_err(|_| INVALID)?;
    if n != 64 {
        return Err(INVALID.into());
    }
    let signature = sig_buf.get(..64).ok_or(INVALID)?;
    Ok(json!({"signedAt":at,"nonce":nonce,"signature":STANDARD.encode(signature)}))
}

#[cfg(test)]
mod perf_parity_tests {
    use super::*;

    #[test]
    fn public_point_and_canonical_key_handle_exact_p256_sizes() {
        let x = [0x11u8; 32];
        let y = [0x22u8; 32];
        let jwk = json!({
            "kty": "EC",
            "crv": "P-256",
            "x": URL_SAFE_NO_PAD.encode(x),
            "y": URL_SAFE_NO_PAD.encode(y),
        });
        let encoded = public_point(&jwk).expect("valid p256 jwk");
        let decoded = decode_canonical_key::<65>(&encoded).expect("canonical 65-byte point");
        assert_eq!(decoded[0], 4);
        assert_eq!(&decoded[1..33], &x);
        assert_eq!(&decoded[33..65], &y);
    }
}
