//! macOS `KERN_PROCARGS2` buffer reuse and checked environment scanning for `unix_process_scope`.

pub(super) fn buffer(scratch: &mut Option<Vec<u8>>) -> Option<&mut [u8]> {
    if scratch.is_none() {
        let argmax = crate::mac_arg_max().filter(|&n| n <= 16 * 1024 * 1024)?;
        *scratch = Some(vec![0; argmax]);
    }
    scratch.as_deref_mut()
}

pub(super) fn environment_contains(arguments: &[u8], expected: &[u8]) -> bool {
    let Some(argc) = arguments
        .get(..4)
        .and_then(|b| <[u8; 4]>::try_from(b).ok())
        .and_then(|b| usize::try_from(i32::from_ne_bytes(b)).ok())
    else {
        return false;
    };
    let mut cursor = 4usize;
    let Some(path_end) = arguments.get(cursor..).and_then(|s| s.iter().position(|b| *b == 0))
    else {
        return false;
    };
    let Some(next) = cursor.checked_add(path_end).and_then(|c| c.checked_add(1)) else {
        return false;
    };
    cursor = next;
    while arguments.get(cursor) == Some(&0) {
        cursor = cursor.saturating_add(1);
    }
    for _ in 0..argc {
        let Some(end) = arguments.get(cursor..).and_then(|s| s.iter().position(|b| *b == 0)) else {
            return false;
        };
        let Some(next) = cursor.checked_add(end).and_then(|c| c.checked_add(1)) else {
            return false;
        };
        cursor = next;
    }
    while arguments.get(cursor) == Some(&0) {
        cursor = cursor.saturating_add(1);
    }
    arguments.get(cursor..).is_some_and(|env| env.split(|b| *b == 0).any(|e| e == expected))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn procargs2(path: &[u8], argv: &[&[u8]], env: &[&[u8]]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&(argv.len() as i32).to_ne_bytes());
        out.extend_from_slice(path);
        out.extend_from_slice(&[0, 0, 0]);
        for arg in argv {
            out.extend_from_slice(arg);
            out.push(0);
        }
        out.push(0);
        for var in env {
            out.extend_from_slice(var);
            out.push(0);
        }
        out
    }

    #[test]
    fn environment_contains_matches_only_env_entries_and_rejects_malformed() {
        let buf = procargs2(
            b"/usr/bin/env",
            &[b"env", b"MARKER=arg_only"],
            &[b"PATH=/usr/bin", b"MARKER=ok"],
        );
        assert!(environment_contains(&buf, b"MARKER=ok"));
        assert!(!environment_contains(&buf, b"MARKER=arg_only"));
        assert!(!environment_contains(&buf, b"MISSING=1"));
        assert!(!environment_contains(&[], b"MARKER=ok"));
        assert!(!environment_contains(&[1, 0, 0], b"MARKER=ok"));
        assert!(!environment_contains(&(-1i32).to_ne_bytes(), b"MARKER=ok"));
        assert!(!environment_contains(&1i32.to_ne_bytes(), b"MARKER=ok"));
    }
}
