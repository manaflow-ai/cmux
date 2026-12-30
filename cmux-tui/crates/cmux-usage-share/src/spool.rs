//! The local spool: one `YYYY-MM-DD.jsonl` per UTC day in a 0700 folder, each file 0600, each
//! record one whole line written with one `O_APPEND` write, so lines from two writers never
//! interleave. Files older than [`KEEP_DAYS`] are deleted.

use crate::record::Record;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::Path;

/// Days a spool file is kept, sent or not.
pub const KEEP_DAYS: i64 = 30;
const SUFFIX: &str = ".jsonl";
/// 10000-01-01T00:00:00Z in Unix ms (first timestamp whose year exceeds 4 digits).
const YEAR_10000_MS: u64 = 253_402_300_800_000;
const MS_PER_DAY: u64 = 86_400_000;

/// Makes `dir` (and its parents) and narrows it to 0700.
pub fn private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Opens `path` for writing, created 0600; appending when `append`, else truncated.
pub(crate) fn open_private(path: &Path, append: bool) -> std::io::Result<File> {
    let mut options = OpenOptions::new();
    options.create(true);
    if append {
        options.append(true);
    } else {
        options.write(true).truncate(true);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)
}

/// Howard Hinnant's proleptic Gregorian civil date from non-negative days since 1970-01-01.
#[inline]
fn civil_from_days(days: u64) -> (u32, u32, u32) {
    let z = days.saturating_add(719_468);
    let era = z / 146_097;
    let doe = z % 146_097;
    let yoe =
        doe.saturating_sub(doe / 1460).saturating_add(doe / 36_524).saturating_sub(doe / 146_096)
            / 365;
    let y = yoe.saturating_add(era.saturating_mul(400));
    let doy = doe
        .saturating_sub(yoe.saturating_mul(365).saturating_add(yoe / 4).saturating_sub(yoe / 100));
    let mp = doy.saturating_mul(5).saturating_add(2) / 153;
    let d = doy.saturating_sub(mp.saturating_mul(153).saturating_add(2) / 5).saturating_add(1);
    let m = if mp < 10 { mp.saturating_add(3) } else { mp.saturating_sub(9) };
    let y = if m <= 2 { y.saturating_add(1) } else { y };
    (u32::try_from(y).unwrap_or(0), u32::try_from(m).unwrap_or(0), u32::try_from(d).unwrap_or(0))
}

#[inline]
fn digit_byte(v: u32) -> u8 {
    b'0'.saturating_add(u8::try_from(v % 10).unwrap_or(0))
}

#[inline]
fn day_file_buf(at_ms: u64) -> Option<[u8; 16]> {
    if at_ms >= YEAR_10000_MS {
        return None;
    }
    let (y, m, d) = civil_from_days(at_ms / MS_PER_DAY);
    Some([
        digit_byte(y / 1000),
        digit_byte(y / 100),
        digit_byte(y / 10),
        digit_byte(y),
        b'-',
        digit_byte(m / 10),
        digit_byte(m),
        b'-',
        digit_byte(d / 10),
        digit_byte(d),
        b'.',
        b'j',
        b's',
        b'o',
        b'n',
        b'l',
    ])
}

/// The spool file name of the UTC day holding `at_ms`.
pub fn day_file(at_ms: u64) -> String {
    if let Some(buf) = day_file_buf(at_ms) {
        return std::str::from_utf8(&buf).unwrap_or("1970-01-01.jsonl").to_owned();
    }
    let day = i64::try_from(at_ms)
        .ok()
        .and_then(chrono::DateTime::from_timestamp_millis)
        .map_or_else(|| "1970-01-01".to_owned(), |at| at.format("%Y-%m-%d").to_string());
    format!("{day}{SUFFIX}")
}

/// Appends `record` to its day's file in `dir` as one line.
pub fn append(dir: &Path, record: &Record) -> std::io::Result<()> {
    let mut line = serde_json::to_vec(record).map_err(std::io::Error::other)?;
    line.push(b'\n');
    private_dir(dir)?;
    let path = if let Some(buf) = day_file_buf(record.at) {
        dir.join(std::str::from_utf8(&buf).unwrap_or("1970-01-01.jsonl"))
    } else {
        dir.join(day_file(record.at))
    };
    let mut file = open_private(&path, true)?;
    file.write_all(&line)
}

/// The spool files in `dir`, oldest first (their names sort by day).
pub fn files(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| is_day_file(n))
        .collect();
    names.sort_unstable();
    names
}

#[inline]
fn digit(b: u8) -> Option<u32> {
    b.is_ascii_digit().then(|| u32::from(b.saturating_sub(b'0')))
}

#[inline]
fn days_in_month(y: u32, m: u32) -> u32 {
    match m {
        2 if (y.is_multiple_of(4) && !y.is_multiple_of(100)) || y.is_multiple_of(400) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

pub(crate) fn is_day_file(name: &str) -> bool {
    let Some(day) = name.strip_suffix(SUFFIX) else { return false };
    let Ok([y0, y1, y2, y3, d0, m0, m1, d1, da0, da1]) = <[u8; 10]>::try_from(day.as_bytes())
    else {
        return false;
    };
    if d0 != b'-' || d1 != b'-' {
        return false;
    }
    let (Some(y0), Some(y1), Some(y2), Some(y3)) = (digit(y0), digit(y1), digit(y2), digit(y3))
    else {
        return false;
    };
    let (Some(m0), Some(m1), Some(da0), Some(da1)) = (digit(m0), digit(m1), digit(da0), digit(da1))
    else {
        return false;
    };
    let y = y0
        .saturating_mul(1000)
        .saturating_add(y1.saturating_mul(100))
        .saturating_add(y2.saturating_mul(10))
        .saturating_add(y3);
    let m = m0.saturating_mul(10).saturating_add(m1);
    let da = da0.saturating_mul(10).saturating_add(da1);
    (1..=12).contains(&m) && da >= 1 && da <= days_in_month(y, m)
}

/// Deletes the spool files of days more than [`KEEP_DAYS`] before `now_ms`; returns their names.
pub fn prune(dir: &Path, now_ms: u64) -> Vec<String> {
    let oldest = day_file(now_ms.saturating_sub(
        u64::try_from(KEEP_DAYS).unwrap_or(30).saturating_mul(24 * 60 * 60 * 1000),
    ));
    let mut gone = Vec::new();
    for name in files(dir) {
        if name < oldest && std::fs::remove_file(dir.join(&name)).is_ok() {
            gone.push(name);
        }
    }
    gone
}
