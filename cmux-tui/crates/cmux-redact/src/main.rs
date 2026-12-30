//! `cmux-redact`: reads text on stdin and writes it to stdout with known secret shapes masked.
//!
//! The matcher is acpmux's `secret_scan::mask` (gitleaks' rule set plus cmux's own), used as a
//! library, so there is a single rule set and no second copy to drift. The text is
//! handled one line at a time (a transcript is JSONL), so memory stays flat for any size. A line
//! that is not valid UTF-8 is decoded lossily first: a masker must never pass bytes it could not
//! read. Exit status is 0 on success and 1 on an I/O error; the output is then incomplete and the
//! caller must discard it.

use cmux_redact::secret_scan;
use memchr::{memchr, memrchr};
use std::io::{self, BufRead, BufWriter, Write};
use std::process::ExitCode;

/// Masks one line (with its trailing newline, if any) into `out`.
pub fn redact_line(line: &[u8], out: &mut Vec<u8>) {
    if line.iter().all(u8::is_ascii_whitespace) {
        out.extend_from_slice(line);
        return;
    }
    match std::str::from_utf8(line) {
        Ok(text) => {
            if text.trim().is_empty() {
                out.extend_from_slice(line);
                return;
            }
            secret_scan::mask_into(text, out);
        }
        Err(_) => {
            let text = String::from_utf8_lossy(line);
            if text.trim().is_empty() {
                out.extend_from_slice(text.as_bytes());
                return;
            }
            secret_scan::mask_into(&text, out);
        }
    }
}

/// Formats `text` with `found` secrets masked into `out` and writes to `output`.
fn write_masked_found<W: Write>(
    text: &str,
    found: &[secret_scan::Found],
    out: &mut Vec<u8>,
    output: &mut W,
) -> io::Result<()> {
    out.clear();
    let mut at = 0;
    for f in found {
        out.extend_from_slice(text.get(at..f.range.start).unwrap_or_default().as_bytes());
        out.push(b'[');
        out.extend_from_slice(f.label.as_bytes());
        out.push(b']');
        at = f.range.end;
    }
    out.extend_from_slice(text.get(at..).unwrap_or_default().as_bytes());
    output.write_all(out)
}

/// Writes one complete line (valid or invalid UTF-8) to `output` using `out` as scratch only when
/// masking or lossy UTF-8 decoding is needed.
fn write_redacted_line<W: Write>(line: &[u8], out: &mut Vec<u8>, output: &mut W) -> io::Result<()> {
    if line.iter().all(u8::is_ascii_whitespace) {
        return output.write_all(line);
    }
    if let Ok(text) = std::str::from_utf8(line) {
        if text.trim().is_empty() {
            return output.write_all(line);
        }
        let found = secret_scan::find(text);
        if found.is_empty() {
            return output.write_all(line);
        }
        write_masked_found(text, &found, out, output)
    } else {
        out.clear();
        let text = String::from_utf8_lossy(line);
        if text.trim().is_empty() {
            output.write_all(text.as_bytes())
        } else {
            secret_scan::mask_into(&text, out);
            output.write_all(out)
        }
    }
}

/// Redacts all of `input` into `output`.
///
/// Scans complete lines directly out of `input.fill_buf()` with zero per-line copy and coalesces
/// consecutive clean lines into a single `write_all`, falling back to a line buffer only for
/// lines that straddle a buffer refill boundary.
pub fn redact_stream<R: BufRead, W: Write>(mut input: R, output: W) -> io::Result<()> {
    let mut output = BufWriter::with_capacity(256 * 1024, output);
    let mut line_buf = Vec::new();
    let mut out = Vec::new();
    loop {
        let available = input.fill_buf()?;
        if available.is_empty() {
            break;
        }
        if !line_buf.is_empty() {
            match memchr(b'\n', available) {
                Some(nl) => {
                    let take = nl.saturating_add(1);
                    if let Some(part) = available.get(..take) {
                        line_buf.extend_from_slice(part);
                    }
                    input.consume(take);
                    write_redacted_line(&line_buf, &mut out, &mut output)?;
                    line_buf.clear();
                    continue;
                }
                None => {
                    let len = available.len();
                    line_buf.extend_from_slice(available);
                    input.consume(len);
                    continue;
                }
            }
        }
        // Fast zero-copy path: validate UTF-8 once over all complete lines in `available`,
        // then test line-aligned ~16 KiB blocks with `block_definitely_clean` (4-way ILP DFA)
        // to skip clean blocks without per-line splitting or per-line `find()` calls.
        let mut clean_start = 0usize;
        let consumed = memrchr(b'\n', available).map_or(0, |last_nl| last_nl.saturating_add(1));
        if consumed > 0
            && let Some(complete) = available.get(..consumed)
        {
            if let Ok(complete_str) = std::str::from_utf8(complete) {
                const BLOCK_TARGET: usize = 16 * 1024;
                let mut block_start = 0usize;
                while block_start < consumed {
                    let probe = block_start.saturating_add(BLOCK_TARGET);
                    let block_end = if probe >= consumed {
                        consumed
                    } else {
                        complete
                            .get(probe..)
                            .and_then(|tail| memchr(b'\n', tail))
                            .map_or(consumed, |off| probe.saturating_add(off).saturating_add(1))
                    };
                    let block = complete.get(block_start..block_end).unwrap_or_default();
                    if !secret_scan::block_definitely_clean(block) {
                        let mut pos = block_start;
                        while pos < block_end
                            && let Some(rest) = complete.get(pos..block_end)
                            && let Some(nl) = memchr(b'\n', rest)
                        {
                            let line_end = pos.saturating_add(nl).saturating_add(1);
                            let line_bytes = complete.get(pos..line_end).unwrap_or_default();
                            if !line_bytes.iter().all(u8::is_ascii_whitespace)
                                && let Some(text) = complete_str.get(pos..line_end)
                                && !text.trim().is_empty()
                            {
                                let found = secret_scan::find(text);
                                if !found.is_empty() {
                                    if clean_start < pos
                                        && let Some(clean_run) = available.get(clean_start..pos)
                                    {
                                        output.write_all(clean_run)?;
                                    }
                                    write_masked_found(text, &found, &mut out, &mut output)?;
                                    clean_start = line_end;
                                }
                            }
                            pos = line_end;
                        }
                    }
                    block_start = block_end;
                }
            } else {
                let mut pos = 0usize;
                while let Some(rest) = complete.get(pos..)
                    && let Some(nl) = memchr(b'\n', rest)
                {
                    let line_end = pos.saturating_add(nl).saturating_add(1);
                    let line = complete.get(pos..line_end).unwrap_or_default();
                    if !line.iter().all(u8::is_ascii_whitespace) {
                        match std::str::from_utf8(line) {
                            Ok(text) => {
                                if !text.trim().is_empty() {
                                    let found = secret_scan::find(text);
                                    if !found.is_empty() {
                                        if clean_start < pos
                                            && let Some(clean_run) = available.get(clean_start..pos)
                                        {
                                            output.write_all(clean_run)?;
                                        }
                                        write_masked_found(text, &found, &mut out, &mut output)?;
                                        clean_start = line_end;
                                    }
                                }
                            }
                            Err(_) => {
                                if clean_start < pos
                                    && let Some(clean_run) = available.get(clean_start..pos)
                                {
                                    output.write_all(clean_run)?;
                                }
                                write_redacted_line(line, &mut out, &mut output)?;
                                clean_start = line_end;
                            }
                        }
                    }
                    pos = line_end;
                }
            }
        }
        if clean_start < consumed
            && let Some(clean_run) = available.get(clean_start..consumed)
        {
            output.write_all(clean_run)?;
        }
        if consumed < available.len() {
            if let Some(tail) = available.get(consumed..) {
                line_buf.extend_from_slice(tail);
            }
            let total = available.len();
            input.consume(total);
        } else {
            input.consume(consumed);
        }
    }
    if !line_buf.is_empty() {
        write_redacted_line(&line_buf, &mut out, &mut output)?;
    }
    output.flush()
}

fn main() -> ExitCode {
    let input = io::BufReader::with_capacity(256 * 1024, io::stdin().lock());
    match redact_stream(input, io::stdout().lock()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("cmux-redact: {error}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests;
