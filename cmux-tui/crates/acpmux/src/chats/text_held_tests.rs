use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_chat_index::transcript::Turn;
use cmux_chat_index::{AdapterKind, ChatEntry, IndexedChat, Resume};

use crate::chats::search::{Needle, find};
use crate::chats::text::ChatText;
use crate::chats::{key_text, transcript_turns};

fn chat(id: &str, path: PathBuf, updated_ms: i64, harness: AdapterKind) -> IndexedChat {
    IndexedChat {
        entry: ChatEntry {
            harness,
            session_id: id.to_owned(),
            title: None,
            title_source: None,
            cwd: None,
            created_ms: None,
            updated_ms,
            message_count: None,
            source_path: path,
            originator: None,
            archived: false,
            resume: Resume::ReadOnly,
        },
        accounts: Vec::new(),
        roots: Vec::new(),
    }
}

fn index() -> ChatText {
    let name = format!("acpmux-text-held-{}.bin", uuid::Uuid::now_v7());
    ChatText::new(std::env::temp_dir().join(name))
}

fn turn(prompt: String, answer: String) -> Turn {
    Turn { prompt, answer, prompt_at: None, answer_at: None }
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

/// Words in several cases and scripts (a final sigma, a letter that lowercases to ASCII), so
/// the ASCII pass, `Needle`'s pass and the folding all meet text they differ on.
const WORDS: &[&str] = &[
    "deploy",
    "Deploy",
    "DEPLOY",
    "sidebar",
    "row",
    "NaN",
    "fix",
    "the",
    "café",
    "CAFÉ",
    "ΟΣ",
    "ος",
    "οσ",
    "İstanbul",
    "Kelvin",
    "build",
    "merge",
    "x",
];
const SPACES: &[&str] = &[" ", "  ", "\n", "\t ", " \r\n "];
/// What the queries look for: whole words, parts of words, two words, words no chat holds.
const QUERIES: &[&str] = &[
    "deploy",
    "DEP",
    "side row",
    "nan fix",
    "café",
    "cafÉ",
    "οσ",
    "ΟΣ",
    "istanbul",
    "i̇stanbul",
    "kelvin",
    "x",
    "the deploy",
    "zqxj",
    "merge build row",
    "é",
];

fn message(rng: &mut Rng) -> String {
    let mut out = String::new();
    for _ in 0..rng.below(12) {
        out.push_str(SPACES[rng.below(SPACES.len())]);
        out.push_str(WORDS[rng.below(WORDS.len())]);
    }
    out
}

/// The property: on random chats that fit the held bound, the held text answers what reading
/// the transcript does (`find` over its turns): the same hit, turn, role, snippet and count.
#[test]
fn held_answer_is_finds_over_the_turns_on_random_chats() {
    let mut rng = Rng(0x5eed_1234_abcd_0001);
    let chats: Vec<(IndexedChat, Vec<Turn>)> = (0..300)
        .map(|c| {
            let turns =
                (0..rng.below(30)).map(|_| turn(message(&mut rng), message(&mut rng))).collect();
            let path = PathBuf::from(format!("/nonexistent/{c}.jsonl"));
            (chat(&format!("{c:04}"), path, 10_000 - c as i64, AdapterKind::Codex), turns)
        })
        .collect();
    let indexed: Vec<IndexedChat> = chats.iter().map(|(chat, _)| chat.clone()).collect();
    let text = index();
    text.update(&indexed, &|entry| {
        chats.iter().find(|(c, _)| c.entry.session_id == entry.session_id).map(|(_, t)| t.clone())
    });
    let entries: Vec<&ChatEntry> = indexed.iter().map(|chat| &chat.entry).collect();
    let mut hits = 0;
    for query in QUERIES {
        let needle = Needle::parse(query).expect("words");
        let held = text.find_current(&entries, &needle);
        for (chat, turns) in &chats {
            let key = key_text(&chat.entry.key());
            let answer = held.get(&key).unwrap_or_else(|| panic!("{key} is held"));
            assert_eq!(answer, &find(&needle, turns), "query {query:?} in chat {key}");
            hits += usize::from(answer.is_some());
        }
    }
    assert!(hits > 100, "the queries find something to compare ({hits} hits)");
    let _ = std::fs::remove_file(&text.path);
}

/// A chat the index moved past (new messages, a new time) or never held is left to the
/// transcript read, so no answer is older than the chat index.
#[test]
fn a_chat_held_from_an_older_read_or_not_held_is_left_out() {
    let held = chat("held", PathBuf::from("/nonexistent/held.jsonl"), 20, AdapterKind::Codex);
    let text = index();
    text.update(std::slice::from_ref(&held), &|_| {
        Some(vec![turn("fix the sidebar".into(), "done".into())])
    });
    let needle = Needle::parse("sidebar").expect("words");
    let mut moved = held.entry.clone();
    moved.updated_ms = 21;
    let other = chat("other", PathBuf::from("/nonexistent/other.jsonl"), 30, AdapterKind::Codex);
    let answer = text.find_current(&[&held.entry, &moved, &other.entry], &needle);
    assert_eq!(answer.len(), 1, "only the chat held at its stamp is answered: {answer:?}");
    let hit = answer[&key_text(&held.entry.key())].as_ref().expect("a hit");
    assert_eq!((hit.turn, hit.role), (0, "prompt"));
    let _ = std::fs::remove_file(&text.path);
}

/// One Claude Code chat of `lines` lines, a prompt and an answer each turn; the newest answer
/// holds `zephyrine`.
fn write_chat(path: &Path, lines: usize) {
    let mut file = std::io::BufWriter::new(std::fs::File::create(path).expect("create"));
    let turns = lines / 2;
    for t in 0..turns {
        let at = format!("2026-10-01T01:{:02}:{:02}.000Z", t / 60 % 60, t % 60);
        let word = if t + 1 == turns { "zephyrine" } else { "column" };
        writeln!(
            file,
            r#"{{"type":"user","timestamp":"{at}","message":{{"role":"user","content":"prompt {t}: fix the sidebar row that reads NaN after a deploy"}}}}"#
        )
        .expect("write");
        writeln!(
            file,
            r#"{{"type":"assistant","timestamp":"{at}","message":{{"role":"assistant","content":[{{"type":"text","text":"answer {t}: the migration fails on {word} rows after the index settled"}}],"stop_reason":"end_turn"}}}}"#
        )
        .expect("write");
    }
    file.flush().expect("flush");
}

fn median(mut took: Vec<Duration>) -> Duration {
    took.sort();
    took[took.len() / 2]
}

/// `cmux agent search` over one chat of 10k and of 100k transcript lines: reading its transcript
/// per query (before) and answering from the held text (after). The bar: the held answer at 100k
/// within 3x of 10k (plus 1 ms of timer noise), so cost that grows with the transcript fails.
/// `cargo test -p acpmux --release --lib text_held -- --ignored --nocapture`.
#[test]
#[ignore = "bench: prints chats_search per query at 10k and 100k transcript lines"]
fn agent_search_bench_10k_vs_100k_lines() {
    const ROUNDS: usize = 9;
    let dir = tempfile::tempdir().expect("dir");
    let mut held_at = Vec::new();
    for lines in [10_000, 100_000] {
        let path = dir.path().join(format!("chat-{lines}.jsonl"));
        write_chat(&path, lines);
        let chat = chat(&format!("s{lines}"), path, 1, AdapterKind::ClaudeCode);
        let text = index();
        text.update(std::slice::from_ref(&chat), &|entry| transcript_turns(entry).ok());
        for query in ["zephyrine", "zqxjvkw"] {
            let needle = Needle::parse(query).expect("words");
            let (mut read, mut held) = (Vec::new(), Vec::new());
            let (mut read_hit, mut held_hit) = (None, None);
            for _ in 0..ROUNDS {
                let started = Instant::now();
                read_hit = find(&needle, &transcript_turns(&chat.entry).expect("turns"));
                read.push(started.elapsed());
                let started = Instant::now();
                held_hit = text.find_current(&[&chat.entry], &needle).into_values().next();
                held.push(started.elapsed());
            }
            let held_hit = held_hit.expect("the chat is held");
            assert_eq!(
                read_hit.as_ref().map(|h| (h.turn, h.role, &h.snippet)),
                held_hit.as_ref().map(|h| (h.turn, h.role, &h.snippet)),
                "{query} at {lines} lines: the same newest hit"
            );
            let (read, held) = (median(read), median(held));
            println!(
                "agent search bench: {lines} lines, {query}: transcript read {read:?}, held {held:?}"
            );
            held_at.push((lines, query, held));
        }
        let _ = std::fs::remove_file(&text.path);
    }
    for query in ["zephyrine", "zqxjvkw"] {
        let at =
            |n: usize| held_at.iter().find(|(l, q, _)| *l == n && *q == query).map(|(_, _, d)| *d);
        let (small, large) = (at(10_000).expect("10k"), at(100_000).expect("100k"));
        let bound = small.mul_f64(3.0) + Duration::from_millis(1);
        assert!(large <= bound, "{query}: held at 100k {large:?} past 3x of 10k {small:?}");
    }
}
