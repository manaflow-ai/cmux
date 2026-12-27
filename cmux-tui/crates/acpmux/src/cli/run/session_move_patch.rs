//! What another machine's patch would write, read before git runs it: a few bytes of it can stand
//! for a file of any size.

use anyhow::{Context as _, Result, bail};
use std::io::Read as _;

/// Applies them in a checkout that nobody uses yet: it is removed whole when this fails, so this
/// restores nothing and asks for no lock. Of what the other machine sent (`carry::apply_input`)
/// only the two patches and the names of the files that git shall add with no content are used.
/// git itself refuses a name outside the checkout, in its own folder or behind a link.
pub(super) const APPLY: &str = r#"read -r d || exit 2; read -r base || exit 2
s=$(mktemp -d) || exit 2
trap 'rm -rf -- "$s"' EXIT
tar -xf - -C "$s" staged patch intent || exit 2
cd -- "$d" && top=$(git rev-parse --show-toplevel) && cd -- "$top" || exit 2
head=$(git rev-parse HEAD) || exit 2
if [ "$head" != "$base" ]; then echo "the new checkout is at $head, not $base" >&2; exit 4; fi
if [ -s "$s/patch" ]; then
  git -c core.symlinks=true apply --binary --whitespace=nowarn "$s/patch" || exit 5
fi
if [ -s "$s/staged" ]; then
  git apply --cached --binary --whitespace=nowarn "$s/staged" || exit 5
fi
if [ -s "$s/intent" ]; then
  export GIT_LITERAL_PATHSPECS=1
  xargs -0 sh -c 'for p do
    git add -N -f -- "$p" 2>/dev/null || echo "not marked as new: $p" >&2
  done' sh <"$s/intent" || exit 5
fi"#;

/// Refuses `patch` (`git diff --binary`) when its files are more than `max` bytes together, or
/// when it copies or renames one: a move's own patches never do, and each copy is a whole file.
pub(super) fn check(patch: &[u8], max: u64) -> Result<()> {
    let mut lines = patch.split(|b| *b == b'\n');
    // The text of a change is in the patch itself.
    let mut bytes = patch.len() as u64;
    // In a patch's text each line starts with a sign or a space, so these are git's own lines.
    while let Some(line) = lines.next() {
        if line.starts_with(b"copy ") || line.starts_with(b"rename ") {
            bail!("the uncommitted changes copy or rename a file, which no move writes");
        }
        let more = if let Some(size) = line.strip_prefix(b"literal ") {
            number(size)?
        } else if let Some(size) = line.strip_prefix(b"delta ") {
            let data: Vec<_> = lines.by_ref().take_while(|line| !line.is_empty()).collect();
            number(size)?.saturating_add(delta_makes(&data)?)
        } else {
            continue;
        };
        bytes = bytes.saturating_add(more);
        if bytes > max {
            bail!("the uncommitted changes would write more than {} GiB", max >> 30);
        }
    }
    Ok(())
}

fn number(text: &[u8]) -> Result<u64> {
    std::str::from_utf8(text)
        .ok()
        .filter(|text| text.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|text| text.parse().ok())
        .context("the uncommitted changes name no size")
}

/// The size of the file that a delta makes: its data starts with the size of the old file and the
/// size of the new one, seven bits in each byte.
fn delta_makes(lines: &[&[u8]]) -> Result<u64> {
    let unread = "the uncommitted changes hold a delta that was not read";
    let mut packed = Vec::new();
    for line in lines {
        packed.extend(line85(line).context(unread)?);
    }
    let mut start = Vec::new();
    flate2::read::ZlibDecoder::new(packed.as_slice())
        .take(20)
        .read_to_end(&mut start)
        .context(unread)?;
    let mut bytes = start.into_iter();
    let mut size = || {
        let mut size = 0u64;
        for shift in (0..63).step_by(7) {
            let byte = bytes.next()?;
            size |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                return Some(size);
            }
        }
        None
    };
    size().and_then(|_| size()).context(unread)
}

/// One line of git's binary data: its length as a letter, then five characters for four bytes.
fn line85(line: &[u8]) -> Option<Vec<u8>> {
    const DIGITS: &[u8] =
        b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~";
    let (first, data) = line.split_first()?;
    let len = match first {
        b'A'..=b'Z' => first - b'A' + 1,
        b'a'..=b'z' => first - b'a' + 27,
        _ => return None,
    };
    let mut out = Vec::new();
    for group in data.chunks(5) {
        let mut word = 0u32;
        for digit in group {
            let digit = DIGITS.iter().position(|d| d == digit)?;
            word = word.checked_mul(85)?.checked_add(u32::try_from(digit).ok()?)?;
        }
        out.extend(word.to_be_bytes());
    }
    let whole = data.len() % 5 == 0 && out.len() >= usize::from(len);
    out.truncate(usize::from(len));
    whole.then_some(out)
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_move_patch_tests.rs"]
mod tests;
