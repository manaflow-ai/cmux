use super::*;
use std::path::Path;
use std::process::Command;

/// `git diff --binary` for the file `f` that held `old` and now holds `new`.
fn diff(at: &Path, old: &[u8], new: &[u8]) -> Vec<u8> {
    let git = |args: &[&str]| {
        let out = Command::new("git").arg("-C").arg(at).args(args).output().unwrap();
        assert!(out.status.success(), "{args:?}");
        out.stdout
    };
    git(&["init", "-q"]);
    std::fs::write(at.join("f"), old).unwrap();
    git(&["add", "f"]);
    std::fs::write(at.join("f"), new).unwrap();
    git(&["diff", "--binary", "--full-index"])
}

/// Bytes that no compression makes small.
fn noise(len: usize) -> Vec<u8> {
    let mut at = 1u32;
    let next = |_| {
        at ^= at << 13;
        at ^= at >> 17;
        at ^= at << 5;
        at.to_be_bytes()[0]
    };
    (0..len).map(next).collect()
}

#[test]
fn a_patch_is_measured_by_the_files_it_makes() {
    let dir = tempfile::tempdir().unwrap();
    let whole = diff(dir.path(), b"\0", &vec![0; 1 << 20]);
    assert!(whole.windows(16).any(|w| w == b"literal 1048576\n"));
    assert!(whole.len() < 9000);
    // A file made of the old one, many times over: a delta names only the places.
    let dir = tempfile::tempdir().unwrap();
    let old = noise(60_000);
    let delta = diff(dir.path(), &old, &old.repeat(16));
    let text = String::from_utf8_lossy(&delta).into_owned();
    assert!(text.lines().any(|line| line.starts_with("delta ")), "{text}");
    let first = text.lines().skip_while(|l| !l.starts_with("delta ")).skip(1);
    let first: Vec<_> = first.take_while(|l| !l.is_empty()).map(str::as_bytes).collect();
    assert_eq!(delta_makes(&first).unwrap(), 960_000);
    for (patch, makes) in [(whole, 1 << 20), (delta, 960_000)] {
        check(&patch, makes * 3 / 2).unwrap();
        assert!(check(&patch, makes - 1).is_err());
    }
}

#[test]
fn a_text_is_no_word_of_git_and_what_is_not_read_is_refused() {
    let text =
        b"--- a/f\n+++ b/f\n@@ -1 +1,3 @@\n-literal 99999999\n+copy from x\n+rename to y\n x\n";
    check(text, 1000).unwrap();
    check(b"", 0).unwrap();
    for bad in [
        &b"literal 18446744073709551616\n"[..],
        b"literal -1\n",
        b"literal \n",
        b"delta 5\n\n",
        b"delta 5\nA~~~~~\n\n",
        b"delta 5\nD00000\n\n",
        b"copy to x\n",
        b"rename from x\n",
    ] {
        assert!(check(bad, u64::MAX).is_err(), "{}", String::from_utf8_lossy(bad));
    }
}
