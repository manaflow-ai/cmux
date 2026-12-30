//! The fault trace of one run: each fault the harness injected and each step the scenario noted,
//! with the time since the run started. A failing run prints it beside its seed.

use std::fmt;
use std::sync::{Arc, Mutex};
use std::time::Instant;

/// Cheap to clone: every part of a run (the proxy, the mint, the scenario) notes into one trace.
#[derive(Clone)]
pub struct Trace {
    started: Instant,
    lines: Arc<Mutex<Vec<String>>>,
}

impl Default for Trace {
    fn default() -> Self {
        Self::new()
    }
}

impl Trace {
    pub fn new() -> Self {
        Self { started: Instant::now(), lines: Arc::default() }
    }

    /// Notes one line, stamped with the milliseconds since the run started.
    pub fn note(&self, line: impl fmt::Display) {
        use std::fmt::Write as _;
        let at = self.started.elapsed().as_millis();
        let mut buf = String::with_capacity(64);
        push_ms_prefix(&mut buf, at);
        let _ = write!(buf, "{line}");
        self.lines.lock().unwrap_or_else(|e| e.into_inner()).push(buf);
    }

    pub fn lines(&self) -> Vec<String> {
        self.lines.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

fn push_ms_prefix(out: &mut String, mut ms: u128) {
    let mut raw = [b' '; 44];
    let mut pos = 39usize;
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = raw.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(ms.wrapping_rem(10)).unwrap_or(0));
        }
        ms = ms.wrapping_div(10);
        if ms == 0 {
            break;
        }
    }
    let start = pos.min(39usize.saturating_sub(7));
    if let Some(tail) = raw.get_mut(39..44) {
        tail.copy_from_slice(b" ms  ");
    }
    if let Some(slice) = raw.get(start..44)
        && let Ok(text) = std::str::from_utf8(slice)
    {
        out.push_str(text);
    }
}

impl fmt::Display for Trace {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for line in self.lines() {
            writeln!(f, "  {line}")?;
        }
        Ok(())
    }
}
