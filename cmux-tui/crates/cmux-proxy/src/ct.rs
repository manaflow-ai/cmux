//! Certificate Transparency (RFC 6962 embedded SCTs) and emergency SPKI
//! revocation checks for cmux control-plane TLS handshakes (CMUX-2529).
//!
//! Security.framework performs cryptographic CT verification against Apple's
//! log list on macOS/iOS, whereas Linux `rustls-platform-verifier` / `webpki`
//! does not enforce Certificate Transparency or CRLSet checks at all.
//!
//! This module enforces two layers across platforms:
//!
//! 1. **Emergency SPKI SHA-256 revocation blocklist** (`verify_spki_not_revoked`):
//!    runs unconditionally across leaf + intermediates even behind an enterprise
//!    TLS-inspecting proxy, because explicit compromised-key hashes cannot
//!    false-positive on a benign enterprise CA.
//! 2. **Structural embedded RFC 6962 v1 SCT enforcement** (`verify_embedded_scts`):
//!    runs on public Web PKI chains (`!is_inspected` and `TlsTrust::Bundled`)
//!    for cmux-owned control-plane domains (`cmux.com`, `*.cmux.com`,
//!    `cmux.dev`, `*.cmux.dev`). Enforces strict DER parsing, no duplicate SCT
//!    extension, valid v1 algorithm identifiers (`hash_alg == SHA-256`,
//!    `sig_alg in {RSA, ECDSA}`), non-future SCT timestamps, and at least two
//!    distinct 32-byte CT log IDs. Note: this layer checks embedded precert SCT
//!    structure/diversity rather than verifying CT log signatures against a
//!    compiled-in log key list (Apple platforms verify log signatures natively
//!    via Security.framework).

use std::collections::HashSet;
use std::fmt;

use rustls::pki_types::CertificateDer;

/// DER encoding of OID `1.3.6.1.4.1.11129.2.4.2` (RFC 6962 embedded SCT list).
const SCT_LIST_OID: &[u8] = &[0x2b, 0x06, 0x01, 0x04, 0x01, 0xd6, 0x79, 0x02, 0x04, 0x02];

/// Minimum number of distinct RFC 6962 v1 CT log IDs required on public-PKI
/// certificates for cmux-owned domains (matches Chrome CT policy minimum).
pub const MIN_DISTINCT_SCT_LOGS: usize = 2;

/// Maximum allowed clock skew (5 minutes) for SCT timestamps in the future.
const MAX_FUTURE_SKEW_MS: u64 = 5 * 60 * 1000;

/// Emergency SPKI SHA-256 revocation blocklist (lowercase 64-hex digests).
/// Populated immediately on CA/key compromise out-of-band of OS CRL updates.
const REVOKED_SPKI_SHA256: &[&str] = &[];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CtPolicyError {
    MalformedCertificate(&'static str),
    MalformedSctList(&'static str),
    InsufficientScts { host: String, found: usize, required: usize },
    RevokedSpki { sha256: String },
}

impl fmt::Display for CtPolicyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MalformedCertificate(msg) => write!(f, "malformed X.509 certificate: {msg}"),
            Self::MalformedSctList(msg) => write!(f, "malformed RFC 6962 SCT list: {msg}"),
            Self::InsufficientScts { host, found, required } => write!(
                f,
                "certificate for {host} carried {found} distinct embedded CT log SCT(s), need at least {required}"
            ),
            Self::RevokedSpki { sha256 } => {
                write!(f, "certificate chain contains revoked SPKI sha256:{sha256}")
            }
        }
    }
}

impl std::error::Error for CtPolicyError {}

/// Returns true for cmux-owned control-plane hostnames subject to strict CT
/// enforcement on public-PKI chains.
pub fn is_cmux_domain(host: &str) -> bool {
    let bare = host.trim().trim_end_matches('.').to_ascii_lowercase();
    bare == "cmux.com"
        || bare.ends_with(".cmux.com")
        || bare == "cmux.dev"
        || bare.ends_with(".cmux.dev")
}

/// Checks leaf + intermediates against the compiled-in emergency SPKI blocklist.
/// Safe to run unconditionally even when `is_inspected == true`.
pub fn verify_spki_not_revoked(
    end_entity: &CertificateDer<'_>,
    intermediates: &[CertificateDer<'_>],
) -> Result<(), CtPolicyError> {
    verify_spki_not_revoked_with_blocklist(end_entity, intermediates, REVOKED_SPKI_SHA256)
}

/// Testable SPKI revocation check with an explicit SHA-256 blocklist.
pub fn verify_spki_not_revoked_with_blocklist(
    end_entity: &CertificateDer<'_>,
    intermediates: &[CertificateDer<'_>],
    revoked_spki_hex: &[&str],
) -> Result<(), CtPolicyError> {
    if revoked_spki_hex.is_empty() {
        return Ok(());
    }
    for cert in std::iter::once(end_entity).chain(intermediates.iter()) {
        let spki_der = extract_spki_der(cert.as_ref())?;
        let digest = sha256_hex(spki_der);
        if revoked_spki_hex.iter().any(|r| r.eq_ignore_ascii_case(&digest)) {
            return Err(CtPolicyError::RevokedSpki { sha256: digest });
        }
    }
    Ok(())
}

/// Checks embedded RFC 6962 v1 CT SCTs on cmux-owned domains for public-PKI chains.
/// `now_unix_secs` optionally bounds SCT timestamps against future timestamps.
pub fn verify_embedded_scts(
    host: &str,
    end_entity: &CertificateDer<'_>,
    now_unix_secs: Option<u64>,
) -> Result<(), CtPolicyError> {
    if is_cmux_domain(host) {
        let log_ids = extract_embedded_sct_log_ids_at(end_entity.as_ref(), now_unix_secs)?;
        if log_ids.len() < MIN_DISTINCT_SCT_LOGS {
            return Err(CtPolicyError::InsufficientScts {
                host: host.to_owned(),
                found: log_ids.len(),
                required: MIN_DISTINCT_SCT_LOGS,
            });
        }
    }
    Ok(())
}

/// Checks both emergency SPKI revocation and (for cmux-owned domains) embedded
/// RFC 6962 CT SCTs on a public-PKI certificate chain.
pub fn verify_public_pki_policy(
    host: &str,
    end_entity: &CertificateDer<'_>,
    intermediates: &[CertificateDer<'_>],
    now_unix_secs: Option<u64>,
) -> Result<(), CtPolicyError> {
    verify_public_pki_policy_with_blocklist(
        host,
        end_entity,
        intermediates,
        REVOKED_SPKI_SHA256,
        now_unix_secs,
    )
}

/// Testable combined policy entry point accepting an explicit SPKI blocklist.
pub fn verify_public_pki_policy_with_blocklist(
    host: &str,
    end_entity: &CertificateDer<'_>,
    intermediates: &[CertificateDer<'_>],
    revoked_spki_hex: &[&str],
    now_unix_secs: Option<u64>,
) -> Result<(), CtPolicyError> {
    verify_spki_not_revoked_with_blocklist(end_entity, intermediates, revoked_spki_hex)?;
    verify_embedded_scts(host, end_entity, now_unix_secs)
}

struct DerTlv<'a> {
    tag: u8,
    full: &'a [u8],
    value: &'a [u8],
    rest: &'a [u8],
}

/// Reads a single strict ASN.1 DER TLV (rejects high-tag-number form and
/// non-canonical BER long-form lengths).
fn read_tlv(input: &[u8]) -> Result<DerTlv<'_>, CtPolicyError> {
    let (&tag, rest) =
        input.split_first().ok_or(CtPolicyError::MalformedCertificate("truncated tag"))?;
    if (tag & 0x1f) == 0x1f {
        return Err(CtPolicyError::MalformedCertificate("high-tag-number DER tag unsupported"));
    }
    let (&len_byte, rest) =
        rest.split_first().ok_or(CtPolicyError::MalformedCertificate("truncated length"))?;
    let (val_len, header_len) = if len_byte & 0x80 == 0 {
        (len_byte as usize, 2usize)
    } else {
        let count = (len_byte & 0x7f) as usize;
        if count == 0 || count > 4 {
            return Err(CtPolicyError::MalformedCertificate("invalid DER length"));
        }
        let Some((len_bytes, _)) = rest.split_at_checked(count) else {
            return Err(CtPolicyError::MalformedCertificate("invalid DER length"));
        };
        if len_bytes.first() == Some(&0) {
            return Err(CtPolicyError::MalformedCertificate(
                "non-canonical DER length leading zero",
            ));
        }
        let mut len: usize = 0;
        for &b in len_bytes {
            len = (len << 8) | (b as usize);
        }
        if len < 128 {
            return Err(CtPolicyError::MalformedCertificate("non-canonical DER long-form length"));
        }
        (len, 2 + count)
    };
    let value_start = header_len;
    let value_end = value_start
        .checked_add(val_len)
        .ok_or(CtPolicyError::MalformedCertificate("DER length overflow"))?;
    let Some((full, rest)) = input.split_at_checked(value_end) else {
        return Err(CtPolicyError::MalformedCertificate("truncated DER value"));
    };
    let Some(value) = full.get(value_start..) else {
        return Err(CtPolicyError::MalformedCertificate("truncated DER value"));
    };
    Ok(DerTlv { tag, full, value, rest })
}

/// Parses an X.509 Certificate DER through `subjectPublicKeyInfo`, returning
/// `(spki_der, trailing_tbs_fields)`.
fn parse_tbs_through_spki(cert_der: &[u8]) -> Result<(&[u8], &[u8]), CtPolicyError> {
    let cert = read_tlv(cert_der)?;
    if cert.tag != 0x30 || !cert.rest.is_empty() {
        return Err(CtPolicyError::MalformedCertificate("certificate must be a DER SEQUENCE"));
    }
    let tbs = read_tlv(cert.value)?;
    if tbs.tag != 0x30 {
        return Err(CtPolicyError::MalformedCertificate("tbsCertificate must be a SEQUENCE"));
    }
    let mut cursor = tbs.value;
    // Optional explicit [0] version
    if cursor.first() == Some(&0xa0) {
        cursor = read_tlv(cursor)?.rest;
    }
    // serialNumber, signature, issuer, validity, subject (5 fields)
    for _ in 0..5 {
        cursor = read_tlv(cursor)?.rest;
    }
    // subjectPublicKeyInfo (SEQUENCE)
    let spki = read_tlv(cursor)?;
    if spki.tag != 0x30 {
        return Err(CtPolicyError::MalformedCertificate("subjectPublicKeyInfo must be a SEQUENCE"));
    }
    Ok((spki.full, spki.rest))
}

/// Extracts the DER-encoded SubjectPublicKeyInfo bytes from an X.509 certificate
/// without requiring trailing extension parsing.
pub fn extract_spki_der(cert_der: &[u8]) -> Result<&[u8], CtPolicyError> {
    Ok(parse_tbs_through_spki(cert_der)?.0)
}

/// Extracts the optional `[3] EXPLICIT Extensions` SEQUENCE payload from TBS tail.
fn extract_tbs_extensions(mut rest: &[u8]) -> Result<Option<&[u8]>, CtPolicyError> {
    while !rest.is_empty() {
        let field = read_tlv(rest)?;
        if field.tag == 0xa3 {
            if !field.rest.is_empty() {
                return Err(CtPolicyError::MalformedCertificate(
                    "trailing bytes after TBS extensions",
                ));
            }
            let ext_seq = read_tlv(field.value)?;
            if ext_seq.tag != 0x30 || !ext_seq.rest.is_empty() {
                return Err(CtPolicyError::MalformedCertificate("extensions must be a SEQUENCE"));
            }
            return Ok(Some(ext_seq.value));
        }
        rest = field.rest;
    }
    Ok(None)
}

/// Extracts distinct RFC 6962 v1 32-byte CT log IDs from a certificate's
/// embedded `SignedCertificateTimestampList` extension (OID 1.3.6.1.4.1.11129.2.4.2).
/// Returns an empty set if the extension is absent; fails closed on malformed
/// or duplicate SCT extensions.
pub fn extract_embedded_sct_log_ids(cert_der: &[u8]) -> Result<HashSet<[u8; 32]>, CtPolicyError> {
    extract_embedded_sct_log_ids_at(cert_der, None)
}

pub fn extract_embedded_sct_log_ids_at(
    cert_der: &[u8],
    now_unix_secs: Option<u64>,
) -> Result<HashSet<[u8; 32]>, CtPolicyError> {
    let (_, tbs_rest) = parse_tbs_through_spki(cert_der)?;
    let Some(mut exts) = extract_tbs_extensions(tbs_rest)? else {
        return Ok(HashSet::new());
    };
    let mut found_sct_payload: Option<&[u8]> = None;
    while !exts.is_empty() {
        let ext_entry = read_tlv(exts)?;
        exts = ext_entry.rest;
        if ext_entry.tag != 0x30 {
            return Err(CtPolicyError::MalformedCertificate("extension entry must be a SEQUENCE"));
        }
        let oid = read_tlv(ext_entry.value)?;
        if oid.tag != 0x06 {
            return Err(CtPolicyError::MalformedCertificate("extension OID missing"));
        }
        if oid.value != SCT_LIST_OID {
            continue;
        }
        if found_sct_payload.is_some() {
            return Err(CtPolicyError::MalformedSctList("duplicate SCT list extension"));
        }
        let mut ext = oid.rest;
        // Optional BOOLEAN critical (RFC 5280: DER BOOLEAN is 1 byte, 0x00 or 0xff)
        if ext.first() == Some(&0x01) {
            let crit = read_tlv(ext)
                .map_err(|_| CtPolicyError::MalformedSctList("truncated critical BOOLEAN"))?;
            if !matches!(crit.value, [0x00] | [0xff]) {
                return Err(CtPolicyError::MalformedSctList(
                    "invalid DER BOOLEAN in SCT extension",
                ));
            }
            ext = crit.rest;
        }
        // extnValue OCTET STRING wrapping DER OCTET STRING of SerializedSCTList
        let extn_val = read_tlv(ext)
            .map_err(|_| CtPolicyError::MalformedSctList("truncated extnValue OCTET STRING"))?;
        if extn_val.tag != 0x04 || !extn_val.rest.is_empty() {
            return Err(CtPolicyError::MalformedSctList("extnValue must be OCTET STRING"));
        }
        let inner = read_tlv(extn_val.value)
            .map_err(|_| CtPolicyError::MalformedSctList("inner DER OCTET STRING missing"))?;
        if inner.tag != 0x04 || !inner.rest.is_empty() {
            return Err(CtPolicyError::MalformedSctList("inner SCT wrapper must be OCTET STRING"));
        }
        found_sct_payload = Some(inner.value);
    }
    match found_sct_payload {
        Some(payload) => parse_serialized_sct_list_at(payload, now_unix_secs),
        None => Ok(HashSet::new()),
    }
}

/// Parses an RFC 6962 §3.3 `SignedCertificateTimestampList`:
/// `uint16 list_len` followed by `uint16 sct_len || SerializedSCT` entries.
pub fn parse_serialized_sct_list(data: &[u8]) -> Result<HashSet<[u8; 32]>, CtPolicyError> {
    parse_serialized_sct_list_at(data, None)
}

fn take_sct_bytes<'a>(
    cursor: &mut &'a [u8],
    len: usize,
    err: &'static str,
) -> Result<&'a [u8], CtPolicyError> {
    let (head, tail) = cursor.split_at_checked(len).ok_or(CtPolicyError::MalformedSctList(err))?;
    *cursor = tail;
    Ok(head)
}

fn take_sct_u16_be(cursor: &mut &[u8], err: &'static str) -> Result<usize, CtPolicyError> {
    let bytes = take_sct_bytes(cursor, 2, err)?;
    let arr: [u8; 2] = bytes.try_into().map_err(|_| CtPolicyError::MalformedSctList(err))?;
    Ok(u16::from_be_bytes(arr) as usize)
}

pub fn parse_serialized_sct_list_at(
    data: &[u8],
    now_unix_secs: Option<u64>,
) -> Result<HashSet<[u8; 32]>, CtPolicyError> {
    let mut cursor = data;
    let list_len = take_sct_u16_be(&mut cursor, "SCT list shorter than 2-byte length")?;
    if list_len == 0 || cursor.len() != list_len {
        return Err(CtPolicyError::MalformedSctList("SCT list length mismatch"));
    }
    let max_ts_ms =
        now_unix_secs.map(|s| s.saturating_mul(1000).saturating_add(MAX_FUTURE_SKEW_MS));
    let mut log_ids = HashSet::new();
    while !cursor.is_empty() {
        let sct_len = take_sct_u16_be(&mut cursor, "truncated SCT entry length")?;
        if sct_len == 0 {
            return Err(CtPolicyError::MalformedSctList("truncated SCT entry"));
        }
        let mut sct = take_sct_bytes(&mut cursor, sct_len, "truncated SCT entry")?;
        let (&version, rest) =
            sct.split_first().ok_or(CtPolicyError::MalformedSctList("truncated SCT entry"))?;
        sct = rest;
        if version != 0 {
            // Forward-compatibility: skip unknown future SCT versions (even if
            // shorter than v1's 47-byte minimum) without counting them as v1 logs.
            continue;
        }
        // RFC 6962 v1 SerializedSCT (after 1-byte version):
        // log_id (32) + timestamp (8) + ext_len (2) + extensions +
        // hash_alg (1) + sig_alg (1) + sig_len (2) + sig
        if sct.len() < 32 + 8 + 2 + 4 {
            return Err(CtPolicyError::MalformedSctList("v1 SCT entry too short"));
        }
        let log_id: [u8; 32] =
            take_sct_bytes(&mut sct, 32, "v1 SCT entry too short")?
                .try_into()
                .map_err(|_| CtPolicyError::MalformedSctList("v1 SCT entry too short"))?;
        let ts_bytes: [u8; 8] =
            take_sct_bytes(&mut sct, 8, "v1 SCT entry too short")?
                .try_into()
                .map_err(|_| CtPolicyError::MalformedSctList("v1 SCT entry too short"))?;
        let timestamp_ms = u64::from_be_bytes(ts_bytes);
        if let Some(limit) = max_ts_ms
            && timestamp_ms > limit
        {
            return Err(CtPolicyError::MalformedSctList("SCT timestamp is in the future"));
        }
        let ext_len = take_sct_u16_be(&mut sct, "SCT extensions/signature truncated")?;
        let _extensions = take_sct_bytes(&mut sct, ext_len, "SCT extensions/signature truncated")?;
        let sig_hdr: [u8; 4] = take_sct_bytes(&mut sct, 4, "SCT extensions/signature truncated")?
            .try_into()
            .map_err(|_| CtPolicyError::MalformedSctList("SCT extensions/signature truncated"))?;
        let [hash_alg, sig_alg, sig_len_hi, sig_len_lo] = sig_hdr;
        // RFC 6962 §3.2: CT v1 uses SHA-256 (4) with RSA (1) or ECDSA (3).
        if hash_alg != 4 || (sig_alg != 1 && sig_alg != 3) {
            return Err(CtPolicyError::MalformedSctList(
                "unsupported RFC 6962 v1 SCT hash/signature algorithm",
            ));
        }
        let sig_len = u16::from_be_bytes([sig_len_hi, sig_len_lo]) as usize;
        if sig_len == 0 || sct.len() != sig_len {
            return Err(CtPolicyError::MalformedSctList("SCT signature length mismatch"));
        }
        log_ids.insert(log_id);
    }
    Ok(log_ids)
}

/// Minimal FIPS 180-4 SHA-256 (avoids adding crate dependencies to `cmux-proxy`).
fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64) * 8;
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for (dst, word) in w.iter_mut().zip(chunk.chunks_exact(4)) {
            if let Ok(bytes) = <[u8; 4]>::try_from(word) {
                *dst = u32::from_be_bytes(bytes);
            }
        }
        for i in 16..64 {
            let w15 = w.get(i - 15).copied().unwrap_or(0);
            let w2 = w.get(i - 2).copied().unwrap_or(0);
            let w16 = w.get(i - 16).copied().unwrap_or(0);
            let w7 = w.get(i - 7).copied().unwrap_or(0);
            let s0 = w15.rotate_right(7) ^ w15.rotate_right(18) ^ (w15 >> 3);
            let s1 = w2.rotate_right(17) ^ w2.rotate_right(19) ^ (w2 >> 10);
            if let Some(slot) = w.get_mut(i) {
                *slot = w16.wrapping_add(s0).wrapping_add(w7).wrapping_add(s1);
            }
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for (&ki, &wi) in K.iter().zip(w.iter()) {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(ki).wrapping_add(wi);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (slot, delta) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *slot = slot.wrapping_add(delta);
        }
    }
    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut out, "{word:08x}");
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn der_tlv(tag: u8, value: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        let len = value.len();
        if len < 128 {
            out.push(len as u8);
        } else if len < 256 {
            out.push(0x81);
            out.push(len as u8);
        } else {
            out.push(0x82);
            out.push((len >> 8) as u8);
            out.push((len & 0xff) as u8);
        }
        out.extend_from_slice(value);
        out
    }

    fn fake_sct_with(
        log_byte: u8,
        timestamp_ms: u64,
        ext: &[u8],
        hash_alg: u8,
        sig_alg: u8,
    ) -> Vec<u8> {
        let mut sct = Vec::new();
        sct.push(0); // v1
        sct.extend_from_slice(&[log_byte; 32]);
        sct.extend_from_slice(&timestamp_ms.to_be_bytes());
        sct.extend_from_slice(&(ext.len() as u16).to_be_bytes());
        sct.extend_from_slice(ext);
        sct.push(hash_alg);
        sct.push(sig_alg);
        sct.extend_from_slice(&4u16.to_be_bytes());
        sct.extend_from_slice(&[0xde, 0xad, 0xbe, 0xef]);
        sct
    }

    fn fake_sct(log_byte: u8) -> Vec<u8> {
        fake_sct_with(log_byte, 1_796_500_000_000, &[], 4, 3)
    }

    fn sct_list_bytes(scts: &[Vec<u8>]) -> Vec<u8> {
        let mut body = Vec::new();
        for sct in scts {
            body.extend_from_slice(&(sct.len() as u16).to_be_bytes());
            body.extend_from_slice(sct);
        }
        let mut list = (body.len() as u16).to_be_bytes().to_vec();
        list.extend_from_slice(&body);
        list
    }

    fn make_cert_with_raw_exts(exts: Option<&[Vec<u8>]>, spki_seed: u8) -> CertificateDer<'static> {
        let mut tbs = Vec::new();
        tbs.extend_from_slice(&der_tlv(0xa0, &der_tlv(0x02, &[2]))); // v3
        tbs.extend_from_slice(&der_tlv(0x02, &[1])); // serial
        tbs.extend_from_slice(&der_tlv(0x30, &[])); // signature
        tbs.extend_from_slice(&der_tlv(0x30, &[])); // issuer
        tbs.extend_from_slice(&der_tlv(0x30, &[])); // validity
        tbs.extend_from_slice(&der_tlv(0x30, &[])); // subject
        tbs.extend_from_slice(&der_tlv(0x30, &[spki_seed; 16])); // SPKI
        if let Some(ext_list) = exts {
            let mut joined = Vec::new();
            for e in ext_list {
                joined.extend_from_slice(e);
            }
            tbs.extend_from_slice(&der_tlv(0xa3, &der_tlv(0x30, &joined)));
        }
        let mut cert_body = der_tlv(0x30, &tbs);
        cert_body.extend_from_slice(&der_tlv(0x30, &[]));
        cert_body.extend_from_slice(&der_tlv(0x03, &[0]));
        CertificateDer::from(der_tlv(0x30, &cert_body))
    }

    fn make_sct_ext(list: &[u8], critical: Option<bool>) -> Vec<u8> {
        let mut entry = der_tlv(0x06, SCT_LIST_OID);
        if let Some(c) = critical {
            entry.extend_from_slice(&der_tlv(0x01, &[if c { 0xff } else { 0x00 }]));
        }
        let inner_octet = der_tlv(0x04, list);
        entry.extend_from_slice(&der_tlv(0x04, &inner_octet));
        der_tlv(0x30, &entry)
    }

    fn make_cert(scts: Option<&[Vec<u8>]>, spki_seed: u8) -> CertificateDer<'static> {
        match scts {
            Some(list) => make_cert_with_raw_exts(
                Some(&[make_sct_ext(&sct_list_bytes(list), None)]),
                spki_seed,
            ),
            None => make_cert_with_raw_exts(None, spki_seed),
        }
    }

    #[test]
    fn cmux_domain_matching_covers_apex_and_subdomains_only() {
        assert!(is_cmux_domain("cmux.com"));
        assert!(is_cmux_domain("files-next.cmux.com."));
        assert!(is_cmux_domain("relay.CMUX.DEV"));
        assert!(!is_cmux_domain("notcmux.com"));
        assert!(!is_cmux_domain("cmux.com.evil.example"));
    }

    #[test]
    fn cmux_domain_rejects_missing_or_single_sct_and_accepts_two_distinct_logs() {
        let now = Some(1_796_500_000);
        let no_sct = make_cert(None, 0x11);
        assert!(matches!(
            verify_public_pki_policy("files.cmux.com", &no_sct, &[], now),
            Err(CtPolicyError::InsufficientScts { found: 0, required: 2, .. })
        ));

        let dup_sct = make_cert(Some(&[fake_sct(0xaa), fake_sct(0xaa)]), 0x11);
        assert!(matches!(
            verify_public_pki_policy("files.cmux.com", &dup_sct, &[], now),
            Err(CtPolicyError::InsufficientScts { found: 1, required: 2, .. })
        ));

        let two_scts = make_cert(
            Some(&[
                fake_sct_with(0xaa, 1_796_500_000_000, &[0x01, 0x02], 4, 3),
                fake_sct_with(0xbb, 1_796_500_000_000, &[], 4, 1),
            ]),
            0x11,
        );
        assert_eq!(verify_public_pki_policy("files.cmux.com", &two_scts, &[], now), Ok(()));
    }

    #[test]
    fn sct_rejects_bad_algorithms_and_future_timestamps_and_skips_short_future_versions() {
        let now = Some(1_796_500_000);
        let bad_alg = make_cert(
            Some(&[fake_sct_with(0xaa, 1_796_500_000_000, &[], 0, 0), fake_sct(0xbb)]),
            0x11,
        );
        assert!(matches!(
            verify_embedded_scts("files.cmux.com", &bad_alg, now),
            Err(CtPolicyError::MalformedSctList(_))
        ));

        let future = make_cert(
            Some(&[fake_sct_with(0xaa, 1_796_500_600_000, &[], 4, 3), fake_sct(0xbb)]),
            0x11,
        );
        assert!(matches!(
            verify_embedded_scts("files.cmux.com", &future, now),
            Err(CtPolicyError::MalformedSctList(_))
        ));

        // Unknown future SCT version (shorter than 47 bytes) is skipped without failing the list.
        let future_ver = vec![1u8, 0x02, 0x03];
        let mixed = make_cert(Some(&[future_ver, fake_sct(0xaa), fake_sct(0xbb)]), 0x11);
        assert_eq!(verify_embedded_scts("files.cmux.com", &mixed, now), Ok(()));
    }

    #[test]
    fn duplicate_sct_extension_and_non_canonical_der_fail_closed() {
        let list = sct_list_bytes(&[fake_sct(0xaa), fake_sct(0xbb)]);
        let dup_ext_cert = make_cert_with_raw_exts(
            Some(&[make_sct_ext(&list, Some(true)), make_sct_ext(&list, None)]),
            0x11,
        );
        assert!(matches!(
            extract_embedded_sct_log_ids(dup_ext_cert.as_ref()),
            Err(CtPolicyError::MalformedSctList(_))
        ));

        // Valid critical=TRUE boolean passes.
        let crit_cert = make_cert_with_raw_exts(Some(&[make_sct_ext(&list, Some(true))]), 0x11);
        assert_eq!(extract_embedded_sct_log_ids(crit_cert.as_ref()).unwrap().len(), 2);

        // Non-canonical DER long-form length (< 128) and high-tag-number form fail.
        assert!(read_tlv(&[0x30, 0x81, 0x01, 0x00]).is_err());
        assert!(read_tlv(&[0x30, 0x82, 0x00, 0x80]).is_err());
        assert!(read_tlv(&[0x1f, 0x01, 0x00]).is_err());
    }

    #[test]
    fn revoked_leaf_or_intermediate_spki_is_rejected_even_for_non_cmux_hosts() {
        let leaf = make_cert(None, 0x22);
        let inter = make_cert(None, 0x33);
        let inter_hash = sha256_hex(extract_spki_der(inter.as_ref()).unwrap());

        assert_eq!(
            verify_public_pki_policy("example.com", &leaf, std::slice::from_ref(&inter), None),
            Ok(())
        );
        assert_eq!(
            verify_public_pki_policy_with_blocklist(
                "example.com",
                &leaf,
                &[inter],
                &[inter_hash.as_str()],
                None,
            ),
            Err(CtPolicyError::RevokedSpki { sha256: inter_hash })
        );
    }

    #[test]
    fn sha256_matches_fips_180_4_single_and_two_block_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        // 56-byte input exercises the two-block padding boundary.
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }
}
