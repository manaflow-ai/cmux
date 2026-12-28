//! App slugs: `^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$` with no `--`, as the platform's hostname
//! `a-<slug>--<team8>` needs.

const MAX: usize = 40;

/// `name` lower-cased, every run of other characters one `-`, trimmed, at most 40 bytes.
/// `None` when nothing is left.
pub fn slugify(name: &str) -> Option<String> {
    let mut out = String::with_capacity(name.len().min(MAX));
    for c in name.chars() {
        if out.len() >= MAX {
            break;
        }
        let c = c.to_ascii_lowercase();
        if c.is_ascii_lowercase() || c.is_ascii_digit() {
            out.push(c);
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    (!out.is_empty()).then_some(out)
}

/// Whether `slug` is already a valid slug (zero allocations).
pub fn is_slug(slug: &str) -> bool {
    let bytes = slug.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX {
        return false;
    }
    if bytes.first() == Some(&b'-') || bytes.last() == Some(&b'-') {
        return false;
    }
    let mut prev_dash = false;
    for &b in bytes {
        if b.is_ascii_lowercase() || b.is_ascii_digit() {
            prev_dash = false;
        } else if b == b'-' && !prev_dash {
            prev_dash = true;
        } else {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn is_slug_matches_slugify_roundtrip_across_edge_cases() {
        let long_40 = "a".repeat(40);
        let long_41 = "a".repeat(41);
        let long_dash_40 = format!("{}-", "a".repeat(39));
        let cases = [
            "",
            "-",
            "--",
            "a",
            "0",
            "my-app-1",
            "-leading",
            "trailing-",
            "double--dash",
            "Upper-Case",
            "with space",
            "with_underscore",
            "café",
            long_40.as_str(),
            long_41.as_str(),
            long_dash_40.as_str(),
        ];
        for c in cases {
            assert_eq!(is_slug(c), slugify(c).as_deref() == Some(c), "mismatch for {c:?}");
        }
        assert_eq!(
            slugify(&format!("{}---tail", "a".repeat(39))).as_deref(),
            Some("a".repeat(39).as_str())
        );
        assert_eq!(slugify("   Hello, World!!  ").as_deref(), Some("hello-world"));
    }
}
