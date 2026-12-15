//! UTF-8 char-boundary-safe slicing helpers for CLI streaming output and short IDs.

/// At most the first 8 Unicode scalar values of `id`, never slicing inside a UTF-8 codepoint.
pub(crate) fn short_id(id: &str) -> &str {
    match id.char_indices().nth(8) {
        Some((end, _)) => &id[..end],
        None => id,
    }
}

/// The unprinted suffix of `current` after `printed`, always aligned to a UTF-8 char boundary.
///
/// In the normal append-only case, `current` starts with `printed` and this returns the trailing
/// slice. If an update rewrites earlier text so `current` no longer shares that prefix, slicing at
/// `printed.len()` can fall inside a multi-byte UTF-8 character and panic; fall back to the
/// longest shared char-boundary prefix instead.
pub(crate) fn assistant_stream_delta<'a>(printed: &str, current: &'a str) -> Option<&'a str> {
    if let Some(delta) = current.strip_prefix(printed) {
        return (!delta.is_empty()).then_some(delta);
    }
    if current.len() <= printed.len() {
        return None;
    }
    let common = printed
        .char_indices()
        .zip(current.char_indices())
        .take_while(|((_, a), (_, b))| a == b)
        .last()
        .map(|((_, _), (idx, ch))| idx + ch.len_utf8())
        .unwrap_or(0);
    let delta = &current[common..];
    (!delta.is_empty()).then_some(delta)
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    #[test]
    fn assistant_stream_delta_never_panics_on_multibyte_rewrite() {
        assert_eq!(assistant_stream_delta("", "hello"), Some("hello"));
        assert_eq!(assistant_stream_delta("hello", "hello 🎉"), Some(" 🎉"));
        assert_eq!(assistant_stream_delta("hello", "hello"), None);
        assert_eq!(assistant_stream_delta("hello!", "hi"), None);
        // printed.len() == 5 lands inside a 4-byte emoji in "🎉🎉".
        assert_eq!(assistant_stream_delta("hello", "🎉🎉"), Some("🎉🎉"));
        // Shared ASCII prefix followed by divergent multi-byte characters spanning printed.len().
        assert_eq!(assistant_stream_delta("ab123", "ab🎉🎉"), Some("🎉🎉"));
        assert_eq!(assistant_stream_delta("a🎉", "a✨extra"), Some("✨extra"));
    }

    #[test]
    fn short_id_preserves_multibyte_utf8_boundaries() {
        assert_eq!(short_id("1234567890"), "12345678");
        assert_eq!(short_id("short"), "short");
        // Byte 8 falls inside the 4-byte emoji when byte-sliced directly.
        assert_eq!(short_id("sess-🚀-1234"), "sess-🚀-1");
        assert_eq!(short_id("abcdefg🚀more"), "abcdefg🚀");
        assert_eq!(short_id("会话测试编号一二三四"), "会话测试编号一二");
    }
}
