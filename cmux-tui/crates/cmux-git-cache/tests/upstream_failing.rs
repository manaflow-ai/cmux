//! An upstream that fails the proxy (answers 502 late, or never answers) costs one ref
//! advertisement its deadline, not every one: the breaker (`breaker`) sends the next ones to
//! github.com at once, and one probe after the cooldown finds upstream back.
//!
//! Before/after on one harness: `cargo test -p cmux-git-cache --test upstream_failing -- --include-ignored --nocapture`
//! prints the "before" run (no deadline, no cooldown: what the proxy did before the breaker)
//! beside the "after" run.

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use axum::Router;
use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};

struct Upstream {
    hits: AtomicU64,
    delay: Duration,
    healthy: AtomicBool,
}

/// github.com as the failing proxy saw it: each request waits `delay`, then 502. Healthy, it
/// answers an anonymous caller 401 at once (as github.com does for a private repository).
async fn upstream(State(u): State<Arc<Upstream>>) -> Response {
    u.hits.fetch_add(1, Ordering::SeqCst);
    if u.healthy.load(Ordering::SeqCst) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    tokio::time::sleep(u.delay).await;
    StatusCode::BAD_GATEWAY.into_response()
}

struct World {
    _tmp: tempfile::TempDir,
    up: Arc<Upstream>,
    upstream: SocketAddr,
    proxy: SocketAddr,
    state: Arc<cmux_git_cache::State>,
}

async fn listen(router: Router) -> SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    addr
}

async fn world(delay: Duration, deadline: Duration, cooldown: Duration) -> World {
    let tmp = tempfile::tempdir().unwrap();
    let up = Arc::new(Upstream {
        hits: AtomicU64::new(0),
        delay,
        healthy: AtomicBool::new(false),
    });
    let upstream = listen(Router::new().fallback(self::upstream).with_state(up.clone())).await;
    let mut cfg = cmux_git_cache::Config::new(tmp.path().join("cache"));
    cfg.upstream = format!("http://{upstream}");
    cfg.upstream_deadline = deadline;
    cfg.upstream_cooldown = cooldown;
    let state = cmux_git_cache::State::new(cfg).unwrap();
    let proxy = listen(cmux_git_cache::router(state.clone())).await;
    World { _tmp: tmp, up, upstream, proxy, state }
}

/// One anonymous ref advertisement through the proxy: its status, its redirect, its time.
async fn info_refs(w: &World) -> (u16, Option<String>, Duration) {
    let client =
        reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap();
    let url = format!("http://{}/github.com/o/r.git/info/refs?service=git-upload-pack", w.proxy);
    let started = Instant::now();
    let resp = client
        .get(&url)
        .header("authorization", cmux_git_cache::switch::ANON_AUTHORIZATION)
        .send()
        .await
        .unwrap();
    let location =
        resp.headers().get("location").map(|v| v.to_str().unwrap_or_default().to_owned());
    (resp.status().as_u16(), location, started.elapsed())
}

/// `n` ref advertisements in a row against a failing upstream; each must send git to
/// github.com. Returns their total time and how many reached the failing upstream.
async fn run(label: &str, w: &World, n: usize) -> (Duration, u64) {
    let mut total = Duration::ZERO;
    let mut each = Vec::new();
    for _ in 0..n {
        let (status, location, took) = info_refs(w).await;
        assert_eq!(status, 302);
        assert_eq!(
            location.as_deref(),
            Some(format!("http://{}/o/r.git/info/refs?service=git-upload-pack", w.upstream))
                .as_deref()
        );
        total += took;
        each.push(format!("{:.2}", took.as_secs_f64()));
    }
    let hits = w.up.hits.load(Ordering::SeqCst);
    eprintln!(
        "{label}: {n} ref advertisements, upstream answering 502 after {:.1} s: total {:.2} s (each s: {}), upstream asked {hits} times, fallbacks {}",
        w.up.delay.as_secs_f64(),
        total.as_secs_f64(),
        each.join(" "),
        w.state.stats.json()["fallbacks"]
    );
    (total, hits)
}

const DELAY: Duration = Duration::from_secs(3);
const N: usize = 5;

/// After: the first request waits the deadline (1 s here), the next four go to github.com at once.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_failing_upstream_costs_one_deadline_not_every_request() {
    let w = world(DELAY, Duration::from_secs(1), Duration::from_secs(60)).await;
    let (total, hits) = run("after", &w, N).await;
    assert_eq!(hits, 1, "only the first request asks the failing upstream");
    assert!(total < Duration::from_millis(2500), "took {total:?}");
    assert!(w.state.breaker.is_open());
}

/// An upstream that answers 502 at once also opens the breaker: one upstream request, not five.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_502_opens_it_too() {
    let w = world(Duration::ZERO, Duration::from_secs(10), Duration::from_secs(60)).await;
    let (_, hits) = run("after, prompt 502", &w, N).await;
    assert_eq!(hits, 1);
}

/// After the cooldown one request probes upstream; upstream back, the proxy passes its answer
/// through again and the breaker closes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn upstream_back_closes_it_after_one_probe() {
    let w = world(Duration::ZERO, Duration::from_secs(10), Duration::from_millis(300)).await;
    run("open it", &w, 2).await;
    assert!(w.state.breaker.is_open());
    w.up.healthy.store(true, Ordering::SeqCst);
    tokio::time::sleep(Duration::from_millis(350)).await;
    let (status, location, _) = info_refs(&w).await;
    assert_eq!((status, location), (401, None), "upstream's own answer, passed through");
    assert!(!w.state.breaker.is_open());
    assert_eq!(w.up.hits.load(Ordering::SeqCst), 2);
}

/// Before: the same harness with no deadline and no cooldown (the proxy before the breaker):
/// every request waits out upstream's failure in series.
#[ignore = "before-number harness: 5 x 3 s"]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn before_every_request_waits_out_the_failure() {
    let w = world(DELAY, Duration::from_secs(3600), Duration::ZERO).await;
    let (total, hits) = run("before", &w, N).await;
    assert_eq!(hits, N as u64);
    assert!(total >= DELAY * N as u32);
}
