use super::*;

pub(crate) fn serve_reads(
    reader: BufReader<UnixStream>,
    source: &(dyn Source + Sync),
    packed: bool,
) {
    if let Ok(writer) = reader.get_ref().try_clone() {
        let reader = cmux_tui_git::projection::LineReader::new(reader);
        let _ = if packed {
            answer_asks_packed(reader, cmux_tui_git::projection::LineWriter::binary(writer), source)
        } else {
            answer_asks(reader, cmux_tui_git::projection::LineWriter::new(writer), source)
        };
    }
}

/// What a dial offers the machine besides the manifest bytes it carries.
#[derive(Clone, Copy)]
pub(crate) enum Offer<'a> {
    Attach,
    Full,
    Revision(&'a Value),
    Head,
    Extend,
}

pub(crate) fn note_failure(last: &mut Option<String>, error: &anyhow::Error) {
    let text = format!("{error:#}");
    if last.as_deref() != Some(text.as_str()) {
        eprintln!("cmux link project: {text}");
        *last = Some(text);
    }
}

pub(crate) fn retry_wait(via_quiet: bool, backoff: &mut Duration) -> Duration {
    if via_quiet {
        return QUIET_RETRY;
    }
    let wait = *backoff;
    *backoff = (*backoff * 2).min(Duration::from_secs(10));
    wait
}

pub(crate) fn quiet_socket(socket: &Path) -> Option<PathBuf> {
    let mut path = socket.as_os_str().to_owned();
    path.push(".quiet");
    let path = PathBuf::from(path);
    std::fs::symlink_metadata(&path).ok().filter(|meta| meta.file_type().is_socket())?;
    Some(path)
}

pub(crate) fn redial(
    socket: &Path,
    name: &str,
    at: &str,
    snap: Option<&snapshot::Snapshot>,
    offer: Offer<'_>,
) -> (anyhow::Result<(BufReader<UnixStream>, Value)>, bool) {
    if let Some(quiet) = quiet_socket(socket)
        && let Ok(stream) = UnixStream::connect(&quiet)
    {
        return (ask(stream, name, at, snap, offer, true), true);
    }
    (dial(socket, name, at, snap, offer, true), false)
}

pub(crate) fn dial(
    socket: &Path,
    name: &str,
    at: &str,
    snap: Option<&snapshot::Snapshot>,
    offer: Offer<'_>,
    redial: bool,
) -> anyhow::Result<(BufReader<UnixStream>, Value)> {
    let stream = UnixStream::connect(socket)
        .with_context(|| format!("cannot reach the machine at {}", socket.display()))?;
    ask(stream, name, at, snap, offer, redial)
}

pub(crate) const UNANSWERED: &str =
    "the machine closed the link without answering (asleep or unreachable)";

pub(crate) fn unanswered(error: std::io::Error) -> anyhow::Error {
    use std::io::ErrorKind::{
        BrokenPipe, ConnectionAborted, ConnectionReset, TimedOut, UnexpectedEof, WouldBlock,
    };
    match error.kind() {
        ConnectionReset | ConnectionAborted | BrokenPipe | UnexpectedEof => {
            anyhow::anyhow!("{UNANSWERED}: {error}")
        }
        // A read past its timeout: `WouldBlock` on macOS ("Resource temporarily unavailable (os
        // error 35)"), `TimedOut` on Linux. Named as the wait it is, never as the errno.
        WouldBlock | TimedOut => {
            anyhow::anyhow!("the machine did not answer within {START_WAIT:?}")
        }
        _ => error.into(),
    }
}

pub(crate) fn ask(
    mut stream: UnixStream,
    name: &str,
    at: &str,
    snap: Option<&snapshot::Snapshot>,
    offer: Offer<'_>,
    redial: bool,
) -> anyhow::Result<(BufReader<UnixStream>, Value)> {
    let manifest_bytes = snap.map_or(0, snapshot::Snapshot::len);
    let mut line = json!({
        "id": 1,
        "cmd": cmux_tui_git::projection::SERVE,
        "name": name,
        "at": at,
        "manifest_bytes": manifest_bytes,
        "redial": redial,
        "lines": true,
        "wire": cmux_tui_git::projection::WIRE,
    });
    if let (Some(from), Some(object)) = (SERVED_FOLDER.get(), line.as_object_mut()) {
        object.insert("from".into(), json!(from));
    }
    let read_only = SERVED_FOLDER
        .get()
        .is_some_and(|from| super::super::sync_back::read_only(Path::new(from)).is_some());
    if let (true, Some(object)) = (read_only, line.as_object_mut()) {
        object.insert("read_only".into(), json!(true));
    }
    let extra = match offer {
        Offer::Attach | Offer::Full => None,
        Offer::Revision(revision) => Some(("revision", revision.clone())),
        Offer::Head => Some(("head", Value::Bool(true))),
        Offer::Extend => Some(("extend", Value::Bool(true))),
    };
    if let (Some((key, value)), Some(object)) = (extra, line.as_object_mut()) {
        object.insert(key.into(), value);
    }
    let mut bytes = serde_json::to_vec(&line)?;
    bytes.push(b'\n');
    let sent = stream
        .write_all(&bytes)
        .and_then(|()| match snap {
            Some(snap) => snap.send(&stream),
            None => snapshot::Snapshot::send_slice(&[], &stream),
        })
        .and_then(|()| stream.flush());
    if let Err(error) = sent {
        return Err(unanswered(error));
    }
    stream.set_read_timeout(Some(START_WAIT))?;
    let mut reader = BufReader::with_capacity(256 * 1024, stream);
    let mut answer = String::new();
    if reader.read_line(&mut answer).map_err(unanswered)? == 0 {
        bail!(UNANSWERED);
    }
    let answer: Value = serde_json::from_str(answer.trim())
        .with_context(|| format!("the machine answered {answer:?}"))?;
    read_only_kept(read_only, &answer)?;
    if ok(&answer) {
        reader.get_ref().set_read_timeout(Some(cmux_projection::link::MAC_IDLE))?;
        reader.get_ref().set_write_timeout(Some(cmux_projection::link::MAC_IDLE))?;
    }
    Ok((reader, answer))
}

/// The error code when a read-only folder's machine mounted it writable.
pub const READ_ONLY_UNSUPPORTED: &str = "projection.read_only_unsupported";

/// `Err` when `read_only` was asked and the machine's mount answer does not say it is.
pub fn read_only_kept(read_only: bool, answer: &Value) -> anyhow::Result<()> {
    let mounted = answer.get("ok").and_then(Value::as_bool) == Some(true);
    if read_only
        && mounted
        && answer.pointer("/data/read_only").and_then(Value::as_bool) != Some(true)
    {
        bail!(
            "{READ_ONLY_UNSUPPORTED}: the machine mounted this read-only folder writable; update its \
             cmux before projecting it"
        );
    }
    Ok(())
}

/// Builds the carry files for the default-on projection swap.
pub(crate) fn projection_carry(folder: &Path) -> Option<CarryFiles> {
    if !cmux_projection::git_swap::enabled() {
        return None;
    }
    local::GitDirs::of(folder).ok().flatten()?;
    let output = |args: &[&str]| {
        cmux_process::Command::new("git")
            .current_dir(folder)
            .args(args)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_TERMINAL_PROMPT", "0")
            .output()
            .ok()
            .filter(|output| output.status.success())
    };
    if output(&["rev-parse", "--show-prefix"])?.stdout != b"\n" {
        return None;
    }
    if output(&["config", "--get", "extensions.partialClone"]).is_some() {
        return None;
    }
    let base = String::from_utf8(output(&["rev-parse", "--verify", "HEAD^{commit}"])?.stdout)
        .ok()?
        .trim()
        .to_owned();
    if !(base.len() == 40 || base.len() == 64) || !base.bytes().all(|byte| byte.is_ascii_hexdigit())
    {
        return None;
    }
    let unique = format!("cmux-projection-carry-{}", std::process::id());
    let folder_out = std::env::temp_dir().join(unique);
    if std::fs::create_dir(&folder_out).is_err() {
        return None;
    }
    let pack_path = folder_out.join("carry.pack");
    if carry::pack_projection(folder, &base, &pack_path).is_err() {
        let _ = std::fs::remove_dir_all(&folder_out);
        return None;
    }
    let base_path = folder_out.join("carry.base");
    if std::fs::write(&base_path, format!("{base}\n")).is_err() {
        let _ = std::fs::remove_dir_all(&folder_out);
        return None;
    }
    Some(CarryFiles { base_path, pack_path, folder: folder_out })
}

/// What a projected file's bytes are named by in Bring Back's base until a pull reads them.
#[cfg(test)]
pub(crate) fn stand_in(size: u64, mtime_ns: i64) -> String {
    format!("{STAND_IN}s{size}-n{mtime_ns}")
}

pub(crate) const STAND_IN: &str = "projected:";

/// Whether `sha256` is a [`stand_in`], not a hash.
pub(crate) fn is_stand_in(sha256: &str) -> bool {
    sha256.starts_with(STAND_IN)
}

/// Whether this Mac's file `meta` is still the one the [`stand_in`] `sha256` names.
pub(crate) fn stand_in_matches_values(sha256: &str, size: u64, mtime_ns: i64) -> bool {
    let Some(rest) = sha256.strip_prefix(STAND_IN).and_then(|s| s.strip_prefix('s')) else {
        return false;
    };
    let Some((size_s, mtime_s)) = rest.split_once("-n") else {
        return false;
    };
    let mut buf = [0u8; 24];
    fn fmt_u64(mut v: u64, dst: &mut [u8; 24]) -> &[u8] {
        let mut pos = dst.len();
        loop {
            pos -= 1;
            if let Some(slot) = dst.get_mut(pos) {
                *slot = b'0' + (v % 10) as u8;
            }
            v /= 10;
            if v == 0 {
                break;
            }
        }
        dst.get(pos..).unwrap_or_default()
    }
    if size_s.as_bytes() != fmt_u64(size, &mut buf) {
        return false;
    }
    let mtime_bytes = if mtime_ns < 0 {
        let Some(unsigned) = mtime_s.strip_prefix('-') else {
            return false;
        };
        unsigned.as_bytes()
    } else {
        mtime_s.as_bytes()
    };
    mtime_bytes == fmt_u64(mtime_ns.unsigned_abs(), &mut buf)
}

pub(crate) fn stand_in_matches(sha256: &str, meta: &std::fs::Metadata) -> bool {
    meta.is_file() && stand_in_matches_values(sha256, meta.len(), mtime_ns(meta))
}

pub(crate) fn mtime_ns(meta: &std::fs::Metadata) -> i64 {
    meta.mtime().saturating_mul(1_000_000_000).saturating_add(meta.mtime_nsec())
}

/// Up to `len` bytes of `opened` at `offset`, cut at `size`; `None` when it cannot be read.
pub(crate) fn read_range(
    opened: &std::fs::File,
    size: u64,
    offset: u64,
    len: u32,
) -> Option<Vec<u8>> {
    let want = u64::from(len).min(size.saturating_sub(offset));
    let mut bytes = vec![0u8; usize::try_from(want).unwrap_or(0)];
    let mut got = 0usize;
    while let Some(rest) = bytes.get_mut(got..).filter(|rest| !rest.is_empty()) {
        match opened.read_at(rest, offset.saturating_add(got as u64)) {
            Ok(0) => break,
            Ok(read) => got = got.saturating_add(read),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
    }
    bytes.truncate(got);
    Some(bytes)
}

/// File bytes this server answered the machine with, over every connection of one projection.
#[derive(Default)]
pub(crate) struct Sent {
    pub(crate) reads: AtomicU64,
    pub(crate) bytes: AtomicU64,
    pub(crate) logged: Mutex<Option<Instant>>,
}

impl Sent {
    pub(crate) fn line(&self) -> Value {
        json!({
            "reads": self.reads.load(Ordering::Relaxed),
            "bytes": self.bytes.load(Ordering::Relaxed),
        })
    }

    pub(crate) fn log_now_and_then(&self) {
        let Ok(mut logged) = self.logged.lock() else { return };
        if logged.is_some_and(|at| at.elapsed() < Duration::from_secs(1)) {
            return;
        }
        *logged = Some(Instant::now());
        eprintln!("cmux link project: sent {}", self.line());
    }
}

/// A [`Source`] that counts what it answers in [`Sent`].
pub(crate) struct Counted<'a> {
    pub(crate) source: &'a (dyn Source + Sync),
    pub(crate) sent: &'a Sent,
}

impl Counted<'_> {
    pub(crate) fn note(&self, part: Part) -> Part {
        if part.status == wire::OK || part.status == wire::OK_ZSTD {
            self.sent.reads.fetch_add(1, Ordering::Relaxed);
            self.sent.bytes.fetch_add(part.bytes.len() as u64, Ordering::Relaxed);
            self.sent.log_now_and_then();
        }
        part
    }
}

impl Source for Counted<'_> {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        self.note(self.source.read(entry, offset, len))
    }

    fn whole(&self, entry: u32) -> Part {
        self.note(self.source.whole(entry))
    }

    fn stored(&self, since: u32) -> Vec<Part> {
        self.source.stored(since)
    }
}
