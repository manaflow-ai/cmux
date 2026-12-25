use super::*;
use serde_json::json;

fn refused() -> RpcError {
    RpcError::new(-32000, "remote chain refused: the sandbox canary shows no sandbox")
        .with_data(json!({"reason": REASON}))
}

/// A chain refusal is recorded under the canonical name, with its time and text; a start
/// that works clears it; any other failure leaves the record as it was.
#[test]
fn a_chain_refusal_is_recorded_and_a_start_that_works_clears_it() {
    let book = StartRefusals::default();
    let t = 1_000_000;
    book.note::<()>("Box.local", &Err(refused()), t);
    let r = book.fresh("box", t + 1).unwrap();
    assert_eq!(r.at_ms, t);
    assert!(r.why.contains("sandbox canary"), "{r:?}");
    let other = RpcError::internal("peer box timed out");
    book.note::<()>("box", &Err(other), t + 2);
    assert_eq!(book.fresh("box", t + 3).map(|r| r.at_ms), Some(t));
    book.note("box", &Ok(()), t + 4);
    assert_eq!(book.fresh("box", t + 5), None);
    // A forwarded start's refusal keeps only the refusal itself, not the command after it.
    let forwarded = RpcError::new(
        -32000,
        "refused by box: remote chain refused: canary; nothing was started. Instead:\n\
             acpmux new\nrefused by box: nothing was started; the command above runs it",
    )
    .with_data(json!({"reason": REASON, "host": "box"}));
    book.note::<()>("box", &Err(forwarded), t + 6);
    assert_eq!(book.fresh("box", t + 7).unwrap().why, "remote chain refused: canary");
    // A failure that is no chain refusal records nothing.
    book.note::<()>("vm", &Err(RpcError::internal("no")), t);
    assert_eq!(book.fresh("vm", t), None);
    // Nor does a refusal of the start's own inputs: only the host's kind is recorded.
    let start = RpcError::new(-32000, "remote start refused: a remote chain needs a session id")
        .with_data(json!({"reason": START_REASON}));
    book.note::<()>("vm", &Err(start), t);
    assert_eq!(book.fresh("vm", t), None);
}

/// An answer that comes before the start (a durable dispatch) clears nothing, yet its
/// refusal is recorded.
#[test]
fn an_answer_before_the_start_clears_no_record() {
    let book = StartRefusals::default();
    book.record("box", 0, "remote chain refused: x");
    book.note_answer("box", &Ok(()), false, 1);
    assert!(book.fresh("box", 2).is_some(), "an Ok before the start cleared the record");
    book.note_answer("vm", &Err::<(), _>(refused()), false, 3);
    assert!(book.fresh("vm", 4).is_some());
    book.note_answer("box", &Ok(()), true, 5);
    assert_eq!(book.fresh("box", 6), None);
}

/// A record keeps a machine out for 30 minutes, then lapses by itself.
#[test]
fn a_refusal_is_fresh_for_thirty_minutes() {
    let book = StartRefusals::default();
    book.record("box", 0, "remote chain refused: x");
    assert!(book.fresh("box", FRESH_MS - 1).is_some());
    assert_eq!(book.fresh("box", FRESH_MS), None);
    assert_eq!(book.fresh("box", 0), None, "a stale record is dropped");
}

/// The book holds at most `MAX` machines, dropping the oldest, and a long text is cut.
#[test]
fn the_book_is_bounded() {
    let book = StartRefusals::default();
    for i in 0..(MAX as u64 + 5) {
        book.record(&format!("h{i}"), 10 + i, &"x".repeat(2 * WHY_CHARS));
    }
    assert_eq!(book.map().len(), MAX);
    assert_eq!(book.fresh("h0", 20), None);
    let last = book.fresh(&format!("h{}", MAX + 4), 20).unwrap();
    assert_eq!(last.why.chars().count(), WHY_CHARS);
    let line = line(&last, 10 + MAX as u64 + 4 + 5 * 60_000);
    assert!(line.starts_with("its remote chain refused a start at 1970-01-01T00:00:00"), "{line}");
    assert!(line.contains("(5 min ago;"), "{line}");
}

/// Every code a start can end with is in `start_refusal_codes.json`, in the one group that says what
/// a person can do about it: `final` (the app has a sentence for it, startRefusedText.test.ts),
/// `retry` (a later start can get past it, or its cause is not known), or `elsewhere` (a chat start
/// from the app never ends with it). A code added here without its group would read as the app's
/// general "Try again", which is wrong for a refusal that stays.
#[test]
fn every_start_code_is_in_the_apps_list() {
    use std::collections::BTreeSet;
    const FAMILIES: [&str; 8] =
        ["remote.", "start.", "trust.", "harness.", "route.", "session_new.", "peer_", "model."];
    fn sources(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            if path.is_dir() {
                if name != "tests" && !name.ends_with("_tests") {
                    sources(&path, out);
                }
            } else if name.ends_with(".rs") && name != "tests.rs" && !name.ends_with("_tests.rs") {
                out.push(path);
            }
        }
    }
    let list: Value = serde_json::from_str(include_str!("start_refusal_codes.json")).unwrap();
    let listed: BTreeSet<&str> = ["final", "retry", "elsewhere"]
        .iter()
        .flat_map(|group| list[group].as_array().unwrap())
        .map(|code| code.as_str().unwrap())
        .collect();
    let mut files = Vec::new();
    sources(&std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src"), &mut files);
    assert!(files.len() > 100, "the sources are not here: {}", files.len());
    let mut missing = BTreeSet::new();
    for file in &files {
        let text = std::fs::read_to_string(file).unwrap();
        // A code is given as `"reason": "CODE"`, as a `const NAME: &str = "CODE"`, as a match arm's
        // value (`start_reason.rs`) or a typed error's `Some("CODE")`.
        for line in text.lines().filter(|line| !line.trim_start().starts_with("//")) {
            let (mut rest, mut key) = (line, "");
            while let Some(at) = rest.find('"') {
                let (before, after) = (&rest[..at], &rest[at + 1..]);
                let Some(end) = after.find('"') else { break };
                let (code, tail) = (&after[..end], &after[end + 1..]);
                let before = before.trim_end();
                // `peer_*` also names events and states, so it counts as a code only as a `reason`.
                let reason = key == "reason" && before == ":";
                let given = reason
                    || before.ends_with("&str =")
                    || before.ends_with("=>")
                    || before.ends_with("Some(");
                let word = |c: char| c.is_ascii_lowercase() || c == '_' || c == '.';
                let is_code = code.chars().all(word)
                    && FAMILIES.iter().any(|f| code.starts_with(f) && code.len() > f.len())
                    && code.matches('.').count() <= 1;
                if given
                    && (reason || !code.starts_with("peer_"))
                    && is_code
                    && !listed.contains(code)
                {
                    missing.insert(format!("{code} ({})", file.display()));
                }
                (rest, key) = (tail, code);
            }
        }
    }
    for kind in [
        crate::recovery::kind::DISK_FULL,
        crate::recovery::kind::PEER_UNREACHABLE,
        crate::recovery::kind::DAEMON_RESTARTING,
        crate::recovery::kind::VERSION_INCOMPATIBLE,
        crate::recovery::kind::SPAWN_FAILED,
        crate::recovery::kind::AUTH_SIGNED_OUT,
        crate::launch_policy::DISABLED_REASON,
        REASON,
        START_REASON,
    ] {
        assert!(listed.contains(kind), "{kind}");
    }
    assert!(
        missing.is_empty(),
        "add each to `final`, `retry` or `elsewhere` in start_refusal_codes.json: {missing:#?}"
    );
}
