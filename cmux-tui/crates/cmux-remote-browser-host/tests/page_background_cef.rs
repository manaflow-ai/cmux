//! The page's own background in `rb.page` (`background`), against the real
//! CEF host. macOS, on the fleet (scripts/ci/cmux-remote-browser-host-build.sh
//! runs it with CEF_PATH set).
//!
//! The host reads the color from the page's own properties (`<html>`, else
//! `<body>`, else `theme-color`, else the color scheme's canvas), never from
//! the frames: a dark sticky header over a white body, a hero image and a page
//! that scrolls itself never change it, and a page that switches its theme at
//! runtime changes it exactly once. Every `rb.page` of this host carries the
//! `background` key (`null` until the page's first report), which is how a
//! viewer tells it from an older host.
#![cfg(target_os = "macos")]

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

use cmux_rd_core::reassembly::Reassembler;
use cmux_rd_proto::control::Control as RdControl;
use cmux_rd_proto::{
    DatagramHeader, STREAM_CONTROL, STREAM_DATAGRAM, StreamDeframer, encode_stream_frame,
};
use serde_json::{Value, json};

#[path = "common/bundle.rs"]
mod common_bundle;
use common_bundle::bundle;

/// A report line on stderr that shows in a passing run too: libtest captures
/// only the print macros, so the fleet log keeps what each page sent.
macro_rules! report {
    ($($arg:tt)*) => {{
        let _ = writeln!(std::io::stderr(), $($arg)*);
    }};
}

/// How long a page may take to report its first color (a cold CEF start, the
/// page's load and its stylesheets).
const FIRST_WITHIN: Duration = Duration::from_secs(45);

const HTML_BG: &str = r##"<!doctype html><html style="background:#0d1117"><head><title>html</title></head>
<body style="background:#ffffff;color:#eee">html background wins over body</body></html>"##;

const BODY_BG: &str = r##"<!doctype html><html><head><title>body</title></head>
<body style="background-color:rgb(250, 240, 230)">transparent html: the body's color</body></html>"##;

const THEME_ONLY: &str = r##"<!doctype html><html><head><title>theme</title>
<meta name="theme-color" content="#1e2327" media="(min-width: 1px)">
<meta name="theme-color" content="#ff0000"></head>
<body><div style="background:#1e2327;min-height:100vh">no canvas color: the theme-color</div></body></html>"##;

const DARK_SCHEME: &str = r##"<!doctype html><html><head><title>dark</title>
<meta name="color-scheme" content="dark"></head><body>no color: the dark canvas</body></html>"##;

/// No color anywhere and no color scheme: the light canvas.
const PLAIN: &str = r##"<!doctype html><html><head><title>plain</title></head>
<body>no color at all: the light canvas</body></html>"##;

const ALPHA: &str = r##"<!doctype html><html style="background:rgba(0, 0, 0, 0.5)"><head><title>alpha</title></head>
<body>half black over the white canvas</body></html>"##;

/// Light until the test says so (`/switch` answers `dark`), then dark: one change.
const SWITCH: &str = r##"<!doctype html><html><head><title>switch</title>
<style>html{background:#ffffff} html.dark{background:#101418}</style></head>
<body><p>theme switch at runtime</p><script>
setInterval(async () => {
  const r = await fetch('/switch', {cache: 'no-store'});
  if ((await r.text()) === 'dark') document.documentElement.classList.add('dark');
}, 200);
</script></body></html>"##;

/// A real-world-like page: a dark sticky header over a white body, a dark hero image, and
/// a page that keeps scrolling itself and toggling scroll classes on the header and body.
const SCROLL: &str = r##"<!doctype html><html><head><title>scroll</title><style>
body{margin:0;background:#ffffff;font:16px system-ui}
header{position:sticky;top:0;height:64px;background:#111111;color:#fff}
header.shrunk{height:44px}
.hero{display:block;width:100%;height:420px}
p{margin:24px}
</style></head><body>
<header>Site</header>
<img class="hero" src="/hero.svg">
<main id="m"></main>
<script>
const m = document.getElementById('m');
for (let i = 0; i < 300; i++) { const p = document.createElement('p'); p.textContent = 'Paragraph ' + i; m.appendChild(p); }
let down = true;
setInterval(() => {
  window.scrollBy(0, down ? 240 : -240);
  if (window.scrollY + innerHeight >= document.body.scrollHeight - 2) down = false;
  if (window.scrollY <= 0) down = true;
  document.querySelector('header').classList.toggle('shrunk', window.scrollY > 100);
  document.body.classList.toggle('scrolled', window.scrollY > 50);
}, 100);
</script></body></html>"##;

const HERO: &str = r##"<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="420"><defs>
<linearGradient id="g" x1="0" x2="1"><stop offset="0" stop-color="#0b1020"/><stop offset="1" stop-color="#3a1c71"/></linearGradient>
</defs><rect width="1200" height="420" fill="url(#g)"/></svg>"##;

/// A loopback HTTP server for the pages above.
fn serve_pages(dark: Arc<AtomicBool>) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for conn in listener.incoming() {
            let Ok(mut conn) = conn else { continue };
            let dark = dark.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(conn.try_clone().unwrap());
                let mut first = String::new();
                if reader.read_line(&mut first).is_err() {
                    return;
                }
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                }
                let path = first.split_whitespace().nth(1).unwrap_or("/").to_string();
                let (kind, body) = match path.as_str() {
                    "/html" => ("text/html", HTML_BG.to_string()),
                    "/body" => ("text/html", BODY_BG.to_string()),
                    "/theme" => ("text/html", THEME_ONLY.to_string()),
                    "/dark" => ("text/html", DARK_SCHEME.to_string()),
                    "/alpha" => ("text/html", ALPHA.to_string()),
                    "/plain" => ("text/html", PLAIN.to_string()),
                    "/switch-page" => ("text/html", SWITCH.to_string()),
                    "/scroll" => ("text/html", SCROLL.to_string()),
                    "/hero.svg" => ("image/svg+xml", HERO.to_string()),
                    "/switch" => (
                        "text/plain",
                        if dark.load(Ordering::SeqCst) { "dark" } else { "light" }.to_string(),
                    ),
                    _ => ("text/plain", String::new()),
                };
                let head = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {kind}\r\nContent-Length: {}\r\n\
                     Cache-Control: no-store\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = conn.write_all(head.as_bytes());
                let _ = conn.write_all(body.as_bytes());
            });
        }
    });
    port
}

struct Sup {
    child: Child,
    stdin: Option<std::process::ChildStdin>,
    lines: mpsc::Receiver<Value>,
    seen: Vec<Value>,
}

impl Sup {
    fn start(host: &Path, root: &Path) -> Self {
        let mut child = Command::new(host)
            .args(["--supervise"])
            .env("CMUX_RB_CACHE_DIR", root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("supervisor");
        let out = child.stdout.take().unwrap();
        let stdin = child.stdin.take();
        let (tx, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(out).lines().map_while(Result::ok) {
                if let Ok(v) = serde_json::from_str::<Value>(&line) {
                    let _ = tx.send(v);
                }
            }
        });
        Self { child, stdin, lines, seen: Vec::new() }
    }

    fn send(&mut self, v: Value) {
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{v}").unwrap();
        stdin.flush().unwrap();
    }

    fn next(&mut self, what: &str, within: Duration, pred: impl Fn(&Value) -> bool) -> Value {
        if let Some(i) = self.seen.iter().position(&pred) {
            return self.seen.remove(i);
        }
        let until = Instant::now() + within;
        loop {
            match self.lines.recv_timeout(until.saturating_duration_since(Instant::now())) {
                Ok(v) if pred(&v) => return v,
                Ok(v) => self.seen.push(v),
                Err(_) => panic!("the supervisor never said {what}"),
            }
        }
    }
}

impl Drop for Sup {
    fn drop(&mut self) {
        drop(self.stdin.take());
        if std::thread::panicking() {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
    }
}

/// One `rb.page` a viewer got, with when.
struct PageMsg {
    at: Instant,
    body: Value,
}

/// A viewer on one tab: every `rb.page` it gets, in order.
struct Viewer {
    _stream: TcpStream,
    pages: mpsc::Receiver<PageMsg>,
    got: Vec<PageMsg>,
}

/// Where a viewer writes its tab's video (Annex-B H.264, one access unit per frame), the
/// arrival time of each frame, and every `rb.page`, when CMUX_RBH_FRAMES_DIR is set.
struct Dump {
    h264: std::fs::File,
    times: std::fs::File,
    pages: std::fs::File,
    t0: Instant,
}

impl Dump {
    fn open(id: &str, t0: Instant) -> Option<Self> {
        // Scratch: under the checkout's .build/artifacts, which a step can return.
        let dir = std::env::var_os("CMUX_RBH_FRAMES_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../.build/artifacts/mac-frames")
            });
        std::fs::create_dir_all(&dir).ok()?;
        Some(Self {
            h264: std::fs::File::create(dir.join(format!("{id}.h264"))).ok()?,
            times: std::fs::File::create(dir.join(format!("{id}.frames.txt"))).ok()?,
            pages: std::fs::File::create(dir.join(format!("{id}.rbpage.jsonl"))).ok()?,
            t0,
        })
    }

    fn ms(&self) -> f64 {
        self.t0.elapsed().as_secs_f64() * 1000.0
    }
}

impl Viewer {
    fn connect(port: u16, token: &str, dump: Option<Dump>) -> Self {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("connect");
        let hello: RdControl = serde_json::from_value(json!({
            "t": "hello", "user": "u", "install": "i", "class": "c", "interactive": true,
            "udp_port": null, "max_datagram": 1200, "token": token, "service": "rb/1",
            "caps": ["input.service"],
        }))
        .expect("hello");
        let mut out = Vec::new();
        encode_stream_frame(STREAM_CONTROL, &serde_json::to_vec(&hello).unwrap(), &mut out)
            .unwrap();
        stream.write_all(&out).unwrap();
        let mut reader = stream.try_clone().unwrap();
        let (tx, pages) = mpsc::channel();
        // Every frame is read (video too), so the host never waits on this socket.
        std::thread::spawn(move || {
            let mut dump = dump;
            let mut video = Reassembler::new(10_000_000);
            let mut deframer = StreamDeframer::default();
            let mut buf = vec![0u8; 1 << 16];
            loop {
                while let Ok(Some((kind, payload))) = deframer.next_frame() {
                    if kind == STREAM_DATAGRAM
                        && let Some(d) = dump.as_mut()
                        && let Ok((header, rest)) = DatagramHeader::decode(&payload)
                        && header.stream == 0
                    {
                        let now_us = u64::try_from(d.t0.elapsed().as_micros()).unwrap_or(u64::MAX);
                        for frame in video.push(&header, rest, now_us) {
                            let _ = d.h264.write_all(&frame.body.access_unit);
                            let ms = d.ms();
                            let _ = writeln!(d.times, "{} {ms:.1} {}", frame.frame, frame.flags);
                        }
                    }
                    if kind != STREAM_CONTROL {
                        continue;
                    }
                    let Ok(RdControl::Service { body, .. }) = serde_json::from_slice(&payload)
                    else {
                        continue;
                    };
                    if body["t"] == "rb.page" {
                        if let Some(d) = dump.as_mut() {
                            let ms = d.ms();
                            let _ = writeln!(d.pages, "{}", json!({"ms": ms, "body": body}));
                        }
                        let _ = tx.send(PageMsg { at: Instant::now(), body });
                    }
                }
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => return,
                    Ok(n) => deframer.extend(&buf[..n]),
                }
            }
        });
        Self { _stream: stream, pages, got: Vec::new() }
    }

    fn drain(&mut self) {
        while let Ok(m) = self.pages.try_recv() {
            self.got.push(m);
        }
    }

    /// Waits until a `rb.page` carries `background`.
    fn wait_for(&mut self, name: &str, background: &str, within: Duration) -> Instant {
        let until = Instant::now() + within;
        loop {
            self.drain();
            if let Some(m) = self.got.iter().find(|m| m.body["background"] == background) {
                return m.at;
            }
            let left = until.saturating_duration_since(Instant::now());
            assert!(!left.is_zero(), "{name}: never reported {background}; got {:?}", self.seen());
            if let Ok(m) = self.pages.recv_timeout(left.min(Duration::from_millis(200))) {
                self.got.push(m);
            }
        }
    }

    /// Keeps reading for `d`.
    fn watch(&mut self, d: Duration) {
        let until = Instant::now() + d;
        while Instant::now() < until {
            if let Ok(m) = self.pages.recv_timeout(Duration::from_millis(100)) {
                self.got.push(m);
            }
        }
    }

    /// The backgrounds reported, in order, each change once (`null` left out).
    fn changes(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for m in &self.got {
            if let Some(b) = m.body["background"].as_str()
                && out.last().map(String::as_str) != Some(b)
            {
                out.push(b.to_string());
            }
        }
        out
    }

    fn seen(&self) -> Vec<String> {
        self.got.iter().map(|m| m.body.to_string()).collect()
    }
}

#[test]
fn rb_page_carries_the_pages_own_background_from_its_properties_not_its_frames() {
    let dir = std::env::temp_dir().join(format!("rb-page-bg-cef-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let host = bundle(&dir);
    let dark = Arc::new(AtomicBool::new(false));
    let pages = serve_pages(dark.clone());
    let mut sup = Sup::start(&host, &dir.join("cache"));
    let listening =
        sup.next("listening", Duration::from_secs(20), |v| v.get("listening").is_some());
    let port: u16 =
        listening["listening"].as_str().unwrap().rsplit(':').next().unwrap().parse().unwrap();

    let t0 = Instant::now();
    let cases = ["html", "body", "theme", "dark", "alpha", "switch-page", "scroll", "plain"];
    for id in cases {
        sup.send(json!({"open": {"tab": id, "url": format!("http://127.0.0.1:{pages}/{id}")}}));
    }
    let mut viewers = BTreeMap::new();
    for id in cases {
        let reply = sup.next("a tab's token", Duration::from_secs(60), |v| {
            v["tab"] == id && v.get("token").is_some()
        });
        viewers.insert(
            id,
            Viewer::connect(port, reply["token"].as_str().unwrap(), Dump::open(id, t0)),
        );
    }

    // Static pages: each one's color, from its properties.
    let expect = [
        ("html", "#0d1117"),
        ("body", "#faf0e6"),
        ("theme", "#1e2327"),
        ("dark", "#121212"),
        ("alpha", "#808080"),
        ("switch-page", "#ffffff"),
        ("scroll", "#ffffff"),
    ];
    for (id, color) in expect {
        let viewer = viewers.get_mut(id).unwrap();
        viewer.wait_for(id, color, FIRST_WITHIN);
        report!("page_background {id}: {:?}", viewer.changes());
        assert_eq!(
            viewer.changes(),
            vec![color],
            "{id}: one color, no other first: {:?}",
            viewer.seen()
        );
    }

    // A page with no color at all: the light canvas (reported, not asserted).
    let plain = viewers.get_mut("plain").unwrap();
    plain.watch(Duration::from_secs(3));
    report!("page_background plain: {:?}", plain.changes());

    // The scrolling page with a dark header and a hero image: still white, and nothing else,
    // across 8 s of scrolling (frames whose top row is the header, the hero or text).
    let scroll = viewers.get_mut("scroll").unwrap();
    scroll.watch(Duration::from_secs(8));
    report!("page_background scroll after 8 s: {:?}", scroll.changes());
    assert_eq!(scroll.changes(), vec!["#ffffff"], "scroll: {:?}", scroll.seen());

    // The runtime theme switch: exactly one change, to the dark color.
    let switch = viewers.get_mut("switch-page").unwrap();
    switch.drain();
    let asked = Instant::now();
    dark.store(true, Ordering::SeqCst);
    let changed = switch.wait_for("switch-page", "#101418", Duration::from_secs(15));
    report!("page_background switch: dark after {:?}", changed.saturating_duration_since(asked));
    switch.watch(Duration::from_secs(4));
    assert_eq!(switch.changes(), vec!["#ffffff", "#101418"], "switch: {:?}", switch.seen());

    // Every rb.page of this host carries the key (null before the first report).
    for (id, viewer) in &mut viewers {
        viewer.drain();
        for m in &viewer.got {
            assert!(
                m.body.as_object().is_some_and(|o| o.contains_key("background")),
                "{id}: an rb.page without the background key: {}",
                m.body
            );
        }
        let first = viewer.got.first().map(|m| m.body.to_string()).unwrap_or_default();
        report!("page_background {id}: first rb.page {first}");
        let colored = viewer.got.iter().find(|m| m.body["background"].is_string());
        let colored = colored.map(|m| m.body.to_string()).unwrap_or_default();
        report!("page_background {id}: first rb.page with a color {colored}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}
