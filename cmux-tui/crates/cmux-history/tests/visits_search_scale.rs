//! The history page's and omnibox's page search at 1x and 10x (RFD 0189 step 3): one profile's
//! visit log at 10k and 100k visits (100k is `MAX_VISITS`, the most a profile keeps), four
//! profiles on disk. Per query p50/p95 for: the profile list alone (`read_dir`), an empty query
//! (the history page opening), a word most visits hold, a word one visit holds, and a word no
//! visit holds (each keystroke of a search that finds nothing scans the whole log).
//!
//! Leo, 2026-11-27: "maybe we ought to optimize our ds & a for our tooling + whatever stuff wrt
//! the rendering of the app and whatnot".
//!
//! Run by hand: `cargo test -p cmux-history --release --test visits_search_scale -- --ignored
//! --nocapture`. `VISITS_SCALE_SIZES=10000,100000` picks the sizes; the first is the 1x.

use std::path::PathBuf;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use cmux_history::{HistoryQuery, NewVisit, VisitStores};

const ROUNDS: usize = 60;
const PROFILES: usize = 4;

struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let path = std::env::temp_dir()
            .join(format!("cmux-history-{name}-{}-{stamp}", std::process::id()));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn percentiles(mut samples: Vec<Duration>) -> (f64, f64) {
    samples.sort();
    let ms = |d: Duration| d.as_secs_f64() * 1e3;
    (ms(samples[samples.len() / 2]), ms(samples[samples.len() * 95 / 100]))
}

fn time(mut f: impl FnMut()) -> (f64, f64) {
    f();
    percentiles(
        (0..ROUNDS)
            .map(|_| {
                let t = Instant::now();
                f();
                t.elapsed()
            })
            .collect(),
    )
}

#[test]
#[ignore]
fn visits_search_scale() {
    let sizes: Vec<usize> = std::env::var("VISITS_SCALE_SIZES")
        .ok()
        .map(|s| s.split(',').map(|n| n.trim().parse().unwrap()).collect())
        .unwrap_or_else(|| vec![10_000, 100_000]);
    let now_ms = 1_800_000_000_000i64;
    for &n in &sizes {
        let scratch = Scratch::new("visits-scale");
        let mut stores = VisitStores::new(scratch.0.join("visits"));
        let fill = Instant::now();
        for p in 1..PROFILES {
            stores
                .record(
                    &format!("p{p}"),
                    &NewVisit {
                        url: format!("https://other{p}.example/"),
                        title: None,
                        tab: None,
                        actor: None,
                        at_ms: now_ms - 1,
                    },
                )
                .unwrap();
        }
        let store = stores.store("main").unwrap();
        for i in 0..n {
            let rare = if i == n / 2 { " needle qj" } else { "" };
            store
                .record(&NewVisit {
                    url: format!("https://site{}.example/docs/page/{i}", i % 997),
                    title: Some(format!("Common page {i} about rust and sqlite{rare}")),
                    tab: None,
                    actor: None,
                    at_ms: now_ms - 86_400_000 + i as i64,
                })
                .unwrap();
        }
        let fill_s = fill.elapsed().as_secs_f64();
        let query = |text: &str| HistoryQuery { text: text.into(), ..HistoryQuery::default() };
        let cases: [(&str, HistoryQuery); 8] = [
            ("empty query", query("")),
            ("common word", query("rust")),
            ("one-visit word", query("needle")),
            ("no-match word", query("zzqx")),
            ("common + rare", query("rust needle")),
            ("two letters", query("zq")),
            ("2 letters, 1 hit", query("qj")),
            ("2 letters, all", query("ru")),
        ];
        let (p50, p95) = time(|| {
            std::hint::black_box(stores.profiles().unwrap());
        });
        println!(
            "visits {n:>7} (fill {fill_s:.1} s): {:<16} p50 {p50:8.3} ms p95 {p95:8.3} ms",
            "profile list"
        );
        // The before: the newest-first `LIKE` scan the page search ran before the trigram
        // index, on the same log (main profile only, so it leaves out the three one-visit
        // profiles the after reads too).
        let scan =
            rusqlite::Connection::open(scratch.0.join("visits").join("main.sqlite")).unwrap();
        for (name, q) in &cases {
            let (p50, p95) = time(|| {
                std::hint::black_box(stores.entries(q, now_ms, now_ms - 3_600_000).unwrap());
            });
            let words: Vec<String> = q.text.split_whitespace().map(str::to_owned).collect();
            let mut sql = String::from(
                "SELECT id, url, title, visit_time_ms, tab, actor, session_id, uid FROM visits \
                 WHERE visit_time_ms >= 0",
            );
            for _ in &words {
                sql.push_str(" AND search LIKE ? ESCAPE '\\'");
            }
            sql.push_str(" AND actor = 'person' ORDER BY visit_time_ms DESC, id DESC LIMIT 500");
            let patterns: Vec<String> = words.iter().map(|word| format!("%{word}%")).collect();
            let (scan_p50, scan_p95) = time(|| {
                let mut statement = scan.prepare_cached(&sql).unwrap();
                let rows = statement
                    .query_map(rusqlite::params_from_iter(&patterns), |row| row.get::<_, i64>(0))
                    .unwrap()
                    .count();
                std::hint::black_box(rows);
            });
            println!(
                "visits {n:>7}: {name:<16} p50 {p50:8.3} ms p95 {p95:8.3} ms \
                 (before, LIKE scan: p50 {scan_p50:8.3} ms p95 {scan_p95:8.3} ms)"
            );
        }
        drop(scan);
        // The omnibox seed (`history.visit.summaries`, once per profile open) and a "forget this
        // site" (`remove_host`, one host of 997, then its restore so each round sees the same log).
        let (p50, p95) = time(|| {
            std::hint::black_box(stores.summaries("main", 5_000).unwrap());
        });
        println!("visits {n:>7}: {:<16} p50 {p50:8.3} ms p95 {p95:8.3} ms", "summaries");
        let (mut removes, mut restores) = (Vec::new(), Vec::new());
        for _ in 0..10 {
            let t = Instant::now();
            let removal = stores.remove_host("site5.example", Some("main")).unwrap();
            removes.push(t.elapsed());
            let t = Instant::now();
            stores.restore(removal.restore_id.as_deref().unwrap()).unwrap();
            restores.push(t.elapsed());
        }
        let ((p50, p95), (r50, r95)) = (percentiles(removes), percentiles(restores));
        println!(
            "visits {n:>7}: {:<16} p50 {p50:8.3} ms p95 {p95:8.3} ms (its restore: p50 {r50:8.3} ms \
             p95 {r95:8.3} ms)",
            "remove host"
        );
        // Repeat URLs (ten visits each, its own profile): a bulk clear of the newest tenth takes
        // each of those URLs' last visit, so it leaves stale `url_stats` rows to sum again, and the
        // first profile open after it reads them. Then a retitle (once per page load), which marks
        // its URL stale too.
        {
            let repeat = stores.store("repeat").unwrap();
            for i in 0..n {
                repeat
                    .record(&NewVisit {
                        url: format!("https://site{}.example/r/{}", i % 997, i % (n / 10)),
                        title: Some(format!("Repeat {i}")),
                        tab: None,
                        actor: None,
                        at_ms: now_ms - 86_400_000 + i as i64,
                    })
                    .unwrap();
            }
        }
        let since = now_ms - 86_400_000 + (n - n / 10) as i64;
        let (mut clears, mut reads, mut restores) = (Vec::new(), Vec::new(), Vec::new());
        for _ in 0..10 {
            let t = Instant::now();
            let removal = stores.clear_between(Some(since), i64::MAX, Some("repeat")).unwrap();
            clears.push(t.elapsed());
            let t = Instant::now();
            std::hint::black_box(stores.summaries("repeat", 5_000).unwrap());
            reads.push(t.elapsed());
            let t = Instant::now();
            stores.restore(removal.restore_id.as_deref().unwrap()).unwrap();
            restores.push(t.elapsed());
        }
        let ((c50, c95), (s50, s95), (r50, r95)) =
            (percentiles(clears), percentiles(reads), percentiles(restores));
        println!(
            "visits {n:>7}: {:<16} p50 {c50:8.3} ms p95 {c95:8.3} ms (newest tenth, {} URLs; \
             summaries right after: p50 {s50:8.3} ms p95 {s95:8.3} ms; restore p50 {r50:8.3} ms \
             p95 {r95:8.3} ms)",
            "bulk clear",
            n / 10
        );
        let mut flip = 0u32;
        let (p50, p95) = time(|| {
            flip += 1;
            let url = format!("https://site{}.example/r/{}", 7 % 997, 7);
            stores.update_title("repeat", &url, &format!("Retitled {}", flip % 2)).unwrap();
            std::hint::black_box(stores.summaries("repeat", 50).unwrap());
        });
        println!(
            "visits {n:>7}: {:<16} p50 {p50:8.3} ms p95 {p95:8.3} ms (then summaries, limit 50)",
            "retitle + read"
        );
        // The log's size with the index, without it, and the first open of a log from before it
        // (schema 5), which builds it.
        drop(stores);
        let path = scratch.0.join("visits").join("main.sqlite");
        let size = || {
            ["", "-wal"]
                .iter()
                .filter_map(|suffix| std::fs::metadata(format!("{}{suffix}", path.display())).ok())
                .map(|metadata| metadata.len())
                .sum::<u64>() as f64
                / 1e6
        };
        let connection = rusqlite::Connection::open(&path).unwrap();
        connection.execute_batch("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);").unwrap();
        let indexed_mb = size();
        let had_index = connection
            .execute_batch(
                "DROP TRIGGER visits_fts_insert; DROP TRIGGER visits_fts_delete;
                 DROP TRIGGER visits_fts_update; DROP TABLE visits_fts;
                 DROP INDEX IF EXISTS visits_search_tail; DROP TRIGGER IF EXISTS url_stats_insert;
                 DROP TRIGGER IF EXISTS url_stats_delete; DROP TRIGGER IF EXISTS url_stats_update;
                 DROP TABLE IF EXISTS url_stats; PRAGMA user_version = 5;",
            )
            .is_ok();
        connection.execute_batch("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);").unwrap();
        let plain_mb = size();
        drop(connection);
        let open = Instant::now();
        VisitStores::new(scratch.0.join("visits")).store("main").unwrap();
        println!(
            "visits {n:>7}: log {indexed_mb:.1} MB indexed, {plain_mb:.1} MB without (index \
             present: {had_index}); first open of a schema-5 log {:.1} ms",
            open.elapsed().as_secs_f64() * 1e3
        );
    }
}
