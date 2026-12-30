//! Which stream a viewer gets for a terminal: what each program needs drawn, not a 1:1 PTY
//! mirror (Leo, 2026-11-16, about the phone: "surely we dont need to stream the [...] thing").
//! Every terminal is calculated; only an exception falls back to its bytes (Leo, 2026-11-17:
//! "Surely we can just calculate a terminal and resize whatever needs exceptions when
//! it comes Fall back if need be").
//!
//! - [`Adapter::Agent`]: Claude Code, Codex and opencode, the cell deltas of the hybrid stream
//!   ([`crate::stream`]), lean on the wire ([`crate::lean`]).
//! - [`Adapter::Lines`]: every other program (a shell, a REPL, a build, `tail -f`, a terminal
//!   whose program is not known), the same lean frames, which carry its lines (changed cells,
//!   scrolls as a shift) and its cursor. The exception is a full-screen program (the alternate
//!   screen, or mouse tracking): it goes as PTY bytes until it ends, so the viewer's terminal
//!   tracks the modes that program's input needs. [`FullScreenScan`] finds the byte where one
//!   starts.
//! - [`Adapter::Pty`]: a viewer that did not declare lean frames, the PTY bytes as before.

/// The stream a terminal's viewer gets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Adapter {
    Agent,
    Lines,
    Pty,
}

/// The agent adapters (`cmux_agent` hook `adapter.id`) drawn as cell deltas.
pub const AGENT_CLIS: &[&str] = &["claude", "claude-code", "codex", "opencode"];

impl Adapter {
    /// The adapter for a terminal whose running agent (its hook's adapter id) is `agent`. Any
    /// other terminal is calculated as lines, whatever its program.
    pub fn of(agent: Option<&str>) -> Adapter {
        if agent
            .is_some_and(|agent| matches!(agent, "claude" | "claude-code" | "codex" | "opencode"))
        {
            return Adapter::Agent;
        }
        Adapter::Lines
    }
}

/// DEC private modes that make a program full-screen for [`Adapter::Lines`]: the alternate
/// screen (47, 1047, 1049) and mouse tracking (1000, 1002, 1003).
pub const FULL_SCREEN_MODES: &[u16] = &[47, 1047, 1049, 1000, 1002, 1003];

/// DEC private modes that change what the viewer's keys and pastes send, which lean
/// frames do not carry: cursor keys (1), focus events (1004), bracketed paste (2004) and mouse
/// encodings (1005, 1006, 1015). [`FullScreenScan::take_modes`] hands their sets and resets on.
pub const INPUT_MODES: &[u16] = &[1, 1004, 2004, 1005, 1006, 1015];

/// Longest control sequence the scan keeps across writes; a longer one is not a mode set.
const MAX_HELD: usize = 64;

/// Finds the first `0x1b` (`ESC`) byte in `haystack` using AVX2 on x86_64, NEON on aarch64, or
/// 8-byte SWAR everywhere else.
#[inline]
fn find_esc(haystack: &[u8]) -> Option<usize> {
    #[cfg(target_arch = "x86_64")]
    {
        if haystack.len() >= 32 && std::arch::is_x86_feature_detected!("avx2") {
            // SAFETY: AVX2 support was verified via runtime feature detection above.
            return unsafe { find_esc_avx2(haystack) };
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        if haystack.len() >= 16 {
            // SAFETY: NEON is mandatory on aarch64 targets.
            return unsafe { find_esc_neon(haystack) };
        }
    }
    find_esc_swar(haystack)
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn find_esc_avx2(haystack: &[u8]) -> Option<usize> {
    use std::arch::x86_64::{
        __m256i, _mm256_cmpeq_epi8, _mm256_loadu_si256, _mm256_movemask_epi8, _mm256_set1_epi8,
    };
    let needle = _mm256_set1_epi8(0x1b);
    let mut i = 0usize;
    let len = haystack.len();
    let ptr = haystack.as_ptr();
    while i.saturating_add(32) <= len {
        // SAFETY: `i + 32 <= len`, so 32 bytes at `ptr.add(i)` are readable.
        let chunk = unsafe { _mm256_loadu_si256(ptr.add(i).cast::<__m256i>()) };
        let mask = _mm256_movemask_epi8(_mm256_cmpeq_epi8(chunk, needle));
        if mask != 0 {
            let bit = usize::try_from(mask.trailing_zeros()).unwrap_or(0);
            return Some(i.saturating_add(bit));
        }
        i = i.saturating_add(32);
    }
    find_esc_swar(haystack.get(i..).unwrap_or_default()).map(|rel| i.saturating_add(rel))
}

#[cfg(target_arch = "aarch64")]
unsafe fn find_esc_neon(haystack: &[u8]) -> Option<usize> {
    use std::arch::aarch64::{vceqq_u8, vdupq_n_u8, vld1q_u8, vmaxvq_u8};
    // SAFETY: NEON intrinsics are always available on aarch64.
    let needle = unsafe { vdupq_n_u8(0x1b) };
    let mut i = 0usize;
    let len = haystack.len();
    let ptr = haystack.as_ptr();
    while i.saturating_add(16) <= len {
        // SAFETY: `i + 16 <= len`, so 16 bytes at `ptr.add(i)` are readable.
        let cmp = unsafe { vceqq_u8(vld1q_u8(ptr.add(i)), needle) };
        // SAFETY: `vmaxvq_u8` operates purely on registers.
        if unsafe { vmaxvq_u8(cmp) } != 0 {
            return haystack
                .get(i..i.saturating_add(16))
                .and_then(|win| win.iter().position(|&b| b == 0x1b))
                .map(|rel| i.saturating_add(rel));
        }
        i = i.saturating_add(16);
    }
    find_esc_swar(haystack.get(i..).unwrap_or_default()).map(|rel| i.saturating_add(rel))
}

#[inline]
fn find_esc_swar(haystack: &[u8]) -> Option<usize> {
    const SPLAT: u64 = 0x1b1b_1b1b_1b1b_1b1b;
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    let mut i = 0usize;
    while let Some(chunk) = haystack.get(i..i.saturating_add(8)) {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else { break };
        let x = u64::from_le_bytes(arr) ^ SPLAT;
        let hit = x.wrapping_sub(LO) & !x & HI;
        if hit != 0 {
            let byte_off = usize::try_from(hit.trailing_zeros() >> 3).unwrap_or(0);
            return Some(i.saturating_add(byte_off));
        }
        i = i.saturating_add(8);
    }
    haystack
        .get(i..)
        .and_then(|tail| tail.iter().position(|&b| b == 0x1b))
        .map(|rel| i.saturating_add(rel))
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
enum State {
    #[default]
    Ground,
    Escape,
    /// After `ESC [`: a `?` makes it a private mode sequence.
    CsiStart,
    /// Inside `ESC [ ?`, reading parameters.
    Private,
    /// Inside another control sequence, skipped to its final byte.
    Other,
}

/// Finds where a write starts a full-screen program: a `CSI ? Pm h` that sets one of
/// [`FULL_SCREEN_MODES`], also when the sequence is split across writes.
#[derive(Debug, Clone, Default)]
pub struct FullScreenScan {
    state: State,
    /// The bytes of the sequence being read, from its `ESC`, while they may be a mode set.
    held: Vec<u8>,
    param: u32,
    hit: bool,
    /// Every parameter so far is one of [`INPUT_MODES`].
    input: bool,
    /// Input mode sets and resets (and keypad `ESC =`, `ESC >`) seen, for the viewer.
    modes: Vec<u8>,
}

/// Where in a write a full-screen program starts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FullScreenStart {
    /// The start of the sequence that came in earlier writes (they reached the screen as
    /// frames already; the viewer needs them as bytes before `bytes[at..]`).
    pub carried: Vec<u8>,
    /// Where the sequence starts in this write (0 when it started in an earlier one).
    pub at: usize,
}

impl FullScreenScan {
    pub fn new() -> FullScreenScan {
        FullScreenScan::default()
    }

    /// Reads `bytes`; `Some` at the first sequence that sets a full-screen mode, after which
    /// the scan starts over.
    pub fn scan(&mut self, bytes: &[u8]) -> Option<FullScreenStart> {
        let carried_len = self.held.len();
        // Where this write's part of the sequence being read starts.
        let mut start = 0;
        let mut started_here = false;
        let mut i = 0usize;
        while let Some(&byte) = bytes.get(i) {
            if self.state == State::Ground {
                // Fast-skip plain output runs straight to the next ESC byte via SIMD/SWAR.
                let rel = find_esc(bytes.get(i..)?)?;
                i = i.saturating_add(rel);
                self.reset();
                self.state = State::Escape;
                self.held.push(0x1b);
                start = i;
                started_here = true;
                i = i.saturating_add(1);
                continue;
            }
            if byte == 0x1b {
                self.reset();
                self.state = State::Escape;
                self.held.push(byte);
                start = i;
                started_here = true;
                i = i.saturating_add(1);
                continue;
            }
            match self.state {
                State::Ground => {}
                State::Escape => {
                    if matches!(byte, b'=' | b'>') {
                        self.modes.extend_from_slice(&[0x1b, byte]);
                    }
                    self.state = if byte == b'[' { State::CsiStart } else { State::Ground };
                }
                State::CsiStart => {
                    self.state = match byte {
                        b'?' => {
                            self.input = true;
                            State::Private
                        }
                        0x40..=0x7e => State::Ground,
                        _ => State::Other,
                    };
                }
                State::Private => match byte {
                    b'0'..=b'9' => {
                        self.param = self
                            .param
                            .saturating_mul(10)
                            .saturating_add(u32::from(byte.wrapping_sub(b'0')));
                    }
                    b';' => self.end_param(),
                    b'h' | b'l' => {
                        self.end_param();
                        if self.input && !self.hit {
                            self.modes.extend_from_slice(&self.held);
                            self.modes.push(byte);
                        }
                        if self.hit && byte == b'h' {
                            let carried = if started_here {
                                Vec::new()
                            } else {
                                self.held.get(..carried_len).map(<[u8]>::to_vec).unwrap_or_default()
                            };
                            self.reset();
                            return Some(FullScreenStart { carried, at: start });
                        }
                        self.state = State::Ground;
                    }
                    0x40..=0x7e => self.state = State::Ground,
                    _ => {}
                },
                State::Other => {
                    if (0x40..=0x7e).contains(&byte) {
                        self.state = State::Ground;
                    }
                }
            }
            if self.state == State::Ground {
                self.reset();
            } else {
                self.held.push(byte);
                if self.held.len() > MAX_HELD {
                    self.reset();
                }
            }
            i = i.saturating_add(1);
        }
        None
    }

    /// The input mode changes read since the last call, as bytes for the viewer's terminal.
    pub fn take_modes(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.modes)
    }

    fn end_param(&mut self) {
        let mode = u16::try_from(self.param).ok();
        if matches!(mode, Some(47 | 1047 | 1049 | 1000 | 1002 | 1003)) {
            self.hit = true;
        }
        if !matches!(mode, Some(1 | 1004 | 2004 | 1005 | 1006 | 1015)) {
            self.input = false;
        }
        self.param = 0;
    }

    fn reset(&mut self) {
        self.state = State::Ground;
        self.held.clear();
        self.param = 0;
        self.hit = false;
        self.input = false;
    }
}

#[cfg(test)]
#[path = "adapter_tests.rs"]
mod tests;
