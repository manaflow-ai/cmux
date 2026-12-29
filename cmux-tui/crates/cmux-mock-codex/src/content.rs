//! Made-up text for the mock's turns: file paths, shell commands and their output, web queries,
//! reasoning, plans and markdown answers, plus a file edit as before/after text and its unified
//! diff. Nothing here is read from disk or the network.

use crate::rng::Rng;

pub const FILES: [&str; 16] = [
    "src/net/retry.rs",
    "src/net/backoff.rs",
    "src/store/workspace.rs",
    "src/store/snapshot.rs",
    "src/ui/sidebar.tsx",
    "src/ui/chat/composer.tsx",
    "Sources/App/WorkspaceList.swift",
    "Sources/App/AgentChatView.swift",
    "crates/link/src/session.rs",
    "crates/link/src/frame.rs",
    "scripts/release.sh",
    "tests/retry_test.rs",
    "docs/ARCHITECTURE.md",
    "package.json",
    "Cargo.toml",
    "web/app/api/route.ts",
];

pub const SEARCHES: [&str; 8] = [
    "retry_after",
    "fn reconnect",
    "TODO(stress)",
    "WorkspaceList",
    "useComposer",
    "backoff_ms",
    "SessionFrame",
    "flaky",
];

pub const RUNS: [(&str, &str); 10] = [
    (
        "cargo test -p link --lib",
        "running 48 tests\n........................................\n........\ntest result: ok. 48 passed; 0 failed; 0 ignored\n",
    ),
    (
        "cargo clippy --all-targets",
        "    Checking link v0.4.2\n    Finished `dev` profile in 6.41s\n",
    ),
    (
        "npm test -- --run composer",
        " RUN  v3.2.4\n ✓ composer.test.tsx (12 tests) 214ms\n Test Files  1 passed (1)\n      Tests  12 passed (12)\n",
    ),
    ("git status --short", " M src/net/retry.rs\n M tests/retry_test.rs\n?? notes.md\n"),
    (
        // retry-prompt-ok: fake `git log` output a mock tool call prints, not a prompt the person answers.
        "git log --oneline -5",
        "a1b2c3d fix: keep the retry budget per host\n9f8e7d6 test: cover jittered backoff\n5a4b3c2 chore: bump link to 0.4.2\n1d2e3f4 feat: resume a session after sleep\n0c9b8a7 docs: retry policy\n",
    ),
    (
        "swift build -c debug",
        "Building for debugging...\n[112/112] Compiling App WorkspaceList.swift\nBuild complete! (18.20s)\n",
    ),
    (
        "ls -la src/net",
        "total 48\n-rw-r--r--  1 dev  staff  6120 retry.rs\n-rw-r--r--  1 dev  staff  2210 backoff.rs\n-rw-r--r--  1 dev  staff  1033 mod.rs\n",
    ),
    (
        "make lint",
        "eslint . --max-warnings 0\nprettier --check .\nAll matched files use Prettier code style!\n",
    ),
    ("pnpm tsc --noEmit", ""),
    (
        "python3 -m pytest tests -q",
        "........................                                     [100%]\n24 passed in 1.92s\n",
    ),
];

pub const FAILING_RUNS: [(&str, &str); 4] = [
    (
        "cargo test -p link retry",
        "running 6 tests\ntest retry::gives_up_after_budget ... FAILED\n\nfailures:\n    retry::gives_up_after_budget\n\nthread 'retry::gives_up_after_budget' panicked at src/net/retry.rs:88:9:\nassertion `left == right` failed\n  left: 4\n right: 3\ntest result: FAILED. 5 passed; 1 failed\n",
    ),
    (
        "npm run build",
        "> build\n> vite build\n\nerror TS2322: Type 'string | undefined' is not assignable to type 'string'.\n  src/ui/sidebar.tsx:41:7\n",
    ),
    (
        "swift test --filter WorkspaceListTests",
        "Test Suite 'WorkspaceListTests' started\n/Sources/App/WorkspaceList.swift:203: error: XCTAssertEqual failed: (\"499\") is not equal to (\"500\")\nTest Suite 'WorkspaceListTests' failed\n",
    ),
    ("./scripts/release.sh --dry-run", "release: refusing a dirty tree (2 files changed)\n"),
];

pub const QUERIES: [&str; 8] = [
    "exponential backoff with full jitter",
    "UICollectionView diffable data source 500 items performance",
    "tokio select cancellation safety",
    "SwiftUI List scroll position restore iOS 26",
    "zstd streaming frame size recommendations",
    "WebSocket close code 1006 meaning",
    "rust serde_json RawValue borrow",
    "git worktree prune stale",
];

pub const PROMPTS: [&str; 16] = [
    "Fix the flaky retry test and keep the per-host budget.",
    "Why does the workspace list jump when a row updates? Fix it.",
    "Add a backoff cap and a test for it.",
    "Refactor the composer so drafts survive a relaunch.",
    "Find every TODO(stress) and resolve the easy ones.",
    "Make the release script refuse a dirty tree, with a clear message.",
    "Profile the snapshot diff and cut its allocations.",
    "Review this branch and list risky changes.",
    "Port the reconnect fix from the Mac client to the link crate.",
    "Write docs for the retry policy.",
    "The sidebar shows a stale unread dot. Track it down.",
    "Speed up cargo test for the link crate.",
    "Plan the migration of the session store to the new schema.",
    "Bump dependencies and fix what breaks.",
    "Add tracing around frame decode errors.",
    "Make the chat view keep its scroll position on new messages.",
];

pub const TITLES: [&str; 16] = [
    "Flaky retry test",
    "List jump on row update",
    "Backoff cap",
    "Composer drafts",
    "Resolve stress TODOs",
    "Release script guard",
    "Snapshot diff allocs",
    "Branch review",
    // retry-prompt-ok: made-up chat titles for the mock Codex, not a prompt the person answers.
    "Reconnect port",
    "Retry policy docs",
    "Stale unread dot",
    "Faster link tests",
    "Session store plan",
    "Dependency bump",
    "Frame decode tracing",
    "Chat scroll anchor",
];

const THOUGHTS: [&str; 10] = [
    "**Locating the code path**\n\nThe retry loop lives in `src/net/retry.rs`; the budget is read once per request, which explains why a second host shares it.",
    "**Checking the tests first**\n\nBefore changing anything I want the failing assertion and the seed it ran with.",
    "**Comparing both clients**\n\nThe Mac client resets the timer on reconnect; the link crate does not. That is likely the difference.",
    "**Weighing two fixes**\n\nKeeping the budget in the session is simpler, but a per-host map survives reconnects. I'll go with the map.",
    "**Reading the diff source**\n\nThe snapshot diff clones every row before comparing. Borrowing would avoid most of the allocations.",
    "**Scoping the change**\n\nOnly two call sites read the cap, so the change stays small.",
    "**Looking for prior art**\n\nThere is already a jitter helper in `backoff.rs`; reuse it rather than adding another.",
    "**Verifying assumptions**\n\nThe list identity uses the workspace id, so a title change should not reorder rows. Something else moves them.",
    "**Planning the test**\n\nA deterministic clock makes the backoff test independent of the machine's speed.",
    "**Double-checking edge cases**\n\nA zero cap must mean no retries, not an infinite loop.",
];

const OPENERS: [&str; 6] = [
    "I'll start by reading the relevant files.",
    "Let me look at how this is wired first.",
    "Checking the current behavior before changing anything.",
    "I'll reproduce it, then fix it.",
    "First I'll find where this is decided.",
    "Reading the tests to see what is expected.",
];

const CLOSERS: [&str; 8] = [
    "## Summary\n\nThe retry budget is now kept **per host**, so one slow host no longer starves the others.\n\n- `src/net/retry.rs`: a `HashMap<Host, Budget>` replaces the shared counter\n- `tests/retry_test.rs`: a test with a fixed clock\n\n```rust\nlet budget = self.budgets.entry(host).or_insert_with(Budget::default);\n```\n\nAll 48 tests pass.",
    "## What changed\n\n1. Rows keep a stable identity, so an update no longer moves them.\n2. The diff runs off the main thread.\n\n| Before | After |\n|---|---|\n| 38 ms per update | 4 ms per update |\n\nI ran the list with 500 rows to check.",
    "Done. The cap is configurable (`backoff.max_ms`, default 30 000) and covered by `caps_the_delay`. Nothing else reads the old constant.",
    "## Findings\n\n- **High:** `release.sh` pushes before the tag is verified.\n- **Medium:** the composer drops a draft when the app is killed mid-save.\n- **Low:** two unused imports in `sidebar.tsx`.\n\nI fixed the low one; the other two need a decision.",
    "I couldn't reproduce the stale dot on the current head. It came from a cached `unread` flag that the last refactor already removed, so there's nothing left to change.",
    "Added `tracing::warn!` with the frame length and the decoder state at each error site. Logs stay quiet on the happy path.",
    "## Plan\n\n- [x] Read the current schema\n- [x] Write the migration\n- [ ] Backfill old sessions\n- [ ] Remove the old reader after one release\n\nThe first two are in this change.",
    "The scroll position now stays anchored to the last visible message when new ones arrive, unless you were already at the bottom.",
];

pub fn thought(rng: &mut Rng) -> &'static str {
    rng.pick(&THOUGHTS)
}

pub fn opener(rng: &mut Rng) -> &'static str {
    rng.pick(&OPENERS)
}

pub fn closer(rng: &mut Rng) -> &'static str {
    rng.pick(&CLOSERS)
}

/// A long markdown answer: `sections` headed sections, for long transcripts.
pub fn long_answer(rng: &mut Rng, sections: usize) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(sections.saturating_mul(260));
    for i in 0..sections {
        let _ = write!(out, "## Part {}\n\n{}\n\n", i + 1, closer(rng));
    }
    out
}

/// Plan steps as Codex's `turn/plan/updated` names them, and as a markdown checklist.
pub fn plan_steps(rng: &mut Rng) -> Vec<String> {
    let all = [
        "Reproduce the failure",
        "Read the retry loop",
        "Keep the budget per host",
        "Add a test with a fixed clock",
        "Run the link crate's tests",
        "Update the docs",
    ];
    let n = rng.range(3, all.len() as u64) as usize;
    all.iter().take(n).map(|s| (*s).to_owned()).collect()
}

/// One file edit: (before, after, unified diff of one hunk). The before text is a small source
/// file; the after text changes two lines and adds one.
pub fn edit(rng: &mut Rng, path: &str) -> (String, String, String) {
    use std::fmt::Write as _;
    let n = rng.range(8, 18) as usize;
    let lang_comment = if path.ends_with(".rs")
        || path.ends_with(".swift")
        || path.ends_with(".ts")
        || path.ends_with(".tsx")
    {
        "//"
    } else {
        "#"
    };
    let at = rng.range(2, (n - 3) as u64) as usize;
    let lo = at.saturating_sub(2);
    let hi_old = (at + 3).min(n);

    let line_est = lang_comment.len() + path.len() + 14;
    let mut before = String::with_capacity(n * line_est);
    let mut after = String::with_capacity((n + 1) * (line_est + 32));
    let mut diff = String::with_capacity(32 + (hi_old - lo + 2) * (line_est + 32));
    let _ = writeln!(diff, "@@ -{},{} +{},{} @@", lo + 1, hi_old - lo, lo + 1, hi_old - lo + 1);

    for i in 0..n {
        let line_no = i + 1;
        let _ = writeln!(before, "{lang_comment} line {line_no} of {path}");
        if i == at {
            let _ = writeln!(
                after,
                "{lang_comment} changed: keep the budget per host (line {line_no})"
            );
            let _ = writeln!(after, "{lang_comment} added: cap the delay at backoff.max_ms");
        } else {
            let _ = writeln!(after, "{lang_comment} line {line_no} of {path}");
        }
        if i >= lo && i < hi_old {
            if i == at {
                let _ = writeln!(diff, "-{lang_comment} line {line_no} of {path}");
                let _ = writeln!(
                    diff,
                    "+{lang_comment} changed: keep the budget per host (line {line_no})"
                );
                let _ = writeln!(diff, "+{lang_comment} added: cap the delay at backoff.max_ms");
            } else {
                let _ = writeln!(diff, " {lang_comment} line {line_no} of {path}");
            }
        }
    }
    (before, after, diff)
}
