//! Fast single-pass scanners and stack-buffered formatters for hook ownership,
//! plugin markers, legacy bare-helper detection, and POSIX shell quoting.

#[cfg(feature = "full")]
const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

const CMUX_PREFIX: &str = "cmux-";
const _: (&str, &str) = (super::COMMAND_MARKER, super::LEGACY_CLASSIC_MUSE_MARKER);
#[cfg(feature = "full")]
const _: &str = super::PLUGIN_MARKER;
#[cfg(feature = "full")]
const LEGACY_BARE_PREFIX: &str = "\"cmux-tui-hook ";

/// Returns true when `command` contains any cmux-owned hook marker.
///
/// All four markers share the `"cmux-"` prefix, so a single prefilter scan
/// rejects foreign commands in one pass instead of four full-string searches.
#[inline]
pub(crate) fn is_owned_command(command: &str) -> bool {
    const MIN_LEN: usize = "cmux-tui-hook".len();
    const X_OFFSET: usize = 3; // offset of b'x' in b"cmux-"
    const X_MASK: u64 = u64::from_ne_bytes([b'x'; 8]);
    const LO_ONES: u64 = 0x0101_0101_0101_0101;
    const HI_BITS: u64 = 0x8080_8080_8080_8080;

    let bytes = command.as_bytes();
    if bytes.len() < MIN_LEN {
        return false;
    }
    let search_end = bytes.len().saturating_sub(MIN_LEN).saturating_add(1).saturating_add(X_OFFSET);
    let search = bytes.get(X_OFFSET..search_end).unwrap_or_default();
    let mut saw_tui_hook = false;
    let mut base = 0usize;
    let chunks = search.chunks_exact(8);
    let rem = chunks.remainder();

    let mut check_at = |start: usize| -> bool {
        let tail = bytes.get(start..).unwrap_or_default();
        let Some(after) = tail.strip_prefix(CMUX_PREFIX.as_bytes()) else {
            return false;
        };
        if after.starts_with(b"tui-journal-hook")
            || after.starts_with(b"muse-hook-v1")
            || after.starts_with(b"tui-agent-hook")
        {
            return true;
        }
        if after.starts_with(b"tui-hook") {
            saw_tui_hook = true;
        }
        false
    };

    for chunk in chunks {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else {
            break;
        };
        let word = u64::from_le_bytes(arr);
        let xor = word ^ X_MASK;
        let mut hits = xor.wrapping_sub(LO_ONES) & !xor & HI_BITS;
        while hits != 0 {
            let offset = (hits.trailing_zeros() / 8) as usize;
            if check_at(base.saturating_add(offset)) {
                return true;
            }
            hits &= hits.wrapping_sub(1);
        }
        base = base.saturating_add(8);
    }
    for (offset, &b) in rem.iter().enumerate() {
        if b == b'x' && check_at(base.saturating_add(offset)) {
            return true;
        }
    }
    saw_tui_hook && command.contains("--source")
}

/// Returns true when `content` contains any cmux-owned plugin marker.
///
/// All three markers share the 9-byte `b"cmux-tui-"` prefix. An 8-byte SWAR
/// scan locates candidate `b'c'` bytes and dispatches once per hit instead of
/// running three separate `.windows()` passes over the file.
#[cfg(feature = "full")]
pub(crate) fn is_owned_plugin(content: &[u8]) -> bool {
    const MIN_LEN: usize = b"cmux-tui-cmux-irc".len();
    const X_OFFSET: usize = 3; // offset of b'x' in b"cmux-tui-"
    const X_MASK: u64 = u64::from_ne_bytes([b'x'; 8]);
    const LO_ONES: u64 = 0x0101_0101_0101_0101;
    const HI_BITS: u64 = 0x8080_8080_8080_8080;

    if content.len() < MIN_LEN {
        return false;
    }
    let last_start = content.len().saturating_sub(MIN_LEN);
    let search_end = last_start.saturating_add(1).saturating_add(X_OFFSET);
    let search = content.get(X_OFFSET..search_end).unwrap_or_default();

    let matches_at = |idx: usize| -> bool {
        let tail = content.get(idx..).unwrap_or_default();
        let Some(after) = tail.strip_prefix(b"cmux-tui-") else {
            return false;
        };
        after.starts_with(b"journal-plugin")
            || after.starts_with(b"agent-hook")
            || after.starts_with(b"cmux-irc")
    };

    let mut base = 0usize;
    let chunks = search.chunks_exact(8);
    let rem = chunks.remainder();
    for chunk in chunks {
        let Ok(arr) = <[u8; 8]>::try_from(chunk) else {
            break;
        };
        let word = u64::from_le_bytes(arr);
        let xor = word ^ X_MASK;
        let mut hits = xor.wrapping_sub(LO_ONES) & !xor & HI_BITS;
        while hits != 0 {
            let offset = (hits.trailing_zeros() / 8) as usize;
            if matches_at(base.saturating_add(offset)) {
                return true;
            }
            hits &= hits.wrapping_sub(1);
        }
        base = base.saturating_add(8);
    }
    for (offset, &b) in rem.iter().enumerate() {
        if b == b'x' && matches_at(base.saturating_add(offset)) {
            return true;
        }
    }
    false
}

/// Builds the helper command embedded in a provider's native hook config.
/// The command an older installer wrote for the Antigravity, Rovo Dev and Kimi
/// configs: the helper by bare name. No cmux puts a `cmux-tui-hook` on a
/// terminal's PATH (the app's terminals export `CMUX_TUI_HOOK` instead), so it
/// ran whatever `cmux-tui-hook` the PATH held (a stale `cargo install` whose
/// flags differ) or nothing at all: every hook of those agents failed, and their
/// turns never notified. [`super::legacy_hooks::refresh_legacy_hooks`] rewrites them.
///
/// Zero-alloc check for `"\"cmux-tui-hook <provider> "` inside `haystack`.
#[cfg(feature = "full")]
pub(crate) fn contains_legacy_bare_helper(haystack: &str, provider: &str) -> bool {
    let mut rest = haystack;
    while let Some(pos) = rest.find(LEGACY_BARE_PREFIX) {
        let after = rest.get(pos.saturating_add(LEGACY_BARE_PREFIX.len())..).unwrap_or_default();
        if let Some(tail) = after.strip_prefix(provider)
            && tail.starts_with(' ')
        {
            return true;
        }
        rest = rest.get(pos.saturating_add(1)..).unwrap_or_default();
    }
    false
}

/// Zero-alloc check for `"cmux-tui-hook <provider> "` at the start of `text`,
/// or `"\"cmux-tui-hook <provider> "` anywhere inside `text`.
#[cfg(feature = "full")]
pub(crate) fn string_holds_legacy_bare_helper(text: &str, provider: &str) -> bool {
    if let Some(after) = text.strip_prefix("cmux-tui-hook ")
        && let Some(tail) = after.strip_prefix(provider)
        && tail.starts_with(' ')
    {
        return true;
    }
    contains_legacy_bare_helper(text, provider)
}

/// Single-quotes a value for a POSIX shell command line.
#[cfg(feature = "full")]
pub fn shell_quote(value: &str) -> String {
    let quotes = value.bytes().filter(|&b| b == b'\'').count();
    let mut out = String::with_capacity(
        value.len().saturating_add(2).saturating_add(quotes.saturating_mul(3)),
    );
    out.push('\'');
    if quotes == 0 {
        out.push_str(value);
    } else {
        let mut start = 0;
        for (idx, b) in value.bytes().enumerate() {
            if b == b'\'' {
                if let Some(chunk) = value.get(start..idx) {
                    out.push_str(chunk);
                }
                out.push_str("'\\''");
                start = idx.saturating_add(1);
            }
        }
        if let Some(tail) = value.get(start..) {
            out.push_str(tail);
        }
    }
    out.push('\'');
    out
}

/// Formats 8 bytes as 16 lowercase hex ASCII bytes on the stack.
#[cfg(feature = "full")]
pub(crate) fn hex_lower_8(bytes: &[u8; 8]) -> [u8; 16] {
    let mut out = [b'0'; 16];
    for (pair, &b) in out.chunks_exact_mut(2).zip(bytes.iter()) {
        if let [hi, lo] = pair {
            *hi = HEX_LOWER.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
            *lo = HEX_LOWER.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    out
}

/// Strips the inclusive `start..=end` marker block (matched by `str::trim`) from
/// `existing`, returning `Some(rendered)` only when a block was actually removed.
#[cfg(feature = "full")]
pub(crate) fn strip_marked_block(existing: &str, start: &str, end: &str) -> Option<String> {
    let mut lines: Vec<&str> = existing.lines().collect();
    let index = lines.iter().position(|line| line.trim() == start)?;
    let end_rel = lines.get(index..)?.iter().position(|line| line.trim() == end)?;
    lines.drain(index..=index.saturating_add(end_rel));
    let mut output = String::with_capacity(existing.len());
    for line in &lines {
        output.push_str(line);
        output.push('\n');
    }
    Some(output)
}

#[cfg(feature = "full")]
pub(crate) fn render_rovo_yaml(existing: &str, provider_id: &str, events: &[&str]) -> String {
    use std::fmt::Write as _;
    const START: &str = "# cmux hooks rovodev begin";
    const END: &str = "# cmux hooks rovodev end";
    let mut lines: Vec<&str> = existing.lines().collect();
    if let Some(start) = lines.iter().position(|line| line.trim() == START)
        && let Some(end_rel) =
            lines.get(start..).and_then(|tail| tail.iter().position(|line| line.trim() == END))
    {
        lines.drain(start..=start.saturating_add(end_rel));
    }
    let mut output = String::with_capacity(existing.len().saturating_add(256));
    for line in &lines {
        output.push_str(line);
        output.push('\n');
    }
    if !lines.is_empty() {
        output.push('\n');
    }
    let _ = writeln!(&mut output, "{START}\neventHooks:\n  events:");
    for event in events {
        let command = super::hook_command(provider_id, event);
        let _ = writeln!(
            &mut output,
            "    - name: {event}\n      commands:\n        - command: {command:?}"
        );
    }
    let _ = writeln!(&mut output, "{END}");
    output
}

#[cfg(feature = "full")]
pub(crate) fn render_kimi_toml(existing: &str, provider_id: &str, events: &[&str]) -> String {
    use std::fmt::Write as _;
    const START: &str = "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f begin";
    const END: &str = "# cmux-kimi-hooks-7c3a9f12-4e8b-4d2a-9f15-6b8c0d1e2a3f end";
    let mut lines: Vec<&str> = existing.lines().collect();
    if let Some(index) = lines.iter().position(|line| line.trim() == START)
        && let Some(end_rel) =
            lines.get(index..).and_then(|tail| tail.iter().position(|line| line.trim() == END))
    {
        lines.drain(index..=index.saturating_add(end_rel));
    }
    let mut output = String::with_capacity(existing.len().saturating_add(256));
    for line in &lines {
        output.push_str(line);
        output.push('\n');
    }
    if !lines.is_empty() && lines.last().is_some_and(|line| !line.is_empty()) {
        output.push('\n');
    }
    let _ = writeln!(&mut output, "{START}");
    for event in events {
        let cmd = super::hook_command(provider_id, event);
        let _ = write!(&mut output, "[[hooks]]\nevent = \"{event}\"\ncommand = \"");
        for ch in cmd.chars() {
            if ch == '\\' || ch == '"' {
                output.push('\\');
            }
            output.push(ch);
        }
        output.push_str("\"\ntimeout = 5\n\n");
    }
    let _ = writeln!(&mut output, "{END}");
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn owned_command_parity() {
        let ref_cmd = |command: &str| {
            command.contains(crate::COMMAND_MARKER)
                || command.contains(crate::LEGACY_CLASSIC_MUSE_MARKER)
                || command.contains("cmux-tui-agent-hook")
                || (command.contains("cmux-tui-hook") && command.contains("--source"))
        };
        for cmd in [
            "",
            "/usr/local/bin/lint --fix",
            "cmux-other-tool --flag",
            "cmux-tui-hook stop",
            "cmux-tui-hook stop --source claude",
            "--source claude cmux-tui-hook",
            "prefix cmux-tui-journal-hook suffix",
            "cmux-cmux-muse-hook-v1",
            "foo cmux-tui-agent-hook bar",
        ] {
            assert_eq!(is_owned_command(cmd), ref_cmd(cmd), "cmd={cmd:?}");
        }
    }

    #[cfg(feature = "full")]
    #[test]
    fn owned_plugin_shell_quote_and_legacy_parity() {
        let ref_plugin = |content: &[u8]| {
            [
                crate::PLUGIN_MARKER.as_bytes(),
                b"cmux-tui-agent-hook".as_slice(),
                b"cmux-tui-cmux-irc".as_slice(),
            ]
            .into_iter()
            .any(|needle| content.windows(needle.len()).any(|window| window == needle))
        };
        for pad in 0..24 {
            for needle in [
                b"cmux-tui-journal-plugin".as_slice(),
                b"cmux-tui-agent-hook".as_slice(),
                b"cmux-tui-cmux-irc".as_slice(),
                b"cmux-tui-something-else".as_slice(),
                b"cccccccccccccccccccccccc".as_slice(),
                b"xxxxxxxxxxxxxxxxxxxxxxxx".as_slice(),
            ] {
                let mut buf = vec![b'y'; pad];
                buf.extend_from_slice(needle);
                buf.extend_from_slice(b"tail");
                assert_eq!(is_owned_plugin(&buf), ref_plugin(&buf), "pad={pad}");
            }
        }

        for s in ["", "simple", "a'b", "'''", "path/with 'quotes' & utf8 λ"] {
            assert_eq!(shell_quote(s), format!("'{}'", s.replace('\'', "'\\''")));
        }
        let bytes = [0x00, 0x0a, 0x1f, 0x42, 0x99, 0xab, 0xcd, 0xff];
        let hex_buf = hex_lower_8(&bytes);
        assert_eq!(std::str::from_utf8(&hex_buf).unwrap(), "000a1f4299abcdff");

        let agy = crate::PROVIDERS.iter().copied().find(|p| p.id == "antigravity").unwrap();
        let escaped_legacy =
            r#"{"cmux":{"Stop":[{"command":"\u0063mux-tui-hook antigravity Stop"}]}}"#;
        assert!(crate::legacy_hooks::holds_legacy_helper(agy, escaped_legacy));
        let modern_clean = r#"{"cmux":{"Stop":[{"command":"\"${CMUX_TUI_HOOK:-:}\" antigravity Stop #cmux-tui-journal-hook"}]}}"#;
        assert!(!crate::legacy_hooks::holds_legacy_helper(agy, modern_clean));
        let rovo = crate::PROVIDERS.iter().copied().find(|p| p.id == "rovodev").unwrap();
        let unclosed =
            "# cmux hooks rovodev begin\n- command: \"cmux-tui-hook rovodev on_complete\"\n";
        assert!(!crate::legacy_hooks::holds_legacy_helper(rovo, unclosed));
    }
}
