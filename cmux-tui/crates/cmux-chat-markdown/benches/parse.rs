//! The chat transcript's parse cost: a long agent reply (headings, lists, code fences, a table,
//! prose) parsed whole, as the Home transcript does for each message, plus the worst-case
//! inputs for the inline fast paths (scripts/measure/worst-case-inputs.md): pathological
//! emphasis and a backtick staircase. Prints the median and p99 of each.
use cmux_chat_markdown::{DefaultPolicy, parse};
use std::time::Instant;

fn reply() -> String {
    let mut s = String::new();
    for i in 0..40 {
        s.push_str(&format!("## Step {i}: what changed\n\n"));
        s.push_str("The daemon now keeps **one** buffer per session and writes it with a single `write_all`, so a burst of updates costs one syscall instead of one per line. See [the PR](https://github.com/manaflow-ai/cmux/pull/1) for the numbers.\n\n");
        s.push_str("- first item with `inline code` and *emphasis*\n- second item, a longer one that wraps past eighty columns of text in the pane\n- third\n\n");
        s.push_str("```rust\nfn main() {\n    let mut out = Vec::new();\n    for line in text.lines() {\n        out.push(line.to_owned());\n    }\n}\n```\n\n");
        s.push_str("| stage | before | after |\n|---|---:|---:|\n| send | 1.2 ms | 0.8 ms |\n| render | 3.4 ms | 2.1 ms |\n\n");
    }
    s
}

/// 4096 unmatched openers `*a`: every closer search walks back over every opener (the openers
/// bottom keeps it linear).
fn emphasis_openers() -> String {
    "*a".repeat(4096)
}

/// 2048 `**a* ` runs: each closer matches part of an opener, so marks pile up on the same nodes.
fn emphasis_partial() -> String {
    "**a* ".repeat(2048)
}

/// A backtick staircase: runs of 1..=200 backticks, each unmatched, so every opener's closer
/// scan walks the rest of the line (quadratic without the unclosed-length tracking).
fn backtick_staircase() -> String {
    (1..=200).map(|k| "`".repeat(k) + "x").collect()
}

fn measure(name: &str, text: &str, n: usize) {
    let mut samples = Vec::with_capacity(n);
    for _ in 0..n {
        let start = Instant::now();
        std::hint::black_box(parse(std::hint::black_box(text), &DefaultPolicy));
        samples.push(start.elapsed().as_nanos());
    }
    samples.sort_unstable();
    let at = |q: usize| samples.get(n * q / 100).copied().unwrap_or_default() / 1000;
    println!(
        "parse {name} ({} KiB): n={n} median={} us p99={} us",
        text.len() / 1024,
        at(50),
        at(99)
    );
}

fn main() {
    measure("reply", &reply(), 2000);
    measure("emphasis_openers", &emphasis_openers(), 200);
    measure("emphasis_partial", &emphasis_partial(), 200);
    measure("backtick_staircase", &backtick_staircase(), 200);
}
