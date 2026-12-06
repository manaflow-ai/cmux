//! Certificate Transparency (RFC 6962 embedded SCTs) and emergency SPKI
//! revocation checks for cmux control-plane TLS handshakes (CMUX-2529).
//!
//! Security.framework enforces Apple's CT policy on macOS/iOS, whereas Linux
//! `rustls-platform-verifier` / `webpki` does not enforce Certificate
//! Transparency or CRLSet checks at all. When a server certificate chains to
//! the public Web PKI (i.e. NOT an enterprise TLS-inspecting proxy), this
//! module enforces:
//!
//! 1. Emergency SPKI SHA-256 revocation blocklist across leaf + intermediates.
//! 2. At least two distinct RFC 6962 v1 CT log IDs embedded in the leaf
//!    certificate's `SignedCertificateTimestampList` extension
//!    (OID `1.3.6.1.4.1.11129.2.4.2`) for cmux-owned control-plane domains
//!    (`cmux.com`, `*.cmux.com`, `cmux.dev`, `*.cmux.dev`).

use std::collections::HashSet;
use std::fmt;

use rustls::pki_types::CertificateDer;

/// DER encoding of OID `1.3.6.1.4.1.11129.2.4.2` (RFC 6962 embedded SCT list).
const SCT_LIST_OID: &[u8] = &[0x2b, 0x06, 0x01, 0x04, 0x01, 0xd6, 0x79, 0x02, 0x04, 0x02];

/// Minimum number of distinct RFC 6962 v1 CT log IDs required on public-PKI
/// certificates for cmux-owned domains (matches Chrome CT policy minimum).
pub const MIN_DISTINCT_SCT_LOGS: usize = 2;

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

/// Checks a public-PKI verified certificate chain against the emergency SPKI
/// blocklist and (for cmux-owned domains) embedded RFC 6962 CT SCTs.
pub fn verify_public_pki_policy(
    host: &str,
    end_entity: &CertificateDer<'_>,
    intermediates: &[CertificateDer<'_>],
) -> Result<(), CtPolicyError> {
    verify_public_pki_policy_with_blocklist(host, end_entity, intermediates, REVOKED_SPKI_SHA256)
}

/// Testable entry point accepting an explicit SPKI SHA-256 blocklist.
pub fn verify_public_pki_policy_with_blocklist(
    host: &str,
    end_entity: &CertificateDer<'_>,
    intermediates: &[CertificateDer<'_>],
    revoked_spki_hex: &[&str],
) -> Result<(), CtPolicyError> {
    for cert in std::iter::once(end_entity).chain(intermediates.iter()) {
        let spki_der = extract_spki_der(cert.as_ref())?;
        let digest = sha256_hex(spki_der);
        if revoked_spki_hex.iter().any(|r| r.eq_ignore_ascii_case(&digest)) {
            return Err(CtPolicyError::RevokedSpki { sha256: digest });
        }
    }

    if is_cmux_domain(host) {
        let log_ids = extract_embedded_sct_log_ids(end_entity.as_ref())?;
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

struct DerTlv<'a> {
    tag: u8,
    full: &'a [u8],
    value: &'a [u8],
    rest: &'a [u8],
}

/// Reads a single ASN.1 DER TLV.
fn read_tlv(input: &[u8]) -> Result<DerTlv<'_>, CtPolicyError> {
    let (&tag, rest) =
        input.split_first().ok_or(CtPolicyError::MalformedCertificate("truncated tag"))?;
    let (&len_byte, rest) =
        rest.split_first().ok_or(CtPolicyError::MalformedCertificate("truncated length"))?;
    let (val_len, header_len) = if len_byte & 0x80 == 0 {
        (len_byte as usize, 2usize)
    } else {
        let count = (len_byte & 0x7f) as usize;
        if count == 0 || count > 4 || rest.len() < count {
            return Err(CtPolicyError::MalformedCertificate("invalid DER length"));
        }
        let mut len: usize = 0;
        for &b in &rest[..count] {
            len = (len << 8) | (b as usize);
        }
        (len, 2 + count)
    };
    let value_start = header_len;
    let value_end = value_start
        .checked_add(val_len)
        .ok_or(CtPolicyError::MalformedCertificate("DER length overflow"))?;
    if value_end > input.len() {
        return Err(CtPolicyError::MalformedCertificate("truncated DER value"));
    }
    Ok(DerTlv {
        tag,
        full: &input[..value_end],
        value: &input[value_start..value_end],
        rest: &input[value_end..],
    })
}

/// Walks an X.509 Certificate DER and returns the full DER bytes of its
/// `SubjectPublicKeyInfo` SEQUENCE and the optional raw `Extensions` SEQUENCE.
fn parse_tbs_spki_and_extensions(cert_der: &[u8]) -> Result<(&[u8], Option<&[u8]>), CtPolicyError> {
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
    let mut rest = spki.rest;
    let mut extensions = None;
    while !rest.is_empty() {
        let field = read_tlv(rest)?;
        if field.tag == 0xa3 {
            let ext_seq = read_tlv(field.value)?;
            if ext_seq.tag != 0x30 || !ext_seq.rest.is_empty() {
                return Err(CtPolicyError::MalformedCertificate("extensions must be a SEQUENCE"));
            }
            extensions = Some(ext_seq.value);
            break;
        }
        rest = field.rest;
    }
    Ok((spki.full, extensions))
}

/// Extracts the DER-encoded SubjectPublicKeyInfo bytes from an X.509 certificate.
pub fn extract_spki_der(cert_der: &[u8]) -> Result<&[u8], CtPolicyError> {
    Ok(parse_tbs_spki_and_extensions(cert_der)?.0)
}

/// Extracts distinct RFC 6962 v1 32-byte CT log IDs from a certificate's
/// embedded `SignedCertificateTimestampList` extension (OID 1.3.6.1.4.1.11129.2.4.2).
/// Returns an empty set if the extension is absent; returns an error if the
/// extension is present but malformed.
pub fn extract_embedded_sct_log_ids(cert_der: &[u8]) -> Result<HashSet<[u8; 32]>, CtPolicyError> {
    let Some(mut exts) = parse_tbs_spki_and_extensions(cert_der)?.1 else {
        return Ok(HashSet::new());
    };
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
        let mut ext = oid.rest;
        if oid.value != SCT_LIST_OID {
            continue;
        }
        // Optional BOOLEAN critical
        if ext.first() == Some(&0x01) {
            ext = read_tlv(ext)?.rest;
        }
        // extnValue OCTET STRING wrapping DER OCTET STRING of SerializedSCTList
        let extn_val = read_tlv(ext)?;
        if extn_val.tag != 0x04 || !extn_val.rest.is_empty() {
            return Err(CtPolicyError::MalformedSctList("extnValue must be OCTET STRING"));
        }
        let inner = read_tlv(extn_val.value)
            .map_err(|_| CtPolicyError::MalformedSctList("inner DER OCTET STRING missing"))?;
        if inner.tag != 0x04 || !inner.rest.is_empty() {
            return Err(CtPolicyError::MalformedSctList("inner SCT wrapper must be OCTET STRING"));
        }
        return parse_serialized_sct_list(inner.value);
    }
    Ok(HashSet::new())
}

/// Parses an RFC 6962 §3.3 `SignedCertificateTimestampList`:
/// `uint16 list_len` followed by `uint16 sct_len || SerializedSCT` entries.
pub fn parse_serialized_sct_list(data: &[u8]) -> Result<HashSet<[u8; 32]>, CtPolicyError> {
    if data.len() < 2 {
        return Err(CtPolicyError::MalformedSctList("SCT list shorter than 2-byte length"));
    }
    let list_len = u16::from_be_bytes([data[0], data[1]]) as usize;
    if list_len == 0 || data.len() != 2 + list_len {
        return Err(CtPolicyError::MalformedSctList("SCT list length mismatch"));
    }
    let mut cursor = &data[2..];
    let mut log_ids = HashSet::new();
    while !cursor.is_empty() {
        if cursor.len() < 2 {
            return Err(CtPolicyError::MalformedSctList("truncated SCT entry length"));
        }
        let sct_len = u16::from_be_bytes([cursor[0], cursor[1]]) as usize;
        cursor = &cursor[2..];
        if sct_len == 0 || cursor.len() < sct_len {
            return Err(CtPolicyError::MalformedSctList("truncated SCT entry"));
        }
        let sct = &cursor[..sct_len];
        cursor = &cursor[sct_len..];
        // RFC 6962 v1 SerializedSCT:
        // version (1) + log_id (32) + timestamp (8) + ext_len (2) + extensions +
        // hash_alg (1) + sig_alg (1) + sig_len (2) + sig
        if sct.len() < 1 + 32 + 8 + 2 + 4 {
            return Err(CtPolicyError::MalformedSctList("SCT entry too short"));
        }
        let version = sct[0];
        if version != 0 {
            // Skip unknown future SCT versions only if structurally well-formed,
            // do not count them toward v1 distinct log IDs.
            continue;
        }
        let ext_len = u16::from_be_bytes([sct[41], sct[42]]) as usize;
        let sig_offset = 43usize
            .checked_add(ext_len)
            .ok_or(CtPolicyError::MalformedSctList("SCT extensions length overflow"))?;
        if sig_offset + 4 > sct.len() {
            return Err(CtPolicyError::MalformedSctList("SCT extensions/signature truncated"));
        }
        let sig_len = u16::from_be_bytes([sct[sig_offset + 2], sct[sig_offset + 3]]) as usize;
        if sig_offset + 4 + sig_len != sct.len() || sig_len == 0 {
            return Err(CtPolicyError::MalformedSctList("SCT signature length mismatch"));
        }
        let mut log_id = [0u8; 32];
        log_id.copy_from_slice(&sct[1..33]);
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
    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[i * 4],
                block[i * 4 + 1],
                block[i * 4 + 2],
                block[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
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
    let mut hex = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{word:08x}");
    }
    hex
}

#[cfg(test)]
mod tests {
    use super::*;
    use rcgen::{CertificateParams, CustomExtension, KeyPair};

    fn make_sct_v1(log_id_byte: u8) -> Vec<u8> {
        let mut sct = Vec::new();
        sct.push(0); // version v1
        sct.extend_from_slice(&[log_id_byte; 32]); // 32-byte log_id
        sct.extend_from_slice(&1_796_500_000_000u64.to_be_bytes()); // timestamp ms
        sct.extend_from_slice(&0u16.to_be_bytes()); // extensions len = 0
        sct.push(4); // SHA-256
        sct.push(3); // ECDSA
        let fake_sig = [0x30u8; 64];
        sct.extend_from_slice(&(fake_sig.len() as u16).to_be_bytes());
        sct.extend_from_slice(&fake_sig);
        sct
    }

    fn der_octet_string(inner: &[u8]) -> Vec<u8> {
        let mut out = vec![0x04];
        let len = inner.len();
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
        out.extend_from_slice(inner);
        out
    }

    fn build_sct_list_extension(scts: &[Vec<u8>]) -> CustomExtension {
        let mut body = Vec::new();
        for sct in scts {
            body.extend_from_slice(&(sct.len() as u16).to_be_bytes());
            body.extend_from_slice(sct);
        }
        let mut list = Vec::with_capacity(2 + body.len());
        list.extend_from_slice(&(body.len() as u16).to_be_bytes());
        list.extend_from_slice(&body);
        // RFC 6962 embeds SerializedSCTList inside a DER OCTET STRING inside extnValue.
        CustomExtension::from_oid_content(
            &[1, 3, 6, 1, 4, 1, 11129, 2, 4, 2],
            der_octet_string(&list),
        )
    }

    fn cert_with_scts(host: &str, scts: Option<&[Vec<u8>]>) -> CertificateDer<'static> {
        let key = KeyPair::generate().unwrap();
        let mut params = CertificateParams::new(vec![host.to_owned()]).unwrap();
        if let Some(list) = scts {
            params.custom_extensions.push(build_sct_list_extension(list));
        }
        params.self_signed(&key).unwrap().der().clone()
    }

    #[test]
    fn sha256_matches_fips_180_4_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn cmux_domain_matching_is_case_insensitive_and_boundary_safe() {
        assert!(is_cmux_domain("cmux.com"));
        assert!(is_cmux_domain("files-next.cmux.com"));
        assert!(is_cmux_domain("API.CMUX.DEV."));
        assert!(!is_cmux_domain("notcmux.com"));
        assert!(!is_cmux_domain("cmux.com.evil.example"));
    }

    #[test]
    fn cmux_domain_without_scts_is_rejected() {
        let cert = cert_with_scts("api.cmux.dev", None);
        let err = verify_public_pki_policy("api.cmux.dev", &cert, &[]).unwrap_err();
        assert_eq!(
            err,
            CtPolicyError::InsufficientScts { host: "api.cmux.dev".into(), found: 0, required: 2 }
        );
    }

    #[test]
    fn cmux_domain_with_single_or_duplicate_sct_log_is_rejected() {
        let one = cert_with_scts("files.cmux.com", Some(&[make_sct_v1(0x11)]));
        assert_eq!(
            verify_public_pki_policy("files.cmux.com", &one, &[]),
            Err(CtPolicyError::InsufficientScts {
                host: "files.cmux.com".into(),
                found: 1,
                required: 2,
            })
        );
        let dup = cert_with_scts("files.cmux.com", Some(&[make_sct_v1(0x22), make_sct_v1(0x22)]));
        assert_eq!(
            verify_public_pki_policy("files.cmux.com", &dup, &[]),
            Err(CtPolicyError::InsufficientScts {
                host: "files.cmux.com".into(),
                found: 1,
                required: 2,
            })
        );
    }

    #[test]
    fn cmux_domain_with_two_distinct_sct_logs_passes() {
        let cert =
            cert_with_scts("files-next.cmux.com", Some(&[make_sct_v1(0x11), make_sct_v1(0x22)]));
        verify_public_pki_policy("files-next.cmux.com", &cert, &[]).unwrap();
    }

    #[test]
    fn non_cmux_domain_without_scts_passes_unless_spki_revoked() {
        let cert = cert_with_scts("example.org", None);
        verify_public_pki_policy("example.org", &cert, &[]).unwrap();
        let spki_digest = sha256_hex(extract_spki_der(cert.as_ref()).unwrap());
        let err = verify_public_pki_policy_with_blocklist(
            "example.org",
            &cert,
            &[],
            &[spki_digest.as_str()],
        )
        .unwrap_err();
        assert_eq!(err, CtPolicyError::RevokedSpki { sha256: spki_digest });
    }

    #[test]
    fn malformed_sct_extension_fails_closed() {
        let key = KeyPair::generate().unwrap();
        let mut params = CertificateParams::new(vec!["api.cmux.dev".to_owned()]).unwrap();
        params.custom_extensions.push(CustomExtension::from_oid_content(
            &[1, 3, 6, 1, 4, 1, 11129, 2, 4, 2],
            der_octet_string(&[0x00, 0x10, 0x00]), // claims 16 bytes, has 1
        ));
        let cert = params.self_signed(&key).unwrap().der().clone();
        assert!(matches!(
            verify_public_pki_policy("api.cmux.dev", &cert, &[]),
            Err(CtPolicyError::MalformedSctList(_))
        ));
    }
}
