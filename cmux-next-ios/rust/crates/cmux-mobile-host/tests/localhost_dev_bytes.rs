//! RFD 0088 slice 3a: what an hour of a web dev build seen on a phone costs on the
//! link when the phone's own browser renders it through the `localhost` tunnel.
//!
//! The target in the RFD is about 0.05 GB an hour (page loads plus HMR deltas), against
//! 0.5 to 1.8 GB an hour for the same screen sent as video.
//!
//! The test runs the real `localhost` service (`cmux_mobile_host::localhost::serve`) on
//! the Mac end of a real link, over an in-memory pipe whose bytes are counted at the
//! Mac end in both directions: every frame header, channel open and close, keep-alive
//! ping and payload byte the link writes. The phone end plays Safari: one channel per
//! TCP connection, as the iPhone's SOCKS tunnel opens them, a keep-alive connection
//! per burst, request headers of Safari's size. The far end is a fake Vite dev server
//! on the Mac's loopback that answers with Vite's dev headers: no compression (Vite's
//! dev server sends JavaScript uncompressed), ETags with 304s, optimized deps cached
//! as immutable, an HMR WebSocket that pushes one update per edit.
//!
//! An hour of work is the events of an hour, played as fast as they go (wall time is
//! not what is measured): cold loads, warm reloads and one edit every 30 s. Two apps
//! (a create-vite React starter and a mid-size app) and two reload habits (deps cached,
//! the browser's normal case, and every reload cold, the worst case). Sizes are
//! inferred from a React 19 create-vite dev build and stated in `App`.
//!
//! The link bytes are measured. What the transport adds under them (WireGuard and its
//! inner TCP headers and ACKs, or DTLS and SCTP) is not on this pipe; it is added as a
//! stated allowance, `TRANSPORT_ALLOWANCE`, so the printed wire number is a bound.

use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll};

use bytes::Bytes;
use cmux_mobile_link::{Channel, ChannelEvent, Link, LinkConfig, Role};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::{TcpListener, TcpStream};

/// The RFD's target for the port tunnel.
const TARGET_GB_PER_HOUR: f64 = 0.05;
/// Transport bytes per link byte, beyond the link's own framing: about 100 bytes of
/// WireGuard, UDP, IP and inner TCP headers per 1,200-byte segment, plus an ACK every
/// second segment (inferred, not measured on this pipe).
const TRANSPORT_ALLOWANCE: f64 = 0.12;
/// Safari's request headers for a module on a dev server (a typical capture: about 520 bytes).
const SAFARI_HEADERS: &str = "Host: localhost:5173\r\n\
Accept: */*\r\n\
Sec-Fetch-Site: same-origin\r\n\
Sec-Fetch-Mode: cors\r\n\
Sec-Fetch-Dest: script\r\n\
Accept-Language: en-US,en;q=0.9\r\n\
User-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1\r\n\
Referer: http://localhost:5173/\r\n\
Accept-Encoding: gzip, deflate\r\n\
Connection: keep-alive\r\n\
Origin: http://localhost:5173\r\n";
/// Connections Safari opens to one host.
const CONNECTIONS: usize = 6;

/// One file the dev server serves.
#[derive(Clone)]
struct Module {
    path: String,
    bytes: usize,
    /// An optimized dep (`/node_modules/.vite/deps/...`): `Cache-Control: max-age=31536000,immutable`,
    /// so a warm reload does not ask for it at all. Everything else is `no-cache` and revalidated.
    immutable: bool,
}

/// An app as its dev server serves it.
struct App {
    name: &'static str,
    modules: Vec<Module>,
    /// The transformed module an edit changes, fetched again after each HMR update.
    edited_bytes: usize,
}

fn module(path: impl Into<String>, bytes: usize, immutable: bool) -> Module {
    Module { path: path.into(), bytes, immutable }
}

/// A create-vite React (TypeScript) starter in dev, React 19 (inferred sizes, uncompressed).
fn starter() -> App {
    App {
        name: "create-vite react starter",
        modules: vec![
            module("/", 650, false),
            module("/@vite/client", 36_000, false),
            module("/@react-refresh", 16_000, false),
            module("/node_modules/vite/dist/client/env.mjs", 1_200, false),
            module("/src/main.tsx", 1_600, false),
            module("/src/App.tsx", 4_200, false),
            module("/src/index.css", 2_100, false),
            module("/src/App.css", 1_100, false),
            module("/src/assets/react.svg", 4_100, false),
            module("/vite.svg", 1_500, false),
            module("/node_modules/.vite/deps/react.js", 62_000, true),
            module("/node_modules/.vite/deps/react-dom_client.js", 1_020_000, true),
            module("/node_modules/.vite/deps/react_jsx-dev-runtime.js", 11_000, true),
            module("/node_modules/.vite/deps/chunk-react.js", 48_000, true),
        ],
        edited_bytes: 4_200,
    }
}

/// A mid-size app in dev: 20 optimized dep chunks (2.5 MB) and 180 source modules (5 KB each).
fn mid_size() -> App {
    let mut modules = vec![
        module("/", 900, false),
        module("/@vite/client", 36_000, false),
        module("/@react-refresh", 16_000, false),
    ];
    for index in 0..20 {
        modules.push(module(format!("/node_modules/.vite/deps/dep-{index}.js"), 125_000, true));
    }
    for index in 0..180 {
        modules.push(module(format!("/src/module-{index}.tsx"), 5_000, false));
    }
    App { name: "mid-size app", modules, edited_bytes: 5_000 }
}

/// An hour of looking at the dev build on the phone.
struct Hour {
    name: &'static str,
    cold_loads: usize,
    /// Reloads with the browser cache warm: deps not asked for, sources revalidated (304).
    warm_reloads: usize,
    /// One edit every 30 s.
    edits: usize,
}

const CACHED: Hour = Hour { name: "deps cached", cold_loads: 2, warm_reloads: 10, edits: 120 };
const ALL_COLD: Hour = Hour { name: "every reload cold", cold_loads: 12, warm_reloads: 0, edits: 120 };

/// A stream whose bytes are counted in each direction.
struct Counted<S> {
    inner: S,
    read: Arc<AtomicU64>,
    written: Arc<AtomicU64>,
}

impl<S: AsyncRead + Unpin> AsyncRead for Counted<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        let polled = Pin::new(&mut self.inner).poll_read(cx, buf);
        let read = buf.filled().len() - before;
        self.read.fetch_add(read as u64, Ordering::Relaxed);
        polled
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Counted<S> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        let polled = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(count)) = &polled {
            self.written.fetch_add(*count as u64, Ordering::Relaxed);
        }
        polled
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Vite's dev response headers for one file.
fn response_head(status: &str, content_type: &str, cache: &str, etag: &str, length: usize) -> String {
    format!(
        "HTTP/1.1 {status}\r\nAccess-Control-Allow-Origin: *\r\nContent-Type: {content_type}\r\n\
Cache-Control: {cache}\r\nEtag: W/\"{etag}\"\r\nDate: Sun, 29 Nov 2026 06:00:00 GMT\r\n\
Connection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: {length}\r\n\r\n"
    )
}

/// Reads one request's head (up to the blank line); `None` when the connection ends.
async fn read_head(stream: &mut TcpStream, pending: &mut Vec<u8>) -> Option<String> {
    loop {
        if let Some(end) = pending.windows(4).position(|window| window == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&pending[..end]).into_owned();
            pending.drain(..end + 4);
            return Some(head);
        }
        let mut buffer = [0u8; 4096];
        match stream.read(&mut buffer).await {
            Ok(0) | Err(_) => return None,
            Ok(count) => pending.extend_from_slice(&buffer[..count]),
        }
    }
}

/// A WebSocket text frame from the server (unmasked), as Vite's HMR server sends it.
fn ws_text(payload: &[u8]) -> Vec<u8> {
    let mut frame = vec![0x81];
    if payload.len() < 126 {
        frame.push(payload.len() as u8);
    } else {
        frame.push(126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    }
    frame.extend_from_slice(payload);
    frame
}

/// The fake Vite dev server: files by path with their sizes, 304 on a matching ETag, and an
/// HMR WebSocket that sends one update for each byte the test writes to `edits`.
async fn dev_server(
    app: Arc<Vec<Module>>,
    edited_bytes: usize,
    edits: tokio::sync::broadcast::Sender<u64>,
) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else { return };
            let app = Arc::clone(&app);
            let mut edits = edits.subscribe();
            tokio::spawn(async move {
                let mut pending = Vec::new();
                while let Some(head) = read_head(&mut stream, &mut pending).await {
                    let path = head.split(' ').nth(1).unwrap_or("/").to_owned();
                    if head.contains("Upgrade: websocket") {
                        let accept = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\
Connection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Protocol: vite-hmr\r\n\r\n";
                        stream.write_all(accept.as_bytes()).await.unwrap();
                        stream.write_all(&ws_text(br#"{"type":"connected"}"#)).await.unwrap();
                        while let Ok(stamp) = edits.recv().await {
                            let update = format!(
                                r#"{{"type":"update","updates":[{{"type":"js-update","timestamp":{stamp},"path":"/src/App.tsx","acceptedPath":"/src/App.tsx","explicitImportRequired":false,"isWithinCircularImport":false}}]}}"#
                            );
                            if stream.write_all(&ws_text(update.as_bytes())).await.is_err() {
                                return;
                            }
                        }
                        return;
                    }
                    let (file, query) = path.split_once('?').unwrap_or((path.as_str(), ""));
                    let (bytes, immutable) = if !query.is_empty() {
                        (edited_bytes, false)
                    } else {
                        match app.iter().find(|module| module.path == file) {
                            Some(module) => (module.bytes, module.immutable),
                            None => (0, false),
                        }
                    };
                    let etag = format!("{bytes:x}-{query}");
                    let cache = if immutable { "max-age=31536000,immutable" } else { "no-cache" };
                    let kind = if file == "/" { "text/html" } else { "text/javascript" };
                    if head.contains(&format!("If-None-Match: W/\"{etag}\"")) {
                        let reply = response_head("304 Not Modified", kind, cache, &etag, 0);
                        stream.write_all(reply.as_bytes()).await.unwrap();
                    } else {
                        let reply = response_head("200 OK", kind, cache, &etag, bytes);
                        stream.write_all(reply.as_bytes()).await.unwrap();
                        stream.write_all(&vec![b'x'; bytes]).await.unwrap();
                    }
                }
            });
        }
    });
    port
}

/// Sends one request on a tunnelled connection and reads its whole response; the body's length.
async fn fetch(channel: &mut Channel, path: &str, etag: Option<&str>) -> usize {
    let revalidate = etag.map(|etag| format!("If-None-Match: W/\"{etag}\"\r\n")).unwrap_or_default();
    let request = format!("GET {path} HTTP/1.1\r\n{SAFARI_HEADERS}{revalidate}\r\n");
    channel.send(Bytes::from(request)).await.unwrap();
    let mut reply = Vec::new();
    loop {
        if let Some(end) = reply.windows(4).position(|window| window == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&reply[..end]).to_lowercase();
            let length: usize = head
                .lines()
                .find_map(|line| line.strip_prefix("content-length: "))
                .and_then(|value| value.trim().parse().ok())
                .unwrap_or(0);
            if reply.len() >= end + 4 + length {
                return length;
            }
        }
        match channel.recv().await {
            Some(ChannelEvent::Data(bytes)) => reply.extend_from_slice(&bytes),
            other => panic!("the tunnelled connection ended early on {path}: {other:?}"),
        }
    }
}

/// Requests `paths` the way a page load does: spread over Safari's connections, each a
/// channel opened for the burst and closed after it (Vite's keep-alive is 5 s).
async fn burst(link: &Link, port: u16, paths: Vec<(String, Option<String>)>) -> usize {
    let mut lanes: Vec<Vec<(String, Option<String>)>> = vec![Vec::new(); CONNECTIONS];
    for (index, request) in paths.into_iter().enumerate() {
        lanes[index % CONNECTIONS].push(request);
    }
    let mut body = 0;
    let fetches = lanes.into_iter().filter(|lane| !lane.is_empty()).map(|lane| async move {
        let mut channel =
            link.open("localhost", serde_json::json!({"port": port.to_string()})).await.unwrap();
        let mut body = 0;
        for (path, etag) in lane {
            body += fetch(&mut channel, &path, etag.as_deref()).await;
        }
        channel.close("done", "").await;
        body
    });
    for done in futures_util::future::join_all(fetches).await {
        body += done;
    }
    body
}

struct Measured {
    link_bytes: u64,
    body_bytes: usize,
}

/// Plays `hour` of `app` through the tunnel and counts the link's bytes at the Mac end.
async fn play(app: &App, hour: &Hour) -> Measured {
    let (phone_end, mac_end) = tokio::io::duplex(256 * 1024);
    let (read, written) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU64::new(0)));
    let counted = Counted { inner: mac_end, read: Arc::clone(&read), written: Arc::clone(&written) };
    let phone = Link::new(phone_end, Role::Phone, LinkConfig::default(), None);
    let mac = Arc::new(Link::new(counted, Role::Mac, LinkConfig::default(), None));
    // The Mac end: every channel is the `localhost` service, as services.rs dispatches it.
    let serving = Arc::clone(&mac);
    tokio::spawn(async move {
        while let Some(incoming) = serving.accept().await {
            assert_eq!(incoming.service, "localhost");
            tokio::spawn(async move {
                let (sender, receiver) = incoming.channel.split();
                let _ = cmux_mobile_host::localhost::serve(
                    std::path::Path::new("/nonexistent-daemon.sock"),
                    &incoming.args,
                    &sender,
                    receiver,
                )
                .await;
                sender.close("eof", "").await;
            });
        }
    });

    let (edits, _) = tokio::sync::broadcast::channel(16);
    let port = dev_server(Arc::new(app.modules.clone()), app.edited_bytes, edits.clone()).await;
    let etag = |module: &Module| format!("{:x}-", module.bytes);
    let every =
        |modules: &[Module]| modules.iter().map(|module| (module.path.clone(), None)).collect::<Vec<_>>();
    let mut body_bytes = 0;

    // The HMR socket stays open for the hour.
    let mut hmr = phone.open("localhost", serde_json::json!({"port": port.to_string()})).await.unwrap();
    let upgrade = format!(
        "GET /?token=Xq3vB0sNb2c HTTP/1.1\r\n{SAFARI_HEADERS}Upgrade: websocket\r\nConnection: Upgrade\r\n\
Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Protocol: vite-hmr\r\n\r\n"
    );
    hmr.send(Bytes::from(upgrade)).await.unwrap();
    let mut greeted = Vec::new();
    while !greeted.ends_with(br#""connected"}"#) {
        match hmr.recv().await {
            Some(ChannelEvent::Data(bytes)) => greeted.extend_from_slice(&bytes),
            other => panic!("the HMR socket ended early: {other:?}"),
        }
    }

    for _ in 0..hour.cold_loads {
        body_bytes += burst(&phone, port, every(&app.modules)).await;
    }
    for _ in 0..hour.warm_reloads {
        let revalidated = app
            .modules
            .iter()
            .filter(|module| !module.immutable)
            .map(|module| (module.path.clone(), Some(etag(module))))
            .collect();
        body_bytes += burst(&phone, port, revalidated).await;
    }
    for edit in 0..hour.edits {
        let stamp = 1_764_396_000_000 + edit as u64 * 30_000;
        edits.send(stamp).unwrap();
        let mut update = Vec::new();
        while !update.ends_with(b"}]}") {
            match hmr.recv().await {
                Some(ChannelEvent::Data(bytes)) => update.extend_from_slice(&bytes),
                other => panic!("the HMR socket ended early: {other:?}"),
            }
        }
        body_bytes += burst(&phone, port, vec![(format!("/src/App.tsx?t={stamp}"), None)]).await;
    }
    hmr.close("done", "").await;
    // Let the last closes cross before reading the counters.
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    Measured { link_bytes: read.load(Ordering::Relaxed) + written.load(Ordering::Relaxed), body_bytes }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_hour_of_a_web_dev_build_through_the_tunnel_is_under_the_rfd_target() {
    let mut cached = Vec::new();
    for app in [starter(), mid_size()] {
        for hour in [&CACHED, &ALL_COLD] {
            let measured = play(&app, hour).await;
            let link_gb = measured.link_bytes as f64 / 1e9;
            let wire_gb = link_gb * (1.0 + TRANSPORT_ALLOWANCE);
            let overhead = measured.link_bytes as f64 / measured.body_bytes.max(1) as f64 - 1.0;
            let kbit_s = measured.link_bytes as f64 * 8.0 / 3600.0 / 1000.0;
            println!(
                "rfd0088-3a app={:?} hour={:?} cold={} warm={} edits={} body_bytes={} link_bytes={} \
headers_and_framing={:.1}% link_gb_per_hour={:.4} wire_gb_per_hour<={:.4} avg_kbit_s={:.1} target_gb_per_hour={}",
                app.name,
                hour.name,
                hour.cold_loads,
                hour.warm_reloads,
                hour.edits,
                measured.body_bytes,
                measured.link_bytes,
                overhead * 100.0,
                link_gb,
                wire_gb,
                kbit_s,
                TARGET_GB_PER_HOUR,
            );
            // The tunnel adds headers, frames and opens, not copies: a body crosses once.
            assert!(
                measured.link_bytes as f64 >= measured.body_bytes as f64,
                "fewer link bytes than bodies: {} < {}",
                measured.link_bytes,
                measured.body_bytes
            );
            if hour.name == CACHED.name {
                cached.push((app.name, wire_gb));
            }
        }
    }
    // The browser's normal case is under the RFD's target with the transport allowance.
    for (app, wire_gb) in cached {
        assert!(wire_gb < TARGET_GB_PER_HOUR, "{app}: {wire_gb:.4} GB/h over {TARGET_GB_PER_HOUR}");
    }
}
