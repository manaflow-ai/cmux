//! How small can a phone's chat messages get on the link (ultra-connectivity P11)?
//!
//! `cargo run -p cmux-bundle --example msg_compress --release -- TRAIN_DIR... -- TEST_FILE...`
//!
//! Each NDJSON line of an acpmux session's `events/*.ndjson` is one message the phone reads. Today the
//! link sends a message under 16 KiB as text and deflates larger ones (cmux-mobile-host
//! `link_deflate.rs`). Compared, per message, in order, over the test files:
//! - `deflate-each`: every message deflated alone;
//! - `zstd-each`: every message zstd'd alone;
//! - `zstd-dict`: alone, with a dictionary trained on the TRAIN_DIR sessions (a dictionary shipped in the
//!   app must be trained on non-private samples; this run says what one could reach);
//! - `deflate-stream` / `zstd-stream`: one compressor for the whole channel, flushed after each message,
//!   so earlier messages are the dictionary (no shipped dictionary, nothing private leaves the pair).
//!
//! Prints one JSON line per method: total bytes, ratio to raw, and compress µs per message.

use flate2::Compression;
use flate2::write::DeflateEncoder;
use std::io::{BufRead, Write};
use std::path::Path;
use std::time::Instant;

type BenchResult<T> = Result<T, Box<dyn std::error::Error>>;

fn lines(path: &Path, cap: usize) -> BenchResult<Vec<Vec<u8>>> {
    let f = std::io::BufReader::new(std::fs::File::open(path)?);
    Ok(f.split(b'\n').map_while(Result::ok).filter(|l| !l.is_empty()).take(cap).collect())
}

fn deflate(b: &[u8]) -> BenchResult<usize> {
    let mut e = DeflateEncoder::new(Vec::new(), Compression::fast());
    e.write_all(b)?;
    Ok(e.finish()?.len())
}

fn report(name: &str, raw: usize, bytes: usize, n: usize, t: Instant) {
    println!(
        "{{\"method\":\"{name}\",\"bytes\":{bytes},\"ratio\":{:.4},\"us_per_msg\":{:.1}}}",
        bytes as f64 / raw as f64,
        t.elapsed().as_secs_f64() * 1e6 / n as f64
    );
}

fn main() -> BenchResult<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let split = args.iter().position(|a| a == "--").ok_or("TRAIN_DIR... -- TEST_FILE...")?;
    let train_dirs = args.get(..split).ok_or("missing train dirs")?;
    let test_files = args.get(split.saturating_add(1)..).ok_or("missing test files")?;

    let mut samples: Vec<Vec<u8>> = Vec::new();
    for dir in train_dirs {
        let mut files: Vec<_> =
            std::fs::read_dir(dir)?.filter_map(|e| e.ok()).map(|e| e.path()).collect();
        files.sort();
        for f in files {
            samples.extend(lines(&f, 20_000)?);
        }
    }
    let dict = zstd::dict::from_samples(&samples, 110 << 10)?;
    eprintln!("dictionary {} bytes from {} samples", dict.len(), samples.len());

    let mut msgs: Vec<Vec<u8>> = Vec::new();
    for f in test_files {
        msgs.extend(lines(Path::new(f), 50_000)?);
    }
    let raw: usize = msgs.iter().map(Vec::len).sum();
    let n = msgs.len();
    let small = msgs.iter().filter(|m| m.len() < 16 << 10).count();
    eprintln!("{n} messages, {raw} bytes, {small} under 16 KiB (sent as text today)");
    report("raw", raw, raw, n, Instant::now());

    let t = Instant::now();
    let mut today = 0usize;
    for m in &msgs {
        let contrib =
            if m.len() < 16 << 10 { m.len() } else { deflate(m)?.min(m.len()).saturating_add(9) };
        today = today.saturating_add(contrib);
    }
    report("today (text <16KiB, deflate above)", raw, today, n, t);

    let t = Instant::now();
    let mut b = 0usize;
    for m in &msgs {
        b = b.saturating_add(deflate(m)?);
    }
    report("deflate-each", raw, b, n, t);

    let t = Instant::now();
    let mut b = 0usize;
    for m in &msgs {
        b = b.saturating_add(zstd::bulk::compress(m, 3)?.len());
    }
    report("zstd-each", raw, b, n, t);

    let t = Instant::now();
    let mut c = zstd::bulk::Compressor::with_dictionary(3, &dict)?;
    let mut b = 0usize;
    for m in &msgs {
        b = b.saturating_add(c.compress(m)?.len());
    }
    report("zstd-dict", raw, b, n, t);

    let t = Instant::now();
    let mut e = DeflateEncoder::new(Vec::new(), Compression::fast());
    let mut b = 0usize;
    for m in &msgs {
        e.write_all(m)?;
        e.flush()?;
        b = b.saturating_add(e.get_ref().len());
        e.get_mut().clear();
    }
    report("deflate-stream (context kept, sync flush)", raw, b, n, t);

    let t = Instant::now();
    let mut z = zstd::stream::write::Encoder::new(Vec::new(), 3)?;
    z.window_log(std::env::var("WLOG").ok().and_then(|v| v.parse().ok()).unwrap_or(23))?;
    let mut b = 0usize;
    for m in &msgs {
        z.write_all(m)?;
        z.flush()?;
        b = b.saturating_add(z.get_ref().len());
        z.get_mut().clear();
    }
    report("zstd-stream (context kept, flush)", raw, b, n, t);

    let t = Instant::now();
    let mut z = zstd::stream::write::Encoder::with_dictionary(Vec::new(), 3, &dict)?;
    z.window_log(std::env::var("WLOG").ok().and_then(|v| v.parse().ok()).unwrap_or(23))?;
    let mut b = 0usize;
    for m in &msgs {
        z.write_all(m)?;
        z.flush()?;
        b = b.saturating_add(z.get_ref().len());
        z.get_mut().clear();
    }
    report("zstd-stream + dict", raw, b, n, t);
    Ok(())
}
