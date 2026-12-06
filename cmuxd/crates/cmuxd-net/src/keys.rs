use crate::transport::{NetError, PeerIdentity};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// Cipher suite used for all `cmuxd` v2 encrypted remote links.
pub const NOISE_PATTERN: &str = "Noise_XX_25519_ChaChaPoly_BLAKE2s";

/// Static X25519 identity keypair for a `cmuxd` host or remote client.
#[derive(Clone)]
pub struct StaticKeypair {
    pub private: Vec<u8>,
    pub public: Vec<u8>,
}

impl StaticKeypair {
    pub fn generate() -> Result<Self, NetError> {
        let params: snow::params::NoiseParams = NOISE_PATTERN
            .parse()
            .map_err(|e: snow::Error| NetError::Handshake(e.to_string()))?;
        let kp = snow::Builder::new(params)
            .generate_keypair()
            .map_err(|e| NetError::Handshake(e.to_string()))?;
        Ok(Self {
            private: kp.private,
            public: kp.public,
        })
    }

    pub fn fingerprint(&self) -> String {
        key_fingerprint(&self.public)
    }

    pub fn public_b64(&self) -> String {
        B64.encode(&self.public)
    }

    pub fn private_b64(&self) -> String {
        B64.encode(&self.private)
    }

    /// Decode a base64-encoded 32-byte X25519 static public key.
    pub fn decode_public_b64(encoded: &str) -> Result<Vec<u8>, NetError> {
        let bytes = B64
            .decode(encoded.trim())
            .map_err(|e| NetError::Codec(format!("invalid base64 public key: {e}")))?;
        if bytes.len() != 32 {
            return Err(NetError::Codec(format!(
                "expected 32-byte X25519 public key, got {}",
                bytes.len()
            )));
        }
        Ok(bytes)
    }

    /// Load a static X25519 keypair JSON file from disk, or generate and save one if missing.
    pub fn load_or_create(path: &std::path::Path) -> Result<Self, NetError> {
        if path.is_file() {
            let raw = std::fs::read_to_string(path)?;
            let val: serde_json::Value =
                serde_json::from_str(&raw).map_err(|e| NetError::Codec(e.to_string()))?;
            let priv_b64 = val
                .get("private_b64")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| NetError::Codec("missing private_b64 in key file".into()))?;
            let pub_b64 = val
                .get("public_b64")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| NetError::Codec("missing public_b64 in key file".into()))?;
            let private = B64
                .decode(priv_b64.trim())
                .map_err(|e| NetError::Codec(format!("invalid private_b64: {e}")))?;
            let public = Self::decode_public_b64(pub_b64)?;
            return Ok(Self { private, public });
        }

        let kp = Self::generate()?;
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent)?;
        }
        let doc = serde_json::json!({
            "pattern": NOISE_PATTERN,
            "public_b64": kp.public_b64(),
            "private_b64": kp.private_b64(),
            "fingerprint": kp.fingerprint(),
        });
        std::fs::write(
            path,
            serde_json::to_string_pretty(&doc).map_err(|e| NetError::Codec(e.to_string()))?,
        )?;
        Ok(kp)
    }
}

/// Derive a deterministic hex SHA-256 fingerprint for a static X25519 public key.
pub fn key_fingerprint(public_key: &[u8]) -> String {
    let digest = Sha256::digest(public_key);
    let mut hex = String::with_capacity(64);
    for b in digest {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}

/// Key-lock peer authentication store verifying remote Noise static public keys.
#[derive(Debug, Default, Clone)]
pub struct PeerAuthStore {
    trusted: BTreeMap<Vec<u8>, String>,
}

impl PeerAuthStore {
    pub fn new() -> Self {
        Self::default()
    }

    /// Pin a remote peer's static public key under a human-readable label.
    pub fn allow_peer(&mut self, public_key: Vec<u8>, label: impl Into<String>) {
        self.trusted.insert(public_key, label.into());
    }

    /// Verify that `remote_static` matches a pinned peer in this store.
    pub fn verify_peer(&self, remote_static: &[u8]) -> Result<PeerIdentity, NetError> {
        let fp = key_fingerprint(remote_static);
        let Some(label) = self.trusted.get(remote_static) else {
            return Err(NetError::UntrustedPeer { fingerprint: fp });
        };
        Ok(PeerIdentity::NoisePeer {
            fingerprint: fp,
            label: Some(label.clone()),
        })
    }

    pub fn len(&self) -> usize {
        self.trusted.len()
    }

    pub fn is_empty(&self) -> bool {
        self.trusted.is_empty()
    }
}
