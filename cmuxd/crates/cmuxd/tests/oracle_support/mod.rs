//! Reusable v12 mixed-frame client, daemon spawner (`cmuxd` & `cmux-tui`), GHOSTSNP validator,
//! and real `GhosttyScreen` mirror for Gate 1 differential conformance testing.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as B64;
use flate2::read::DeflateDecoder;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

static NEXT_REQ_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_DIR_ID: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub enum WireFrame {
    Json(Value),
    BinaryOutput {
        stream: u16,
        offset: u64,
        payload: Vec<u8>,
    },
}

pub struct TempDaemonDir {
    pub path: PathBuf,
}

impl TempDaemonDir {
    pub fn new(prefix: &str) -> Self {
        let n = NEXT_DIR_ID.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = PathBuf::from(format!("/tmp/cmuxd-oracle-{prefix}-{pid}-{n}"));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path).expect("create oracle temp dir");
        Self { path }
    }
}

impl Drop for TempDaemonDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

/// Handle to a real spawned v12 daemon (`cmuxd` or `cmux-tui`) started via `server ensure`.
pub struct SpawnedDaemon {
    pub name: String,
    pub socket_path: PathBuf,
    _dir: TempDaemonDir,
}

impl SpawnedDaemon {
    pub fn spawn_binary(name: &str, bin: &Path) -> Self {
        let dir = TempDaemonDir::new(name);
        let state_dir = dir.path.join("state");
        let tmp_dir = dir.path.join("tmp");
        std::fs::create_dir_all(&state_dir).expect("create state dir");
        std::fs::create_dir_all(&tmp_dir).expect("create tmp dir");
        let session = format!(
            "or-{}-{}",
            name,
            NEXT_DIR_ID.fetch_add(1, Ordering::Relaxed)
        );
        let out = Command::new(bin)
            .args(["--session", &session, "--json", "server", "ensure"])
            .env("CMUX_TUI_STATE_DIR", &state_dir)
            .env("CMUXD_STATE_DIR", &state_dir)
            .env("TMPDIR", &tmp_dir)
            .env("CMUX_TUI_RUNTIME_SCOPE", &session)
            .env_remove("CMUXD_SOCKET_PATH")
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .unwrap_or_else(|e| panic!("failed to run {} server ensure: {e}", bin.display()));
        assert!(
            out.status.success(),
            "{name} server ensure failed (status {:?}): stdout={} stderr={}",
            out.status,
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr),
        );
        let stdout = String::from_utf8_lossy(&out.stdout);
        let last_json = stdout
            .lines()
            .rev()
            .find(|l| l.trim_start().starts_with('{'))
            .unwrap_or_else(|| panic!("{name} server ensure emitted no JSON: {stdout}"));
        let val: Value = serde_json::from_str(last_json)
            .unwrap_or_else(|e| panic!("{name} server ensure invalid JSON `{last_json}`: {e}"));
        let sock = val["socket"]
            .as_str()
            .unwrap_or_else(|| panic!("{name} server ensure missing socket: {val}"));
        Self {
            name: name.to_string(),
            socket_path: PathBuf::from(sock),
            _dir: dir,
        }
    }

    pub fn spawn_cmuxd() -> Self {
        let bin = PathBuf::from(env!("CARGO_BIN_EXE_cmuxd"));
        Self::spawn_binary("cmuxd", &bin)
    }

    pub fn spawn_cmux_tui_if_configured() -> Option<Self> {
        let raw = std::env::var("CMUX_ORACLE_TUI_BIN").ok()?;
        let p = PathBuf::from(raw);
        if p.is_file() {
            Some(Self::spawn_binary("cmux-tui", &p))
        } else {
            None
        }
    }

    pub async fn connect(&self) -> V12Client {
        V12Client::connect(&self.socket_path).await
    }

    pub async fn shutdown(&self) {
        if let Ok(mut c) = V12Client::try_connect(&self.socket_path).await {
            let _ = tokio::time::timeout(
                Duration::from_secs(2),
                c.rpc(json!({"cmd": "shutdown-daemon"})),
            )
            .await;
        }
    }
}

impl Drop for SpawnedDaemon {
    fn drop(&mut self) {
        if let Ok(mut sock) = std::os::unix::net::UnixStream::connect(&self.socket_path) {
            use std::io::Write as _;
            let _ = writeln!(sock, r#"{{"id":999999,"cmd":"shutdown-daemon"}}"#);
            let _ = sock.flush();
        }
    }
}

/// Mixed JSON-line + 0xFF binary `attach-frames-v1` v12 socket client.
pub struct V12Client {
    reader: BufReader<tokio::net::unix::OwnedReadHalf>,
    writer: tokio::net::unix::OwnedWriteHalf,
    buffered: VecDeque<WireFrame>,
}

impl V12Client {
    pub async fn connect(path: &Path) -> Self {
        Self::try_connect(path)
            .await
            .unwrap_or_else(|e| panic!("connect to {} failed: {e}", path.display()))
    }

    pub async fn try_connect(path: &Path) -> std::io::Result<Self> {
        let stream = UnixStream::connect(path).await?;
        let (r, w) = stream.into_split();
        Ok(Self {
            reader: BufReader::new(r),
            writer: w,
            buffered: VecDeque::new(),
        })
    }

    pub async fn write_raw_cmd(&mut self, mut cmd: Value) -> u64 {
        let id = NEXT_REQ_ID.fetch_add(1, Ordering::Relaxed);
        cmd.as_object_mut()
            .expect("cmd must be object")
            .insert("id".into(), json!(id));
        let mut line = serde_json::to_string(&cmd).expect("encode cmd");
        line.push('\n');
        self.writer
            .write_all(line.as_bytes())
            .await
            .expect("write cmd");
        self.writer.flush().await.expect("flush cmd");
        id
    }

    pub async fn rpc(&mut self, cmd: Value) -> Value {
        let id = self.write_raw_cmd(cmd).await;
        self.wait_reply(id, Duration::from_secs(10)).await
    }

    pub async fn wait_reply(&mut self, id: u64, timeout: Duration) -> Value {
        let deadline = Instant::now() + timeout;
        loop {
            let rem = deadline.saturating_duration_since(Instant::now());
            assert!(!rem.is_zero(), "timed out waiting for RPC reply id={id}");
            let frame = self
                .read_wire_frame(rem)
                .await
                .unwrap_or_else(|| panic!("EOF/timeout waiting for reply id={id}"));
            match frame {
                WireFrame::Json(v) if v.get("id").and_then(Value::as_u64) == Some(id) => return v,
                other => self.buffered.push_back(other),
            }
        }
    }

    pub fn take_buffered(&mut self) -> Vec<WireFrame> {
        self.buffered.drain(..).collect()
    }

    pub async fn next_frame(&mut self, timeout: Duration) -> Option<WireFrame> {
        if let Some(f) = self.buffered.pop_front() {
            return Some(f);
        }
        self.read_wire_frame(timeout).await
    }

    async fn read_wire_frame(&mut self, timeout: Duration) -> Option<WireFrame> {
        let mut first = [0u8; 1];
        match tokio::time::timeout(timeout, self.reader.read_exact(&mut first)).await {
            Ok(Ok(_)) => {}
            _ => return None,
        }
        if first[0] == 0xFF {
            let mut hdr = [0u8; 15];
            self.reader.read_exact(&mut hdr).await.ok()?;
            assert_eq!(hdr[0], 1, "expected attach-frames-v1 kind=1");
            let stream = u16::from_le_bytes([hdr[1], hdr[2]]);
            let len = u32::from_le_bytes([hdr[3], hdr[4], hdr[5], hdr[6]]) as usize;
            let offset = u64::from_le_bytes([
                hdr[7], hdr[8], hdr[9], hdr[10], hdr[11], hdr[12], hdr[13], hdr[14],
            ]);
            let mut payload = vec![0u8; len];
            self.reader.read_exact(&mut payload).await.ok()?;
            Some(WireFrame::BinaryOutput {
                stream,
                offset,
                payload,
            })
        } else {
            let mut line = vec![first[0]];
            if first[0] != b'\n' {
                self.reader.read_until(b'\n', &mut line).await.ok()?;
            }
            let val: Value = serde_json::from_slice(&line).unwrap_or_else(|e| {
                panic!(
                    "undecodable JSON line `{}`: {e}",
                    String::from_utf8_lossy(&line)
                )
            });
            Some(WireFrame::Json(val))
        }
    }
}

/// Real `GhosttyScreen` client-side mirror driven strictly by wire events.
#[cfg(feature = "ghostty")]
pub struct GhosttyMirror {
    pub screen: cmuxd_term::GhosttyScreen,
    pub cols: u16,
    pub rows: u16,
}

#[cfg(feature = "ghostty")]
impl GhosttyMirror {
    pub fn new(cols: u16, rows: u16) -> Self {
        let screen = cmuxd_term::GhosttyScreen::new(
            cols,
            rows,
            10 * 1024 * 1024,
            cmuxd_term::DefaultColors::default(),
        )
        .expect("init GhosttyScreen mirror");
        Self { screen, cols, rows }
    }

    pub fn apply_replay_event(&mut self, ev: &Value, payload_key: &str) {
        let cols = ev["cols"].as_u64().expect("replay cols") as u16;
        let rows = ev["rows"].as_u64().expect("replay rows") as u16;
        self.screen = cmuxd_term::GhosttyScreen::new(
            cols,
            rows,
            10 * 1024 * 1024,
            cmuxd_term::DefaultColors::default(),
        )
        .expect("reset mirror GhosttyScreen");
        self.cols = cols;
        self.rows = rows;
        let data_b64 = ev[payload_key].as_str().unwrap_or("");
        let bytes = B64.decode(data_b64).expect("decode replay b64");
        use cmuxd_term::TerminalScreen as _;
        if !bytes.is_empty() {
            self.screen.feed(&bytes);
        }
        if let Some(p_b64) = ev.get("pending").and_then(Value::as_str) {
            let p_bytes = B64.decode(p_b64).expect("decode pending b64");
            if !p_bytes.is_empty() {
                self.screen.feed(&p_bytes);
            }
        }
    }

    pub fn apply_wire_frame(&mut self, frame: &WireFrame) {
        use cmuxd_term::TerminalScreen as _;
        match frame {
            WireFrame::BinaryOutput {
                stream,
                offset,
                payload,
            } => {
                assert_eq!(*stream, 0, "unexpected attach-frames-v1 stream {stream}");
                let _ = offset;
                self.screen.feed(payload);
            }
            WireFrame::Json(ev) => match ev.get("event").and_then(Value::as_str) {
                Some("vt-state") => self.apply_replay_event(ev, "data"),
                Some("resized") => self.apply_replay_event(ev, "replay"),
                Some("output") => {
                    if let Some(d) = ev.get("data").and_then(Value::as_str) {
                        let bytes = B64.decode(d).expect("decode output b64");
                        self.screen.feed(&bytes);
                    }
                }
                _ => {}
            },
        }
    }

    pub fn digest(&self) -> cmuxd_term::ScreenDigestData {
        use cmuxd_term::TerminalScreen as _;
        self.screen.screen_digest().expect("mirror screen_digest")
    }

    pub fn active_text(&mut self) -> String {
        use cmuxd_term::TerminalScreen as _;
        self.screen.active_text()
    }
}

/// Validate a GHOSTSNP READY binary payload's 10-byte envelope and record headers.
pub fn validate_ghostsnp_ready(bytes: &[u8]) -> (u16, Vec<u16>) {
    assert!(
        bytes.len() >= 10,
        "GHOSTSNP payload too short: {}",
        bytes.len()
    );
    assert_eq!(&bytes[..8], b"GHOSTSNP", "missing GHOSTSNP magic");
    let version = u16::from_le_bytes([bytes[8], bytes[9]]);
    assert!(version >= 1, "invalid GHOSTSNP version {version}");
    let mut at = 10usize;
    let mut tags = Vec::new();
    while at + 10 <= bytes.len() {
        let tag = u16::from_le_bytes([bytes[at], bytes[at + 1]]);
        let len = u32::from_le_bytes([bytes[at + 2], bytes[at + 3], bytes[at + 4], bytes[at + 5]])
            as usize;
        at += 10;
        assert!(
            at + len <= bytes.len(),
            "truncated GHOSTSNP record tag={tag}"
        );
        tags.push(tag);
        at += len;
    }
    assert_eq!(at, bytes.len(), "trailing bytes in GHOSTSNP READY");
    assert!(
        tags.contains(&1),
        "missing TERMINAL record (tag=1): {tags:?}"
    );
    assert!(tags.contains(&2), "missing SCREEN record (tag=2): {tags:?}");
    assert!(tags.contains(&5), "missing READY record (tag=5): {tags:?}");
    (version, tags)
}

/// Inflate raw RFC 1951 DEFLATE bytes (NO zlib/gzip wrapper — matching Apple COMPRESSION_ZLIB).
pub fn inflate_raw_deflate(compressed: &[u8]) -> Vec<u8> {
    let mut dec = DeflateDecoder::new(compressed);
    let mut out = Vec::new();
    dec.read_to_end(&mut out)
        .expect("raw RFC 1951 DEFLATE inflate failed");
    out
}

/// Parse GHOSTSNP record tags from an inflated history payload (without envelope).
pub fn parse_ghostsnp_history_tags(bytes: &[u8]) -> Vec<u16> {
    let mut at = 0usize;
    let mut tags = Vec::new();
    while at + 10 <= bytes.len() {
        let tag = u16::from_le_bytes([bytes[at], bytes[at + 1]]);
        let len = u32::from_le_bytes([bytes[at + 2], bytes[at + 3], bytes[at + 4], bytes[at + 5]])
            as usize;
        at += 10;
        assert!(
            at + len <= bytes.len(),
            "truncated GHOSTSNP history record tag={tag}"
        );
        tags.push(tag);
        at += len;
    }
    assert_eq!(at, bytes.len(), "trailing bytes in GHOSTSNP history");
    tags
}
