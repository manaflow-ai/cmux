//! `cmux-redact`: reads text on stdin and writes it to stdout with known secret shapes masked.
//!
//! The matcher is acpmux's `secret_scan::mask` (gitleaks' rule set plus cmux's own), used as a
//! library, so there is a single rule set and no second copy to drift. The text is
//! handled one line at a time (a transcript is JSONL), so memory stays flat for any size. A line
//! that is not valid UTF-8 is decoded lossily first: a masker must never pass bytes it could not
//! read. Exit status is 0 on success and 1 on an I/O error; the output is then incomplete and the
//! caller must discard it.

use cmux_redact::secret_scan;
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

/// Redacts all of `input` into `output`.
pub fn redact_stream<R: BufRead, W: Write>(mut input: R, output: W) -> io::Result<()> {
    let mut output = BufWriter::with_capacity(256 * 1024, output);
    let mut line = Vec::new();
    let mut out = Vec::new();
    loop {
        line.clear();
        if input.read_until(b'\n', &mut line)? == 0 {
            break;
        }
        if line.iter().all(u8::is_ascii_whitespace) {
            output.write_all(&line)?;
            continue;
        }
        if let Ok(text) = std::str::from_utf8(&line) {
            if text.trim().is_empty() {
                output.write_all(&line)?;
                continue;
            }
            let found = secret_scan::find(text);
            if found.is_empty() {
                output.write_all(&line)?;
                continue;
            }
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
            output.write_all(&out)?;
        } else {
            out.clear();
            let text = String::from_utf8_lossy(&line);
            if text.trim().is_empty() {
                output.write_all(text.as_bytes())?;
            } else {
                secret_scan::mask_into(&text, &mut out);
                output.write_all(&out)?;
            }
        }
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
