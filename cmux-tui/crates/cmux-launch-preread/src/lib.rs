//! The login-time pre-read of cmux NEXT (`app.backgroundReady` = `warmAtLogin`, off by default).
//!
//! After a reboot the app's code is not in memory: a first open reads about 79 MB from disk
//! (4268 pageins; the app framework 0% resident) and puts the window on screen 851 ms later than a
//! warm open (1427 ms against 576 ms, signed builds, a fleet Mac mini (M4), n=5). At login a
//! LaunchAgent (the bundle's `Contents/Library/LaunchAgents/com.cmux.launch-preread.plist`, which
//! the app registers only while the setting says so: cmux-background-ready's
//! `registers_preread_agent`) runs this reader once. It reads the app's executable and its two big
//! frameworks, in that order, with plain sequential `read()` calls into one reused 1 MiB buffer, so
//! the kernel's page cache holds them when the person first opens the app. No `mmap`, no `mlock`,
//! no `F_NOCACHE`: nothing is pinned, and memory pressure can drop every page again. It runs at
//! background priority, stops at a byte cap or a wall-time cap, whichever comes first, writes
//! nothing but one JSON line (stdout and, on macOS, the system log) and always exits 0. Nothing
//! stays running.
//!
//! This module is the reader's pure part (the plan, the caps, the stop reason, the report), unit
//! tested on any OS; `main.rs` is the few system calls.

use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

/// The default byte cap: the measured cold read is about 79 MB, so 160 MiB covers it twice over
/// and still bounds a much larger future bundle.
pub const DEFAULT_MAX_BYTES: u64 = 160 * 1024 * 1024;
/// The default wall-time cap.
pub const DEFAULT_MAX_WALL: Duration = Duration::from_secs(5);
/// No argument can raise the byte cap past this.
pub const MAX_BYTES_CEILING: u64 = 1024 * 1024 * 1024;
/// No argument can raise the wall-time cap past this.
pub const MAX_WALL_CEILING: Duration = Duration::from_secs(30);
/// The one read buffer.
pub const BUFFER_BYTES: usize = 1024 * 1024;

/// The bundle's executables folder; every regular file in it is read first, in name order (the
/// app's executable, and with cmux#44204 its stub and the real executable).
pub const MACOS_DIR: &str = "Contents/MacOS";
/// Read after the executables, each only when present.
pub const FRAMEWORK_FILES: [&str; 2] = [
    "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp",
    "Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
];

/// The two bounds of one run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Caps {
    pub max_bytes: u64,
    pub max_wall: Duration,
}

impl Default for Caps {
    fn default() -> Self {
        Caps { max_bytes: DEFAULT_MAX_BYTES, max_wall: DEFAULT_MAX_WALL }
    }
}

/// Why a run stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stop {
    /// Every planned file was read to its end (or skipped as missing).
    Done,
    /// The byte cap was reached.
    ByteCap,
    /// The wall-time cap was reached.
    TimeCap,
    /// The reader is not inside an app bundle and was given none.
    NoBundle,
    /// The arguments did not parse; nothing was read.
    Usage,
    /// `--dry-run`: the plan was printed and nothing was read.
    DryRun,
}

impl Stop {
    pub fn as_str(self) -> &'static str {
        match self {
            Stop::Done => "done",
            Stop::ByteCap => "byte_cap",
            Stop::TimeCap => "time_cap",
            Stop::NoBundle => "no_bundle",
            Stop::Usage => "usage",
            Stop::DryRun => "dry_run",
        }
    }
}

/// The command line: `cmux-launch-preread [--dry-run] [--bundle PATH] [--max-bytes N] [--max-ms N]`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Args {
    pub dry_run: bool,
    /// The app bundle; without it, the bundle that holds the reader's own executable.
    pub bundle: Option<PathBuf>,
    pub caps: Caps,
}

/// Parses the arguments after the program name. Each cap is clamped to its ceiling, so no argument
/// makes the read unbounded.
pub fn parse_args<I: IntoIterator<Item = String>>(args: I) -> Result<Args, String> {
    let mut out = Args::default();
    let mut args = args.into_iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--dry-run" => out.dry_run = true,
            "--bundle" => out.bundle = Some(PathBuf::from(value(&mut args, "--bundle")?)),
            "--max-bytes" => {
                let n = number(&value(&mut args, "--max-bytes")?, "--max-bytes")?;
                out.caps.max_bytes = n.min(MAX_BYTES_CEILING);
            }
            "--max-ms" => {
                let n = number(&value(&mut args, "--max-ms")?, "--max-ms")?;
                out.caps.max_wall = Duration::from_millis(n).min(MAX_WALL_CEILING);
            }
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    Ok(out)
}

fn value(args: &mut impl Iterator<Item = String>, flag: &str) -> Result<String, String> {
    args.next().ok_or_else(|| format!("{flag} needs a value"))
}

fn number(text: &str, flag: &str) -> Result<u64, String> {
    text.parse::<u64>().map_err(|_| format!("{flag} needs a whole number, not {text:?}"))
}

/// The app bundle that holds `exe`: the innermost ancestor named `*.app` that `exe` sits under the
/// `Contents` folder of (the reader is `<app>/Contents/Resources/bin/cmux-launch-preread`).
pub fn bundle_of(exe: &Path) -> Option<PathBuf> {
    let mut comps = exe.components();
    while let Some(comp) = comps.next_back() {
        if comp == Component::Normal(OsStr::new("Contents")) {
            let dir = comps.as_path();
            if let Some(name) = dir.file_name().and_then(OsStr::to_str)
                && name.len() > ".app".len()
                && name.ends_with(".app")
            {
                return Some(dir.to_path_buf());
            }
        }
    }
    None
}

/// The files to read, relative to the bundle, in order: each of `macos_files` (the regular files of
/// `Contents/MacOS`, any order; read in name order), then [`FRAMEWORK_FILES`]. A file that turns out
/// missing is skipped at read time.
pub fn plan(macos_files: &[String]) -> Vec<String> {
    let mut names: Vec<&str> = macos_files
        .iter()
        .map(String::as_str)
        .filter(|n| !n.is_empty() && !n.as_bytes().contains(&b'/'))
        .collect();
    names.sort_unstable();
    names.dedup();
    let mut out = Vec::with_capacity(names.len().saturating_add(FRAMEWORK_FILES.len()));
    let prefix_len = MACOS_DIR.len().saturating_add(1);
    for n in names {
        let mut entry = String::with_capacity(prefix_len.saturating_add(n.len()));
        entry.push_str(MACOS_DIR);
        entry.push('/');
        entry.push_str(n);
        out.push(entry);
    }
    for &framework in &FRAMEWORK_FILES {
        out.push(framework.to_owned());
    }
    out
}

/// The running count against the caps.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Budget {
    caps: Caps,
    read: u64,
}

impl Budget {
    pub fn new(caps: Caps) -> Self {
        Budget { caps, read: 0 }
    }

    /// How many bytes the next `read()` asks for at `elapsed` since the start: the buffer, or less
    /// so the byte cap is never passed; or the cap that stops the run. Time is checked first: a run
    /// out of time reads nothing more.
    pub fn next_len(&self, elapsed: Duration, buffer: usize) -> Result<usize, Stop> {
        if elapsed >= self.caps.max_wall {
            return Err(Stop::TimeCap);
        }
        let remaining = self.caps.max_bytes.saturating_sub(self.read);
        if remaining == 0 {
            return Err(Stop::ByteCap);
        }
        Ok(usize::try_from(remaining).map_or(buffer, |r| r.min(buffer)))
    }

    /// Counts `n` bytes a `read()` returned.
    pub fn add(&mut self, n: usize) {
        self.read = self.read.saturating_add(u64::try_from(n).unwrap_or(u64::MAX));
    }

    pub fn total(&self) -> u64 {
        self.read
    }
}

/// What happened to one planned file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileStatus {
    /// Read to its end.
    Read,
    /// Read in part: a cap stopped the run inside it.
    Partial,
    /// Not in this bundle: skipped.
    Missing,
    /// Could not be opened or read (anything but missing): skipped.
    Error,
    /// A cap stopped the run before it.
    NotReached,
    /// `--dry-run`: what the run would read.
    Planned,
}

impl FileStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            FileStatus::Read => "read",
            FileStatus::Partial => "partial",
            FileStatus::Missing => "missing",
            FileStatus::Error => "error",
            FileStatus::NotReached => "not_reached",
            FileStatus::Planned => "planned",
        }
    }
}

/// One file's line in the report.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileReport {
    /// Relative to the bundle.
    pub file: String,
    pub bytes: u64,
    pub wall_ms: u64,
    pub status: FileStatus,
}

/// What `--dry-run` prints: for each planned file with its size (None: missing), the bytes a run
/// would read under the byte cap alone (the wall-time cap depends on the disk), and the stop the
/// byte cap would cause.
pub fn dry_plan(files: &[(String, Option<u64>)], caps: Caps) -> (Vec<FileReport>, Stop) {
    let mut left = caps.max_bytes;
    let mut stop = Stop::Done;
    let reports = files
        .iter()
        .map(|(file, size)| {
            let (bytes, status) = match size {
                None => (0, FileStatus::Missing),
                Some(_) if left == 0 => {
                    stop = Stop::ByteCap;
                    (0, FileStatus::NotReached)
                }
                Some(size) => {
                    let bytes = (*size).min(left);
                    left = left.saturating_sub(bytes);
                    if bytes < *size {
                        stop = Stop::ByteCap;
                    }
                    (bytes, FileStatus::Planned)
                }
            };
            FileReport { file: file.clone(), bytes, wall_ms: 0, status }
        })
        .collect();
    (reports, stop)
}

/// The one line a run writes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    pub bundle: Option<String>,
    pub caps: Caps,
    pub files: Vec<FileReport>,
    pub total_bytes: u64,
    pub wall_ms: u64,
    pub stop: Stop,
    /// The usage error, for [`Stop::Usage`].
    pub error: Option<String>,
}

impl Report {
    /// One JSON object, no newline.
    pub fn to_json(&self) -> String {
        let files_cap = self
            .files
            .iter()
            .fold(0usize, |acc, f| acc.saturating_add(f.file.len()).saturating_add(64));
        let cap = 160usize
            .saturating_add(self.bundle.as_ref().map_or(4, |b| b.len().saturating_add(4)))
            .saturating_add(self.error.as_ref().map_or(0, |e| e.len().saturating_add(16)))
            .saturating_add(files_cap);
        let mut out = String::with_capacity(cap);
        out.push_str("{\"event\":\"cmux-launch-preread\",\"bundle\":");
        match &self.bundle {
            Some(b) => push_string(&mut out, b),
            None => out.push_str("null"),
        }
        out.push_str(",\"caps\":{\"max_bytes\":");
        push_u64(&mut out, self.caps.max_bytes);
        out.push_str(",\"max_ms\":");
        push_u64(&mut out, millis(self.caps.max_wall));
        out.push_str("},\"files\":[");
        for (i, f) in self.files.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str("{\"file\":");
            push_string(&mut out, &f.file);
            out.push_str(",\"bytes\":");
            push_u64(&mut out, f.bytes);
            out.push_str(",\"wall_ms\":");
            push_u64(&mut out, f.wall_ms);
            out.push_str(",\"status\":\"");
            out.push_str(f.status.as_str());
            out.push_str("\"}");
        }
        out.push_str("],\"total_bytes\":");
        push_u64(&mut out, self.total_bytes);
        out.push_str(",\"wall_ms\":");
        push_u64(&mut out, self.wall_ms);
        out.push_str(",\"stop\":\"");
        out.push_str(self.stop.as_str());
        out.push('"');
        if let Some(error) = &self.error {
            out.push_str(",\"error\":");
            push_string(&mut out, error);
        }
        out.push('}');
        out
    }
}

/// Whole milliseconds, saturating.
pub fn millis(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

const DEC_PAIRS: &[u8; 200] = b"0001020304050607080910111213141516171819\
2021222324252627282930313233343536373839\
4041424344454647484950515253545556575859\
6061626364656667686970717273747576777879\
8081828384858687888990919293949596979899";

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn push_u64(out: &mut String, mut value: u64) {
    let mut buf = [0_u8; 20];
    let mut pos = buf.len();
    while value >= 100 {
        let pair = usize::try_from(value.wrapping_rem(100)).unwrap_or(0).saturating_mul(2);
        value = value.wrapping_div(100);
        pos = pos.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(pos..pos.saturating_add(2)), DEC_PAIRS.get(pair..pair.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    }
    if value >= 10 {
        let pair = usize::try_from(value).unwrap_or(0).saturating_mul(2);
        pos = pos.saturating_sub(2);
        if let (Some(dst), Some(src)) =
            (buf.get_mut(pos..pos.saturating_add(2)), DEC_PAIRS.get(pair..pair.saturating_add(2)))
        {
            dst.copy_from_slice(src);
        }
    } else {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(value).unwrap_or(0));
        }
    }
    if let Some(digits) = buf.get(pos..).and_then(|s| std::str::from_utf8(s).ok()) {
        out.push_str(digits);
    }
}

#[inline]
fn word_needs_json_escape(word: u64) -> bool {
    const HIGH: u64 = 0x8080_8080_8080_8080;
    const ONES: u64 = 0x0101_0101_0101_0101;
    let has_ctrl = word.wrapping_sub(0x2020_2020_2020_2020) & !word & HIGH;
    let xq = word ^ 0x2222_2222_2222_2222;
    let has_quote = xq.wrapping_sub(ONES) & !xq & HIGH;
    let xb = word ^ 0x5C5C_5C5C_5C5C_5C5C;
    let has_backslash = xb.wrapping_sub(ONES) & !xb & HIGH;
    (has_ctrl | has_quote | has_backslash) != 0
}

fn push_string(out: &mut String, s: &str) {
    out.push('"');
    let bytes = s.as_bytes();
    let len = bytes.len();
    let mut chunk_start: usize = 0;
    let mut i: usize = 0;
    while i < len {
        while i.saturating_add(8) <= len {
            let Some(window) = bytes.get(i..i.saturating_add(8)) else {
                break;
            };
            let Ok(arr) = <[u8; 8]>::try_from(window) else {
                break;
            };
            if word_needs_json_escape(u64::from_ne_bytes(arr)) {
                break;
            }
            i = i.saturating_add(8);
        }
        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b >= 0x20 && b != b'"' && b != b'\\' {
            i = i.saturating_add(1);
            continue;
        }
        if chunk_start < i
            && let Some(clean) = s.get(chunk_start..i)
        {
            out.push_str(clean);
        }
        match b {
            b'"' => out.push_str("\\\""),
            b'\\' => out.push_str("\\\\"),
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            b'\t' => out.push_str("\\t"),
            _ => {
                let hi = HEX_LOWER.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
                let lo = HEX_LOWER.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0');
                let seq = [b'\\', b'u', b'0', b'0', hi, lo];
                if let Ok(text) = std::str::from_utf8(&seq) {
                    out.push_str(text);
                }
            }
        }
        i = i.saturating_add(1);
        chunk_start = i;
    }
    if chunk_start < len
        && let Some(tail) = s.get(chunk_start..)
    {
        out.push_str(tail);
    }
    out.push('"');
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Result<Args, String> {
        parse_args(list.iter().map(|s| (*s).to_owned()))
    }

    const MIB: u64 = 1024 * 1024;

    #[test]
    fn default_caps_are_160_mib_and_5_s() {
        let a = args(&[]).unwrap();
        assert_eq!(a.caps.max_bytes, 160 * MIB);
        assert_eq!(a.caps.max_wall, Duration::from_secs(5));
        assert!(!a.dry_run);
        assert_eq!(a.bundle, None);
    }

    #[test]
    fn arguments_parse_and_caps_clamp_to_their_ceilings() {
        let a = args(&[
            "--dry-run",
            "--bundle",
            "/Applications/cmux NEXT.app",
            "--max-bytes",
            "1000",
            "--max-ms",
            "250",
        ])
        .unwrap();
        assert!(a.dry_run);
        assert_eq!(a.bundle.as_deref(), Some(Path::new("/Applications/cmux NEXT.app")));
        assert_eq!(a.caps, Caps { max_bytes: 1000, max_wall: Duration::from_millis(250) });
        let big = args(&["--max-bytes", "99999999999999", "--max-ms", "99999999"]).unwrap();
        assert_eq!(big.caps.max_bytes, MAX_BYTES_CEILING);
        assert_eq!(big.caps.max_wall, MAX_WALL_CEILING);
    }

    #[test]
    fn bad_arguments_are_errors() {
        assert!(args(&["--max-bytes"]).is_err());
        assert!(args(&["--max-bytes", "-1"]).is_err());
        assert!(args(&["--max-ms", "1.5"]).is_err());
        assert!(args(&["--bundle"]).is_err());
        assert!(args(&["--fast"]).is_err());
    }

    #[test]
    fn bundle_is_the_app_that_holds_the_reader() {
        let exe =
            Path::new("/Applications/cmux NEXT.app/Contents/Resources/bin/cmux-launch-preread");
        assert_eq!(bundle_of(exe).as_deref(), Some(Path::new("/Applications/cmux NEXT.app")));
        // The innermost app wins (a helper app inside the bundle would be its own).
        let nested = Path::new("/A.app/Contents/Helpers/B.app/Contents/MacOS/x");
        assert_eq!(bundle_of(nested).as_deref(), Some(Path::new("/A.app/Contents/Helpers/B.app")));
        // Outside a bundle, or an .app with no Contents above the reader: none.
        assert_eq!(bundle_of(Path::new("/usr/local/bin/cmux-launch-preread")), None);
        assert_eq!(bundle_of(Path::new("/tmp/x.app/bin/cmux-launch-preread")), None);
        assert_eq!(bundle_of(Path::new("/tmp/.app/Contents/x")), None);
    }

    #[test]
    fn plan_reads_executables_in_name_order_then_the_frameworks() {
        let p = plan(&[
            "cmux".into(),
            "cmux-stub".into(),
            "Cmux".into(),
            String::new(),
            "a/b".into(),
            "cmux".into(),
        ]);
        assert_eq!(
            p,
            vec![
                "Contents/MacOS/Cmux".to_owned(),
                "Contents/MacOS/cmux".to_owned(),
                "Contents/MacOS/cmux-stub".to_owned(),
                FRAMEWORK_FILES[0].to_owned(),
                FRAMEWORK_FILES[1].to_owned(),
            ]
        );
        assert_eq!(plan(&[]), FRAMEWORK_FILES.iter().map(|f| (*f).to_owned()).collect::<Vec<_>>());
    }

    #[test]
    fn budget_never_reads_past_the_byte_cap() {
        let mut b = Budget::new(Caps { max_bytes: 2 * MIB + 10, max_wall: Duration::from_secs(5) });
        let t = Duration::ZERO;
        assert_eq!(b.next_len(t, BUFFER_BYTES), Ok(BUFFER_BYTES));
        b.add(BUFFER_BYTES);
        b.add(BUFFER_BYTES);
        assert_eq!(b.next_len(t, BUFFER_BYTES), Ok(10));
        b.add(10);
        assert_eq!(b.next_len(t, BUFFER_BYTES), Err(Stop::ByteCap));
        assert_eq!(b.total(), 2 * MIB + 10);
        assert_eq!(
            Budget::new(Caps { max_bytes: 0, ..Caps::default() }).next_len(t, BUFFER_BYTES),
            Err(Stop::ByteCap)
        );
    }

    #[test]
    fn budget_stops_at_the_wall_time_cap_first() {
        let b = Budget::new(Caps { max_bytes: 0, max_wall: Duration::from_secs(5) });
        assert_eq!(
            b.next_len(Duration::from_secs(5), BUFFER_BYTES),
            Err(Stop::TimeCap),
            "time wins a tie"
        );
        let b = Budget::new(Caps::default());
        assert_eq!(b.next_len(Duration::from_millis(4999), BUFFER_BYTES), Ok(BUFFER_BYTES));
        assert_eq!(b.next_len(Duration::from_secs(6), BUFFER_BYTES), Err(Stop::TimeCap));
    }

    #[test]
    fn dry_plan_skips_missing_files_and_names_the_byte_cap() {
        let files = vec![
            ("Contents/MacOS/cmux".to_owned(), Some(30 * MIB)),
            (FRAMEWORK_FILES[0].to_owned(), None),
            (FRAMEWORK_FILES[1].to_owned(), Some(200 * MIB)),
        ];
        let (reports, stop) = dry_plan(&files, Caps::default());
        assert_eq!(stop, Stop::ByteCap);
        assert_eq!(
            reports.iter().map(|r| (r.bytes, r.status)).collect::<Vec<_>>(),
            vec![
                (30 * MIB, FileStatus::Planned),
                (0, FileStatus::Missing),
                (130 * MIB, FileStatus::Planned),
            ]
        );
        let (_, stop) = dry_plan(&files[..2], Caps::default());
        assert_eq!(stop, Stop::Done);
        let (reports, stop) = dry_plan(&files, Caps { max_bytes: 30 * MIB, ..Caps::default() });
        assert_eq!(stop, Stop::ByteCap);
        assert_eq!(reports[2].status, FileStatus::NotReached);
    }

    #[test]
    fn report_is_one_json_line_with_escaped_paths() {
        let r = Report {
            bundle: Some("/Applications/cmux \"NEXT\".app".into()),
            caps: Caps::default(),
            files: vec![FileReport {
                file: "Contents/MacOS/cmux".into(),
                bytes: 5,
                wall_ms: 1,
                status: FileStatus::Read,
            }],
            total_bytes: 5,
            wall_ms: 2,
            stop: Stop::Done,
            error: Some("a\nb".into()),
        };
        let json = r.to_json();
        assert!(!json.contains('\n'));
        assert_eq!(
            json,
            "{\"event\":\"cmux-launch-preread\",\"bundle\":\"/Applications/cmux \\\"NEXT\\\".app\",\
             \"caps\":{\"max_bytes\":167772160,\"max_ms\":5000},\
             \"files\":[{\"file\":\"Contents/MacOS/cmux\",\"bytes\":5,\"wall_ms\":1,\"status\":\"read\"}],\
             \"total_bytes\":5,\"wall_ms\":2,\"stop\":\"done\",\"error\":\"a\\nb\"}"
        );
        let none = Report { bundle: None, files: vec![], error: None, stop: Stop::NoBundle, ..r };
        assert!(none.to_json().contains("\"bundle\":null"));
        assert!(none.to_json().ends_with("\"stop\":\"no_bundle\"}"));
    }

    #[test]
    fn report_json_escapes_control_chars_and_formats_u64_extremes() {
        let r = Report {
            bundle: Some("/Applications/cmux\\NEXT.app".into()),
            caps: Caps { max_bytes: 0, max_wall: Duration::from_millis(9) },
            files: vec![FileReport {
                file: "a\x00\x07\x1f\t\r\nb".into(),
                bytes: u64::MAX,
                wall_ms: 100,
                status: FileStatus::Partial,
            }],
            total_bytes: 12_345_678_901,
            wall_ms: 0,
            stop: Stop::ByteCap,
            error: Some("err:\x01\x1b".into()),
        };
        let json = r.to_json();
        assert_eq!(
            json,
            format!(
                "{{\"event\":\"cmux-launch-preread\",\"bundle\":\"/Applications/cmux\\\\NEXT.app\",\
                 \"caps\":{{\"max_bytes\":0,\"max_ms\":9}},\
                 \"files\":[{{\"file\":\"a\\u0000\\u0007\\u001f\\t\\r\\nb\",\"bytes\":{},\"wall_ms\":100,\"status\":\"partial\"}}],\
                 \"total_bytes\":12345678901,\"wall_ms\":0,\"stop\":\"byte_cap\",\"error\":\"err:\\u0001\\u001b\"}}",
                u64::MAX
            )
        );
        // Exact Contents path still matches bundle_of.
        assert_eq!(
            bundle_of(Path::new("/Applications/cmux.app/Contents")).as_deref(),
            Some(Path::new("/Applications/cmux.app"))
        );
    }

    #[test]
    fn report_to_json_escapes_all_control_chars_and_formats_u64_bounds() {
        let mut ctrl = String::from("0123456789abcdef");
        for b in 0u8..0x20 {
            ctrl.push(char::from(b));
        }
        ctrl.push_str("\"\\—ünïcode-tail-0123456789");
        let r = Report {
            bundle: Some(ctrl),
            caps: Caps { max_bytes: u64::MAX, max_wall: Duration::from_millis(99) },
            files: vec![
                FileReport { file: "a".into(), bytes: 0, wall_ms: 9, status: FileStatus::Read },
                FileReport { file: "b".into(), bytes: 10, wall_ms: 100, status: FileStatus::Error },
            ],
            total_bytes: 1_000_000_000,
            wall_ms: 0,
            stop: Stop::Done,
            error: None,
        };
        let json = r.to_json();
        assert!(json.contains("\\u0000"));
        assert!(json.contains("\\u0007"));
        assert!(json.contains("\\u001f"));
        assert!(json.contains("\\n"));
        assert!(json.contains("\\r"));
        assert!(json.contains("\\t"));
        assert!(json.contains("\\\"\\\\—ünïcode-tail-0123456789"));
        assert!(json.contains(&format!("\"max_bytes\":{}", u64::MAX)));
        assert!(json.contains("\"max_ms\":99"));
        assert!(json.contains("\"bytes\":0,\"wall_ms\":9"));
        assert!(json.contains("\"bytes\":10,\"wall_ms\":100"));
    }

    #[test]
    fn bundle_of_handles_contents_edge_paths() {
        assert_eq!(
            bundle_of(Path::new("/Applications/cmux NEXT.app/Contents")).as_deref(),
            Some(Path::new("/Applications/cmux NEXT.app"))
        );
        assert_eq!(
            bundle_of(Path::new("/Applications/cmux NEXT.app/Contents/")).as_deref(),
            Some(Path::new("/Applications/cmux NEXT.app"))
        );
        assert_eq!(
            bundle_of(Path::new("/Applications/cmux NEXT.app/./Contents/MacOS/cmux")).as_deref(),
            Some(Path::new("/Applications/cmux NEXT.app"))
        );
    }
}
