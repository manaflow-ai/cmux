//! `difflib.get_close_matches` and `shlex.join`, as the Python layer uses them, so both languages
//! pick the same close word and print the same command.

const STACK_SCRATCH: usize = 65;

/// The Ratcliff/Obershelp matching elements of `a` and `b` (difflib's `SequenceMatcher`, no junk),
/// reusing caller-provided scratch rows (`prev.len() > b.len()`, `cur.len() > b.len()`).
fn matching_slice<T: PartialEq>(a: &[T], b: &[T], prev: &mut [usize], cur: &mut [usize]) -> usize {
    if a.is_empty() || b.is_empty() {
        return 0;
    }
    // The longest common block: earliest in `a`, then earliest in `b` (difflib's tie-break).
    let (mut best_i, mut best_j, mut best_k) = (0, 0, 0);
    if let Some(head) = prev.get_mut(..=b.len()) {
        head.fill(0);
    }
    if let Some(c0) = cur.first_mut() {
        *c0 = 0;
    }
    let (mut p, mut c) = (prev, cur);
    for (i, ca) in a.iter().enumerate() {
        for (j, ((&prev_j, cb), cur_next)) in
            p.iter().zip(b.iter()).zip(c.iter_mut().skip(1)).enumerate()
        {
            if ca == cb {
                let k = prev_j.saturating_add(1);
                *cur_next = k;
                if k > best_k {
                    (best_i, best_j, best_k) = (
                        i.saturating_add(1).saturating_sub(k),
                        j.saturating_add(1).saturating_sub(k),
                        k,
                    );
                }
            } else {
                *cur_next = 0;
            }
        }
        std::mem::swap(&mut p, &mut c);
    }
    if best_k == 0 {
        return 0;
    }
    let left = matching_slice(
        a.get(..best_i).unwrap_or_default(),
        b.get(..best_j).unwrap_or_default(),
        p,
        c,
    );
    let right = matching_slice(
        a.get(best_i.saturating_add(best_k)..).unwrap_or_default(),
        b.get(best_j.saturating_add(best_k)..).unwrap_or_default(),
        p,
        c,
    );
    best_k.saturating_add(left).saturating_add(right)
}

#[inline]
fn ratio_score(matches: usize, total: usize) -> f64 {
    #[allow(clippy::cast_precision_loss, reason = "word lengths")]
    {
        2.0 * matches as f64 / total as f64
    }
}

/// difflib's `ratio()`: 2 * matches / total length.
pub fn ratio(a: &str, b: &str) -> f64 {
    if a.is_ascii() && b.is_ascii() {
        let (ab, bb) = (a.as_bytes(), b.as_bytes());
        let total = ab.len().saturating_add(bb.len());
        if total == 0 {
            return 1.0;
        }
        let needed = bb.len().saturating_add(1);
        let matches = if needed <= STACK_SCRATCH {
            let mut prev = [0usize; STACK_SCRATCH];
            let mut cur = [0usize; STACK_SCRATCH];
            matching_slice(ab, bb, &mut prev, &mut cur)
        } else {
            let mut prev = vec![0usize; needed];
            let mut cur = vec![0usize; needed];
            matching_slice(ab, bb, &mut prev, &mut cur)
        };
        return ratio_score(matches, total);
    }
    let (ac, bc): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    let total = ac.len().saturating_add(bc.len());
    if total == 0 {
        return 1.0;
    }
    let needed = bc.len().saturating_add(1);
    let matches = if needed <= STACK_SCRATCH {
        let mut prev = [0usize; STACK_SCRATCH];
        let mut cur = [0usize; STACK_SCRATCH];
        matching_slice(&ac, &bc, &mut prev, &mut cur)
    } else {
        let mut prev = vec![0usize; needed];
        let mut cur = vec![0usize; needed];
        matching_slice(&ac, &bc, &mut prev, &mut cur)
    };
    ratio_score(matches, total)
}

/// `difflib.get_close_matches(word, known, n, cutoff)`: the best first, ties by the larger string.
pub fn close_matches<S: AsRef<str>>(word: &str, known: &[S], n: usize, cutoff: f64) -> Vec<String> {
    if n == 0 || known.is_empty() {
        return Vec::new();
    }
    let w_ascii = word.is_ascii();
    let wb = word.as_bytes();
    let mut w_counts = [0u16; 128];
    let use_quick = w_ascii && wb.len() <= usize::from(u16::MAX);
    if use_quick {
        for &b in wb {
            if let Some(slot) = w_counts.get_mut(usize::from(b)) {
                *slot = slot.saturating_add(1);
            }
        }
    }
    let mut w_chars: Option<Vec<char>> = if w_ascii { None } else { Some(word.chars().collect()) };
    let w_len = w_chars.as_ref().map_or(wb.len(), Vec::len);
    let mut k_chars: Vec<char> = Vec::new();
    let needed = w_len.saturating_add(1);
    let mut stack_prev = [0usize; STACK_SCRATCH];
    let mut stack_cur = [0usize; STACK_SCRATCH];
    let mut heap_prev = if needed > STACK_SCRATCH { vec![0usize; needed] } else { Vec::new() };
    let mut heap_cur = if needed > STACK_SCRATCH { vec![0usize; needed] } else { Vec::new() };
    let (prev, cur): (&mut [usize], &mut [usize]) = if needed <= STACK_SCRATCH {
        (&mut stack_prev, &mut stack_cur)
    } else {
        (&mut heap_prev, &mut heap_cur)
    };

    let mut scored: Vec<(f64, &str)> = Vec::new();
    for cand in known {
        let ks = cand.as_ref();
        let score = if w_ascii && ks.is_ascii() {
            let kb = ks.as_bytes();
            let total = kb.len().saturating_add(w_len);
            if total == 0 {
                1.0
            } else {
                // Exact upper bound 1 (difflib real_quick_ratio): matches <= min(|a|, |b|).
                if ratio_score(kb.len().min(w_len), total) < cutoff {
                    continue;
                }
                // Exact upper bound 2 (difflib quick_ratio): matches <= multiset intersection.
                if use_quick {
                    let mut avail = w_counts;
                    let mut upper = 0usize;
                    for &b in kb {
                        if let Some(slot) = avail.get_mut(usize::from(b))
                            && *slot > 0
                        {
                            *slot = slot.saturating_sub(1);
                            upper = upper.saturating_add(1);
                        }
                    }
                    if ratio_score(upper, total) < cutoff {
                        continue;
                    }
                }
                ratio_score(matching_slice(kb, wb, prev, cur), total)
            }
        } else {
            k_chars.clear();
            k_chars.extend(ks.chars());
            let total = k_chars.len().saturating_add(w_len);
            if total == 0 {
                1.0
            } else {
                if ratio_score(k_chars.len().min(w_len), total) < cutoff {
                    continue;
                }
                let wc = w_chars.get_or_insert_with(|| word.chars().collect());
                ratio_score(matching_slice(&k_chars, wc, prev, cur), total)
            }
        };
        if score >= cutoff {
            scored.push((score, ks));
        }
    }
    scored.sort_unstable_by(|x, y| y.0.total_cmp(&x.0).then_with(|| y.1.cmp(x.1)));
    scored.into_iter().take(n).map(|(_, k)| k.to_owned()).collect()
}

#[inline]
fn is_plain_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
        || matches!(b, b'@' | b'%' | b'+' | b'=' | b':' | b',' | b'.' | b'/' | b'-' | b'_')
}

pub(crate) fn push_quoted(out: &mut String, word: &str) {
    if !word.is_empty() && word.bytes().all(is_plain_byte) {
        out.push_str(word);
    } else {
        out.push('\'');
        if word.as_bytes().contains(&b'\'') {
            for (idx, part) in word.split('\'').enumerate() {
                if idx > 0 {
                    out.push_str("'\"'\"'");
                }
                out.push_str(part);
            }
        } else {
            out.push_str(word);
        }
        out.push('\'');
    }
}

/// `shlex.join`: each word quoted for a POSIX shell only when it needs it.
pub fn shell_join<S: AsRef<str>>(words: &[S]) -> String {
    if words.is_empty() {
        return String::new();
    }
    let cap: usize =
        words.iter().fold(0usize, |acc, w| acc.saturating_add(w.as_ref().len()).saturating_add(1));
    let mut out = String::with_capacity(cap);
    for (idx, w) in words.iter().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        push_quoted(&mut out, w.as_ref());
    }
    out
}

#[cfg(test)]
#[path = "close_tests.rs"]
mod tests;
