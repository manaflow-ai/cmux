//! The command palette's per-keystroke cost: 2000 installed commands ranked for a two-word query,
//! rows highlighted, as each keystroke in the palette does. Prints the median of 400.
use cmux_palette_ranker::{Entry, RankRequest, Ranker};
use std::time::Instant;

const VERBS: [&str; 8] = ["Open", "Close", "Toggle", "Move", "Split", "Rename", "Focus", "Show"];
const NOUNS: [&str; 10] = [
    "Workspace",
    "Terminal Pane",
    "Browser Tab",
    "Agent Session",
    "Sidebar",
    "Settings Window",
    "Command Palette",
    "Notification Center",
    "Git Diff View",
    "Markdown Preview",
];

fn entries() -> Vec<Entry> {
    let mut out = Vec::with_capacity(2000);
    for i in 0..2000usize {
        let verb = VERBS.get(i % VERBS.len()).copied().unwrap_or_default();
        let noun = NOUNS.get(i / VERBS.len() % NOUNS.len()).copied().unwrap_or_default();
        out.push(Entry {
            title: format!("{verb} {noun} {i}"),
            keywords: vec![format!("{noun} shortcut"), "window layout".to_owned()],
            subtitle: Some(format!("Workspace {}", i % 37)),
            action_id: Some(format!("cmux.{}.{i}", verb.to_lowercase())),
            ..Entry::default()
        });
    }
    out
}

fn main() {
    let mut ranker = Ranker::new();
    ranker.install(1, entries());
    let request = RankRequest {
        operation: "rank".to_owned(),
        version: Some(1),
        query: Some("tgogle wrkspace".to_owned()),
        typo_pass: Some(true),
        ..RankRequest::default()
    };
    let queries = ["open term", "split pane", "tgogle wrkspace", "show git diff"];
    const N: usize = 400;
    let mut samples = Vec::with_capacity(N);
    for _ in 0..N {
        let start = Instant::now();
        for q in queries {
            let req = RankRequest { query: Some(q.to_owned()), ..request.clone() };
            std::hint::black_box(ranker.rank_full(std::hint::black_box(&req)).ok());
        }
        samples.push(start.elapsed().as_nanos());
    }
    samples.sort_unstable();
    let pick = |q: usize| samples.get(N * q / 100).copied().unwrap_or_default();
    println!(
        "rank 4 queries x 2000 commands: n={N} median={} us p99={} us",
        pick(50) / 1000,
        pick(99) / 1000
    );
}
