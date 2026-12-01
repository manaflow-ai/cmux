use super::*;
use std::sync::mpsc;
use tracing_subscriber::layer::SubscriberExt as _;

fn collected() -> (Out, Arc<Mutex<Vec<String>>>) {
    let kept = Arc::new(Mutex::new(Vec::new()));
    let into = kept.clone();
    let out: Out = Arc::new(move |line: Vec<u8>| {
        into.lock().unwrap().push(String::from_utf8(line).unwrap());
    });
    (out, kept)
}

/// A subscriber that writes every formatted line to a buffer, behind the limiter.
fn logged(
    policy: Policy,
) -> (impl Subscriber + Send + Sync, Arc<Mutex<Vec<String>>>, Arc<Repeats>) {
    let lines = Arc::new(Mutex::new(Vec::new()));
    let into = lines.clone();
    let out: Out = Arc::new(move |line: Vec<u8>| {
        into.lock().unwrap().push(String::from_utf8(line).unwrap());
    });
    let repeats = Repeats::new(policy, out);
    let writer = Lines(lines.clone());
    let subscriber = tracing_subscriber::fmt()
        .with_target(false)
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish()
        .with(RepeatLayer(repeats.clone()));
    (subscriber, lines, repeats)
}

#[derive(Clone)]
struct Lines(Arc<Mutex<Vec<String>>>);

impl std::io::Write for Lines {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().push(String::from_utf8_lossy(buf).into_owned());
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[test]
fn a_repeating_line_logs_its_burst_then_one_summary_a_window() {
    let (subscriber, lines, repeats) =
        logged(Policy { burst: 3, window: Duration::from_secs(3600) });
    tracing::subscriber::with_default(subscriber, || {
        for n in 0..1000 {
            tracing::warn!("hub carrier: Connect ticket renewal failed: try {n}");
        }
        tracing::info!("another call site");
    });
    let kept = lines.lock().unwrap().clone();
    let renewals = kept.iter().filter(|l| l.contains("renewal failed")).count();
    assert_eq!(renewals, 3, "{kept:#?}");
    assert!(kept.iter().any(|l| l.contains("another call site")));
    assert_eq!(repeats.counts(), Counts { let_through: 4, held: 997, summaries: 0 });
    repeats.say_all();
    let kept = lines.lock().unwrap().clone();
    let summary = kept.last().unwrap();
    assert!(summary.contains("WARN held back 997 more lines like this in 3600s"), "{summary}");
    assert!(
        summary.contains("renewal failed: try 3"),
        "the first held-back line is quoted: {summary}"
    );
}

#[test]
fn the_window_after_says_the_count_and_lets_the_burst_through_again() {
    let (out, said) = collected();
    let repeats = Repeats::new(Policy { burst: 2, window: Duration::from_secs(60) }, out);
    let site = tracing::callsite::Identifier(&SITE);
    let t0 = Instant::now();
    let verdicts: Vec<_> = (0..5).map(|_| repeats.admit(&site, "acpmux::x", None, t0)).collect();
    assert_eq!(
        verdicts,
        [
            Verdict::Let,
            Verdict::Let,
            Verdict::Hold { first: true },
            Verdict::Hold { first: false },
            Verdict::Hold { first: false }
        ]
    );
    repeats.note_first(&site, None, Level::INFO, "silence budget 12s".into());
    assert!(said.lock().unwrap().is_empty());
    let later = t0 + Duration::from_secs(61);
    assert_eq!(repeats.admit(&site, "acpmux::x", None, later), Verdict::Let);
    let said = said.lock().unwrap().clone();
    assert_eq!(said.len(), 1, "{said:?}");
    assert!(
        said[0].contains(
            " INFO held back 3 more lines like this in 60s (acpmux::x; it logged more than 2"
        ),
        "{}",
        said[0]
    );
    assert!(said[0].ends_with("silence budget 12s\n"), "{}", said[0]);
}

#[test]
fn each_peer_has_its_own_budget() {
    let (out, _said) = collected();
    let repeats = Repeats::new(Policy { burst: 1, window: Duration::from_secs(60) }, out);
    let site = tracing::callsite::Identifier(&SITE);
    let now = Instant::now();
    assert_eq!(repeats.admit(&site, "s", Some("a"), now), Verdict::Let);
    assert_eq!(repeats.admit(&site, "s", Some("b"), now), Verdict::Let);
    assert_eq!(repeats.admit(&site, "s", Some("a"), now), Verdict::Hold { first: true });
}

#[test]
fn a_quiet_call_site_is_said_and_forgotten_by_the_next_lines_sweep() {
    let (out, said) = collected();
    let repeats = Repeats::new(Policy { burst: 1, window: Duration::from_secs(60) }, out);
    let (a, b) = (tracing::callsite::Identifier(&SITE), tracing::callsite::Identifier(&OTHER));
    let t0 = Instant::now();
    for _ in 0..4 {
        repeats.admit(&a, "a", Some("fs-agent-lane"), t0);
    }
    repeats.note_first(&a, Some("fs-agent-lane"), Level::INFO, "peer ready".into());
    // Only another call site logs after the window: `a`'s count still comes out.
    repeats.admit(&b, "b", None, t0 + Duration::from_secs(120));
    let said = said.lock().unwrap().clone();
    assert_eq!(said.len(), 1, "{said:?}");
    assert!(said[0].contains("peer=fs-agent-lane held back 3 more"), "{}", said[0]);
    assert_eq!(repeats.state.lock().unwrap().entries.len(), 1, "the idle entry is gone");
}

#[test]
fn policy_reads_off_a_number_and_the_default() {
    assert_eq!(Policy::parse(None), Some(Policy::default()));
    assert_eq!(Policy::parse(Some("off")), None);
    assert_eq!(Policy::parse(Some("0")), None);
    assert_eq!(Policy::parse(Some("25")).map(|p| p.burst), Some(25));
    assert_eq!(Policy::parse(Some("junk")), Some(Policy::default()));
}

#[test]
fn a_long_message_is_clipped_to_one_line() {
    let long = format!("a\nb{}", "x".repeat(1000));
    let clipped = clip(&long);
    assert!(!clipped.contains('\n'));
    assert_eq!(clipped.chars().count(), QUOTE_CHARS + 3);
}

#[test]
fn threads_logging_at_once_never_let_more_than_the_burst_through() {
    let (subscriber, lines, repeats) =
        logged(Policy { burst: 5, window: Duration::from_secs(3600) });
    let dispatch = tracing::Dispatch::new(subscriber);
    let (done, all) = mpsc::channel();
    for _ in 0..8 {
        let dispatch = dispatch.clone();
        let done = done.clone();
        std::thread::spawn(move || {
            tracing::dispatcher::with_default(&dispatch, || {
                for _ in 0..500 {
                    tracing::info!("a connection's reader fell past its byte bound");
                }
            });
            done.send(()).unwrap();
        });
    }
    for _ in 0..8 {
        all.recv().unwrap();
    }
    assert_eq!(lines.lock().unwrap().len(), 5);
    assert_eq!(repeats.counts().held, 3995);
}

struct Site(#[allow(dead_code)] u8);
static SITE: Site = Site(1);
static OTHER: Site = Site(2);
impl tracing::Callsite for Site {
    fn set_interest(&self, _: tracing::subscriber::Interest) {}
    fn metadata(&self) -> &tracing::Metadata<'_> {
        unimplemented!()
    }
}

#[test]
fn status_names_the_log_and_whether_the_limiter_is_on() {
    let status = status();
    assert!(status.get("linesWritten").is_some(), "{status}");
    assert!(status["repeats"].get("on").is_some(), "{status}");
}

#[test]
fn a_peer_field_logged_through_the_layer_keys_its_own_budget_and_names_the_peer() {
    let (subscriber, lines, repeats) =
        logged(Policy { burst: 2, window: Duration::from_secs(3600) });
    tracing::subscriber::with_default(subscriber, || {
        for n in 0..50 {
            let peer = if n % 2 == 0 { "fs-agent-lane-a" } else { "fs-agent-lane-b" };
            tracing::info!(peer = %peer, "peer disconnected: peer stopped answering");
        }
    });
    assert_eq!(lines.lock().unwrap().len(), 4, "two lines a peer");
    repeats.say_all();
    let kept = lines.lock().unwrap().clone();
    let summaries: Vec<_> = kept.iter().filter(|l| l.contains("held back 23 more")).collect();
    assert_eq!(summaries.len(), 2, "{kept:#?}");
    assert!(summaries.iter().any(|l| l.contains("peer=fs-agent-lane-a")), "{kept:#?}");
    assert!(summaries.iter().any(|l| l.contains("peer=fs-agent-lane-b")), "{kept:#?}");
}

#[test]
fn the_default_lets_five_lines_through_each_five_minutes() {
    assert_eq!(Policy::default(), Policy { burst: 5, window: Duration::from_secs(300) });
}

#[test]
fn top_names_the_call_sites_that_held_back_most_and_fills_the_suppressed_slot() {
    let (out, _said) = collected();
    let repeats = Repeats::new(Policy { burst: 1, window: Duration::from_secs(3600) }, out);
    let (a, b) = (tracing::callsite::Identifier(&SITE), tracing::callsite::Identifier(&OTHER));
    let suppressed = crate::perf_slots::slot::LOG_SUPPRESSED.get();
    let now = Instant::now();
    for _ in 0..10 {
        repeats.admit(&a, "acpmux::hub", Some("fs-agent-lane-a"), now);
    }
    for _ in 0..4 {
        repeats.admit(&b, "acpmux::carrier", None, now);
    }
    let top = repeats.top(10);
    assert_eq!(
        top,
        [
            Total { site: "acpmux::hub", peer: Some("fs-agent-lane-a".into()), held: 9 },
            Total { site: "acpmux::carrier", peer: None, held: 3 },
        ]
    );
    assert_eq!(repeats.top(1).len(), 1);
    // Other tests share the slot, so it rose by at least this test's 12.
    assert!(crate::perf_slots::slot::LOG_SUPPRESSED.get() >= suppressed + 12);
}

#[test]
fn totals_stay_bounded_however_many_peers_repeat() {
    let (out, _said) = collected();
    let repeats = Repeats::new(Policy { burst: 0, window: Duration::from_secs(3600) }, out);
    let site = tracing::callsite::Identifier(&SITE);
    let now = Instant::now();
    for n in 0..(TOTALS_CAP + 100) {
        let peer = format!("peer-{n}");
        repeats.admit(&site, "s", Some(&peer), now);
        repeats.admit(&site, "s", Some(&peer), now);
    }
    assert_eq!(repeats.state.lock().unwrap().totals.len(), TOTALS_CAP);
    assert_eq!(repeats.counts().held, 2 * (TOTALS_CAP as u64 + 100));
}

#[test]
fn repeaters_is_a_list_and_the_log_slots_are_in_daemon_status() {
    assert!(repeaters(10).is_array());
    let slots = crate::perf_slots::status();
    for id in ["daemon.log.lines", "daemon.log.bytes", "daemon.log.suppressed"] {
        assert!(slots["slots"].get(id).is_some(), "{id}: {slots}");
    }
}
