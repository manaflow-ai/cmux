//! Batch fast-path ingestion for [`Terminal`]: dispatches printable ASCII runs,
//! complete CSI sequences, common C0 controls, and valid multi-byte UTF-8 code
//! points without per-byte parser bounce.

use super::{State, Terminal};

impl Terminal {
    /// Feeds `bytes` in batches (printable ASCII runs, complete CSI sequences,
    /// C0 controls, and valid multi-byte UTF-8 code points) until `bytes` ends
    /// or `alt_active` switches, returning the number of bytes consumed.
    pub(crate) fn advance_until_alt_switch(&mut self, bytes: &[u8]) -> usize {
        let was_alt = self.alt_active;
        let mut next = 0usize;
        let total = bytes.len();
        while next < total {
            let rest = bytes.get(next..).unwrap_or_default();
            if self.state == State::Ground && self.utf8_need == 0 {
                let first = rest.first().copied().unwrap_or(0);
                // 1. Printable ASCII run (most terminal output).
                if (0x20..=0x7e).contains(&first)
                    && !self.insert
                    && !self.charsets.get(usize::from(self.shift_out)).copied().unwrap_or(false)
                {
                    let run = self.print_ascii(rest);
                    if run > 0 {
                        next += run;
                        continue;
                    }
                }
                // 2. Complete CSI sequence (`ESC [` params final) directly from slice.
                if first == 0x1b && rest.get(1) == Some(&b'[') {
                    let scan_limit = rest.len().min(257);
                    let mut pos = 2usize;
                    while pos < scan_limit {
                        let b = rest.get(pos).copied().unwrap_or(0);
                        if (0x40..=0x7e).contains(&b) {
                            self.seq.clear();
                            if let Some(seq) = rest.get(..=pos) {
                                self.csi(seq);
                            }
                            next += pos + 1;
                            if self.alt_active != was_alt {
                                return next;
                            }
                            pos = usize::MAX;
                            break;
                        }
                        if !(0x20..=0x3f).contains(&b) {
                            break;
                        }
                        pos += 1;
                    }
                    if pos == usize::MAX {
                        continue;
                    }
                }
                // 3. Common C0 controls (CR, LF, TAB, BS, BEL, VT, FF).
                if matches!(first, 0x07..=0x0d) {
                    self.execute(first);
                    next += 1;
                    continue;
                }
                // 4. Complete multi-byte UTF-8 character directly from slice.
                if first >= 0xc2 {
                    if first <= 0xdf {
                        if let Some(&[b0, b1]) = rest.get(..2)
                            && b1 & 0xc0 == 0x80
                        {
                            self.utf8[0] = b0;
                            self.utf8[1] = b1;
                            let cp = (u32::from(b0 & 0x1f) << 6) | u32::from(b1 & 0x3f);
                            self.print(char::from_u32(cp).unwrap_or('\u{fffd}'));
                            next += 2;
                            continue;
                        }
                    } else if first <= 0xef {
                        if let Some(&[b0, b1, b2]) = rest.get(..3)
                            && b1 & 0xc0 == 0x80
                            && b2 & 0xc0 == 0x80
                        {
                            self.utf8[0] = b0;
                            self.utf8[1] = b1;
                            self.utf8[2] = b2;
                            let cp = (u32::from(b0 & 0x0f) << 12)
                                | (u32::from(b1 & 0x3f) << 6)
                                | u32::from(b2 & 0x3f);
                            let ch = if cp >= 0x800 {
                                char::from_u32(cp).unwrap_or('\u{fffd}')
                            } else {
                                '\u{fffd}'
                            };
                            self.print(ch);
                            next += 3;
                            continue;
                        }
                    } else if first <= 0xf4
                        && let Some(&[b0, b1, b2, b3]) = rest.get(..4)
                        && b1 & 0xc0 == 0x80
                        && b2 & 0xc0 == 0x80
                        && b3 & 0xc0 == 0x80
                    {
                        self.utf8[0] = b0;
                        self.utf8[1] = b1;
                        self.utf8[2] = b2;
                        self.utf8[3] = b3;
                        let cp = (u32::from(b0 & 0x07) << 18)
                            | (u32::from(b1 & 0x3f) << 12)
                            | (u32::from(b2 & 0x3f) << 6)
                            | u32::from(b3 & 0x3f);
                        let ch = if cp >= 0x10000 {
                            char::from_u32(cp).unwrap_or('\u{fffd}')
                        } else {
                            '\u{fffd}'
                        };
                        self.print(ch);
                        next += 4;
                        continue;
                    }
                }
            }
            let byte = rest.first().copied().unwrap_or(0);
            next += 1;
            self.advance(byte);
            if self.alt_active != was_alt {
                return next;
            }
        }
        next
    }
}
