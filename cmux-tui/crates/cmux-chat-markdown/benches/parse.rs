//! The chat transcript's parse cost: a long agent reply (headings, lists, code fences, a table,
//! prose) parsed whole, as the Home transcript does for each message. Prints the median of 2000.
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

fn main() {
    let text = reply();
    const N: usize = 2000;
    let mut samples = Vec::with_capacity(N);
    for _ in 0..N {
        let start = Instant::now();
        std::hint::black_box(parse(std::hint::black_box(&text), &DefaultPolicy));
        samples.push(start.elapsed().as_nanos());
    }
    samples.sort_unstable();
    println!(
        "parse {} KiB reply: n={N} median={} us p99={} us",
        text.len() / 1024,
        samples[N / 2] / 1000,
        samples[N * 99 / 100] / 1000
    );
}
