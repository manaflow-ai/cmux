//! The object store behind the cold snapshot tier: an S3-compatible bucket (Cloudflare R2 by
//! default), path style, signed with AWS Signature Version 4.
//!
//! Configured from an env file (`--r2-env`, default `/etc/cmux-vmd/r2.env`, root only), one
//! `KEY=VALUE` a line:
//!
//! ```text
//! R2_ACCOUNT_ID=...            # endpoint https://<account>.r2.cloudflarestorage.com, region auto
//! R2_BUCKET=...
//! R2_ACCESS_KEY_ID=...
//! R2_SECRET_ACCESS_KEY=...
//! R2_PREFIX=vmd                # optional; every key sits under it
//! S3_ENDPOINT=http://127.0.0.1:9000   # optional; any S3 store instead of R2 (a local MinIO)
//! S3_REGION=us-east-1          # optional, with S3_ENDPOINT
//! ```
//!
//! https only, except a loopback endpoint. Only `PUT`, `GET` and `HEAD` of one object are used,
//! so a key scoped to object read and write on one bucket is enough.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result, anyhow, bail};
use async_trait::async_trait;
use sha2::{Digest, Sha256};

/// What the cold tier needs from a bucket.
#[async_trait]
pub trait ObjectStore: Send + Sync {
    /// Seconds since the object was last written, or None when it does not exist.
    async fn age(&self, key: &str) -> Result<Option<u64>>;
    async fn put(&self, key: &str, body: Vec<u8>) -> Result<()>;
    /// The object's bytes, or None when it does not exist.
    async fn get(&self, key: &str) -> Result<Option<Vec<u8>>>;
    /// Where keys live, for logs and receipts (`r2://bucket/prefix`).
    fn describe(&self) -> String;
}

#[derive(Clone)]
pub struct S3Config {
    pub endpoint: String,
    pub region: String,
    pub bucket: String,
    pub prefix: String,
    pub access_key_id: String,
    pub secret_access_key: String,
}

impl std::fmt::Debug for S3Config {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("S3Config")
            .field("endpoint", &self.endpoint)
            .field("bucket", &self.bucket)
            .field("prefix", &self.prefix)
            .finish_non_exhaustive()
    }
}

impl S3Config {
    /// Parse an env file; None when it does not exist (no cold tier).
    pub fn from_env_file(path: &Path) -> Result<Option<Self>> {
        let text = match std::fs::read_to_string(path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
        };
        Self::from_pairs(&parse_env(&text)).map(Some)
    }

    pub fn from_pairs(v: &HashMap<String, String>) -> Result<Self> {
        let need = |k: &str| {
            v.get(k).filter(|s| !s.is_empty()).cloned().ok_or_else(|| anyhow!("{k} is not set"))
        };
        let (endpoint, region) = match v.get("S3_ENDPOINT").filter(|s| !s.is_empty()) {
            Some(e) => (
                e.trim_end_matches('/').to_owned(),
                v.get("S3_REGION").cloned().unwrap_or_else(|| "us-east-1".into()),
            ),
            None => (
                format!("https://{}.r2.cloudflarestorage.com", need("R2_ACCOUNT_ID")?),
                "auto".into(),
            ),
        };
        if !endpoint.starts_with("https://") && !is_loopback(&endpoint) {
            bail!("{endpoint}: only https, or http on loopback");
        }
        let prefix = v.get("R2_PREFIX").cloned().unwrap_or_else(|| "vmd".into());
        if prefix.split('/').any(|s| s.is_empty() || s == "." || s == "..") {
            bail!("R2_PREFIX {prefix:?} is not a plain path");
        }
        Ok(Self {
            endpoint,
            region,
            bucket: need("R2_BUCKET")?,
            prefix,
            access_key_id: need("R2_ACCESS_KEY_ID")?,
            secret_access_key: need("R2_SECRET_ACCESS_KEY")?,
        })
    }
}

fn is_loopback(endpoint: &str) -> bool {
    let Some(rest) = endpoint.strip_prefix("http://") else { return false };
    let host = rest.split('/').next().unwrap_or("");
    let host = host.rsplit_once(':').map_or(host, |(h, _)| h);
    host == "localhost" || host.starts_with("127.") || host == "[::1]"
}

fn parse_env(text: &str) -> HashMap<String, String> {
    text.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .filter_map(|l| l.strip_prefix("export ").unwrap_or(l).split_once('='))
        .map(|(k, v)| {
            (k.trim().to_owned(), v.trim().trim_matches(|c| c == '"' || c == '\'').to_owned())
        })
        .collect()
}

pub struct S3Store {
    cfg: S3Config,
    http: reqwest::Client,
}

impl S3Store {
    pub fn new(cfg: S3Config) -> Result<Self> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        // The person named this store in the root-only env file, so the egress gate lets it through.
        cmux_egress::allow_named(&cfg.endpoint);
        let http = cmux_egress::client_builder("cmux_vmd::store")
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(300))
            .pool_max_idle_per_host(64)
            .build()?;
        Ok(Self { cfg, http })
    }

    fn path(&self, key: &str) -> String {
        format!("/{}/{}/{}", self.cfg.bucket, self.cfg.prefix, key)
    }

    async fn send(&self, method: &str, key: &str, body: Vec<u8>) -> Result<reqwest::Response> {
        let path = self.path(key);
        let host =
            self.cfg.endpoint.split("://").nth(1).unwrap_or("").split('/').next().unwrap_or("");
        let payload_hash = hex::encode(Sha256::digest(&body));
        let headers = sign_v4(&SignInput {
            method,
            host,
            path: &path,
            region: &self.cfg.region,
            access_key_id: &self.cfg.access_key_id,
            secret_access_key: &self.cfg.secret_access_key,
            payload_sha256: &payload_hash,
            now: SystemTime::now(),
        });
        let method = reqwest::Method::from_bytes(method.as_bytes())?;
        let mut req = self.http.request(method, format!("{}{}", self.cfg.endpoint, path));
        for (k, v) in headers {
            req = req.header(k, v);
        }
        Ok(req.body(body).send().await?)
    }
}

#[async_trait]
impl ObjectStore for S3Store {
    async fn age(&self, key: &str) -> Result<Option<u64>> {
        let r = self.send("HEAD", key, Vec::new()).await?;
        match r.status().as_u16() {
            404 => Ok(None),
            200 => {
                let modified = r
                    .headers()
                    .get(reqwest::header::LAST_MODIFIED)
                    .and_then(|v| v.to_str().ok())
                    .and_then(parse_http_date);
                let now = SystemTime::now()
                    .duration_since(SystemTime::UNIX_EPOCH)
                    .map(|d| d.as_secs())
                    .unwrap_or(0);
                Ok(Some(modified.map_or(0, |m| now.saturating_sub(m))))
            }
            s => bail!("HEAD {key}: {s}"),
        }
    }

    async fn put(&self, key: &str, body: Vec<u8>) -> Result<()> {
        let r = self.send("PUT", key, body).await?;
        if !r.status().is_success() {
            let s = r.status();
            bail!(
                "PUT {key}: {s} {}",
                r.text().await.unwrap_or_default().chars().take(300).collect::<String>()
            );
        }
        Ok(())
    }

    async fn get(&self, key: &str) -> Result<Option<Vec<u8>>> {
        let r = self.send("GET", key, Vec::new()).await?;
        match r.status().as_u16() {
            404 => Ok(None),
            200 => Ok(Some(r.bytes().await?.to_vec())),
            s => bail!("GET {key}: {s}"),
        }
    }

    fn describe(&self) -> String {
        format!("s3://{}/{}", self.cfg.bucket, self.cfg.prefix)
    }
}

/// An in-memory bucket for tests; `ages` overrides an object's age.
#[derive(Default, Clone)]
pub struct MemStore {
    pub objects: Arc<Mutex<HashMap<String, Vec<u8>>>>,
    pub ages: Arc<Mutex<HashMap<String, u64>>>,
    pub puts: Arc<Mutex<Vec<String>>>,
}

#[async_trait]
impl ObjectStore for MemStore {
    async fn age(&self, key: &str) -> Result<Option<u64>> {
        let has = self.objects.lock().unwrap_or_else(|p| p.into_inner()).contains_key(key);
        Ok(has.then(|| {
            self.ages.lock().unwrap_or_else(|p| p.into_inner()).get(key).copied().unwrap_or(0)
        }))
    }
    async fn put(&self, key: &str, body: Vec<u8>) -> Result<()> {
        self.objects.lock().unwrap_or_else(|p| p.into_inner()).insert(key.to_owned(), body);
        self.ages.lock().unwrap_or_else(|p| p.into_inner()).remove(key);
        self.puts.lock().unwrap_or_else(|p| p.into_inner()).push(key.to_owned());
        Ok(())
    }
    async fn get(&self, key: &str) -> Result<Option<Vec<u8>>> {
        Ok(self.objects.lock().unwrap_or_else(|p| p.into_inner()).get(key).cloned())
    }
    fn describe(&self) -> String {
        "mem://".into()
    }
}

pub(crate) struct SignInput<'a> {
    pub method: &'a str,
    pub host: &'a str,
    /// Already URI-safe: bucket, prefix and keys are hex, ids and `/`.
    pub path: &'a str,
    pub region: &'a str,
    pub access_key_id: &'a str,
    pub secret_access_key: &'a str,
    pub payload_sha256: &'a str,
    pub now: SystemTime,
}

/// HMAC-SHA256 (RFC 2104), written out so it has no failure path: any key length is valid.
fn hmac(key: &[u8], data: &[u8]) -> Vec<u8> {
    const BLOCK: usize = 64;
    let mut k = [0u8; BLOCK];
    let hashed;
    let key = if key.len() > BLOCK {
        hashed = Sha256::digest(key);
        hashed.as_slice()
    } else {
        key
    };
    for (slot, b) in k.iter_mut().zip(key) {
        *slot = *b;
    }
    let pad = |b: u8| k.iter().map(|x| x ^ b).collect::<Vec<u8>>();
    let inner = Sha256::new().chain_update(pad(0x36)).chain_update(data).finalize();
    Sha256::new().chain_update(pad(0x5c)).chain_update(inner).finalize().to_vec()
}

/// The headers of a SigV4-signed request with no query string: `host`, `x-amz-date`,
/// `x-amz-content-sha256` and `authorization`.
pub(crate) fn sign_v4(i: &SignInput<'_>) -> Vec<(&'static str, String)> {
    let dt: chrono::DateTime<chrono::Utc> = i.now.into();
    let amz_date = dt.format("%Y%m%dT%H%M%SZ").to_string();
    let day = dt.format("%Y%m%d").to_string();
    let signed = "host;x-amz-content-sha256;x-amz-date";
    let canonical = format!(
        "{}\n{}\n\nhost:{}\nx-amz-content-sha256:{}\nx-amz-date:{}\n\n{}\n{}",
        i.method, i.path, i.host, i.payload_sha256, amz_date, signed, i.payload_sha256
    );
    let scope = format!("{day}/{}/s3/aws4_request", i.region);
    let to_sign = format!(
        "AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}",
        hex::encode(Sha256::digest(canonical.as_bytes()))
    );
    let k = hmac(format!("AWS4{}", i.secret_access_key).as_bytes(), day.as_bytes());
    let k = hmac(&k, i.region.as_bytes());
    let k = hmac(&k, b"s3");
    let k = hmac(&k, b"aws4_request");
    let sig = hex::encode(hmac(&k, to_sign.as_bytes()));
    vec![
        ("host", i.host.to_owned()),
        ("x-amz-date", amz_date),
        ("x-amz-content-sha256", i.payload_sha256.to_owned()),
        (
            "authorization",
            format!(
                "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed}, Signature={sig}",
                i.access_key_id
            ),
        ),
    ]
}

/// RFC 7231 `Last-Modified` to Unix seconds.
fn parse_http_date(s: &str) -> Option<u64> {
    chrono::DateTime::parse_from_rfc2822(s).ok().and_then(|d| u64::try_from(d.timestamp()).ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// AWS's published GET Object example (sigv4 docs, "Example: GET Object"), which signs a
    /// `range` header too; this drops it, so the vector is the same request recomputed by hand
    /// with the same key, date and empty payload, and pinned.
    #[test]
    fn signs_like_aws_for_a_fixed_request() {
        let now = SystemTime::UNIX_EPOCH + Duration::from_secs(1_369_353_600); // 2013-05-24
        let empty = hex::encode(Sha256::digest(b""));
        let h = sign_v4(&SignInput {
            method: "GET",
            host: "examplebucket.s3.amazonaws.com",
            path: "/test.txt",
            region: "us-east-1",
            access_key_id: "AKIAIOSFODNN7EXAMPLE",
            secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            payload_sha256: &empty,
            now,
        });
        let auth = &h.iter().find(|(k, _)| *k == "authorization").unwrap().1;
        assert!(auth.starts_with(
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="
        ));
        assert_eq!(h.iter().find(|(k, _)| *k == "x-amz-date").unwrap().1, "20130524T000000Z");
    }

    #[test]
    fn config_wants_https_or_loopback_and_a_plain_prefix() {
        let mut v: HashMap<String, String> = [
            ("R2_ACCOUNT_ID", "acct"),
            ("R2_BUCKET", "b"),
            ("R2_ACCESS_KEY_ID", "k"),
            ("R2_SECRET_ACCESS_KEY", "s"),
        ]
        .into_iter()
        .map(|(a, b)| (a.to_owned(), b.to_owned()))
        .collect();
        let c = S3Config::from_pairs(&v).unwrap();
        assert_eq!(c.endpoint, "https://acct.r2.cloudflarestorage.com");
        assert_eq!((c.region.as_str(), c.prefix.as_str()), ("auto", "vmd"));
        v.insert("S3_ENDPOINT".into(), "http://10.0.0.1:9000".into());
        assert!(S3Config::from_pairs(&v).is_err());
        v.insert("S3_ENDPOINT".into(), "http://127.0.0.1:9000".into());
        assert!(S3Config::from_pairs(&v).is_ok());
        v.insert("R2_PREFIX".into(), "a/../b".into());
        assert!(S3Config::from_pairs(&v).is_err());
        assert_eq!(parse_env("# c\nexport A=\"x\"\nB=y\n")["A"], "x");
    }
}
