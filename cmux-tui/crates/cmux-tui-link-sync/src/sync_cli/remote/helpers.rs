use super::*;

/// Whether `error` says the machine's daemon has no symlink ops
/// (`fs-symlink-v1`): it refused the op itself (unknown to it, or denied by
/// an older link gate), not the one path.
pub(crate) fn lacks_symlinks(error: &anyhow::Error) -> bool {
    refusal_code(error).is_some_and(|code| {
        code == "fs.unavailable" || !(code.starts_with("fs.") || code == "params.invalid")
    })
}

pub(crate) fn refusal_code(error: &anyhow::Error) -> Option<&str> {
    error.downcast_ref::<FsRefusal>().map(|refusal| refusal.code.as_str())
}

/// Whether the machine at `socket` still answers: a `ping` on a connection of its own, answered
/// within `probe`. A machine busy with another connection's request answers it beside.
pub(crate) fn alive(socket: &Path, probe: Duration) -> bool {
    let Ok(mut stream) = dial(socket, Some(probe), Some(probe)) else { return false };
    if stream.write_all(b"{\"id\":1,\"cmd\":\"ping\"}\n").is_err() {
        return false;
    }
    let mut answer = Vec::new();
    let read =
        Read::take(&mut BufReader::new(&mut stream), 64 * 1024).read_until(b'\n', &mut answer);
    read.is_ok_and(|read| read > 0)
        && serde_json::from_slice::<Value>(&answer).is_ok_and(|answer| answer.is_object())
}

/// A connection to `socket` with these read and write timeouts.
pub(crate) fn dial(
    socket: &Path,
    read: Option<Duration>,
    write: Option<Duration>,
) -> anyhow::Result<UnixStream> {
    let stream = UnixStream::connect(socket)
        .with_context(|| format!("cannot connect to {}", socket.display()))?;
    stream.set_read_timeout(read)?;
    // A machine that stops reading must not hold a write (and a
    // caller's lock) forever either.
    stream.set_write_timeout(write)?;
    Ok(stream)
}

/// How long a request of `request_bytes` may wait for its answer: one
/// `silence` (the socket's read timeout) plus the time the request takes to
/// cross a link at [`MIN_LINK_BYTES_PER_SECOND`].
pub(crate) fn answer_budget(silence: Option<Duration>, request_bytes: usize) -> Duration {
    let bytes = u64::try_from(request_bytes).unwrap_or(u64::MAX);
    let crossing = Duration::from_millis(bytes.saturating_mul(1000) / MIN_LINK_BYTES_PER_SECOND);
    silence.unwrap_or(IO_DEADLINE).saturating_add(crossing)
}

/// Whether `error` is a socket timeout ([`crate::socket_timed_out`]).
pub(crate) fn timed_out(error: &std::io::Error) -> bool {
    crate::socket_timed_out(error)
}

/// A socket error as the person reads it: a timeout says what stalled and
/// for how long instead of "Resource temporarily unavailable (os error 35)".
pub(crate) fn stalled(
    error: std::io::Error,
    what: &str,
    silence: Option<Duration>,
) -> anyhow::Error {
    if !timed_out(&error) {
        return error.into();
    }
    match silence {
        Some(silence) => anyhow!("{what} (nothing moved for {} s)", silence.as_secs()),
        None => anyhow!("{what}"),
    }
}

/// Up to [`PART_BYTES`] from `reader`; empty at its end.
pub(crate) fn read_part(reader: &mut dyn Read) -> anyhow::Result<Vec<u8>> {
    let mut part = Vec::with_capacity(PART_BYTES.min(1 << 20));
    Read::take(&mut *reader, PART_BYTES as u64).read_to_end(&mut part)?;
    Ok(part)
}

pub(crate) fn encode(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

/// `request` with the bytes of `part` on its line: `coded` (its encoding with
/// `decoded_size`) when there is one, else plain base64 as before.
pub(crate) fn with_bytes(mut request: Value, part: &[u8], coded: Option<Coded>) -> Value {
    match coded {
        Some((encoding, wire)) => {
            request.set("bytes_base64", json!(encode(&wire)));
            request.set("encoding", json!(encoding));
            request.set("decoded_size", json!(part.len()));
        }
        None => {
            request.set("bytes_base64", json!(encode(part)));
        }
    }
    request
}

/// A part's wire form: the `encoding` it says and its bytes.
pub(crate) type Coded = (&'static str, Vec<u8>);

/// How `part` of a file of `kind` goes, in cmux-bytes' order: stored when the kind is already
/// compressed or a sample of it is near random (no compressor pass spent on it); else zstd at
/// `zstd` when the machine takes it, else deflate when it takes that and the start shrinks; and
/// the compressed form only when it is under `keep_ratio` of the raw bytes.
pub(crate) fn choose(
    part: &[u8],
    kind: cmux_bytes::classify::Kind,
    zstd: Option<i32>,
    deflate: bool,
) -> anyhow::Result<Option<Coded>> {
    let params = cmux_bytes::params::Params::default();
    if part.len() < 64
        || kind == cmux_bytes::classify::Kind::Compressed
        || cmux_bytes::entropy::bits_per_byte(part, params.entropy_sample)
            >= params.entropy_store_bits
    {
        return Ok(None);
    }
    let coded = match zstd {
        Some(level) => (cmux_tui_git::fs_ops::ZSTD, zstd::bulk::compress(part, level)?),
        None if deflate && shrinks(part) => (cmux_tui_git::fs_ops::DEFLATE, self::deflate(part)?),
        None => return Ok(None),
    };
    #[allow(
        clippy::cast_precision_loss,
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        reason = "a part is at most PART_BYTES and keep_ratio is in 0..=1, so the product fits a usize"
    )]
    let keep = (part.len() as f64 * params.keep_ratio) as usize;
    Ok((coded.1.len() < keep).then_some(coded))
}

/// The zstd level for this Mac's link: cmux-bytes' `level_for` on the copy estimate's rate
/// (measured, or its first guess), so a slow link gets more compression and a fast one less.
pub(crate) fn zstd_level() -> i32 {
    let (rate, _) = super::super::estimate::rate();
    if rate == 0 {
        return DEFAULT_ZSTD_LEVEL;
    }
    #[allow(clippy::cast_precision_loss, reason = "a link rate in bytes/s is far below 2^52")]
    let link = cmux_bytes::policy::Link { bytes_per_sec: rate as f64, rtt: 0.0, cores: 1 };
    cmux_bytes::policy::level_for(&link, &cmux_bytes::params::Params::default())
}

/// The last name of `path` (all of it when it has no `/`).
pub(crate) fn name_of(path: &str) -> &str {
    path.trim_end_matches('/').rsplit('/').next().unwrap_or(path)
}

/// Whether the start of `part` shrinks by more than a tenth (and by more
/// than the fields that say it is compressed).
pub(crate) fn shrinks(part: &[u8]) -> bool {
    let probe = part.get(..PROBE_BYTES).unwrap_or(part);
    deflate(probe).is_ok_and(|wire| {
        wire.len().saturating_add(64) < probe.len()
            && wire.len().saturating_mul(10) < probe.len().saturating_mul(9)
    })
}

pub(crate) fn deflate(bytes: &[u8]) -> std::io::Result<Vec<u8>> {
    let level = flate2::Compression::new(DEFLATE_LEVEL);
    let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), level);
    encoder.write_all(bytes)?;
    encoder.finish()
}

/// The answer line for `id` on a write stream, waited for up to `budget`; a dropped stream is
/// [`Dropped`].
pub(crate) fn stream_answer(
    reader: &mut BufReader<UnixStream>,
    id: u64,
    budget: Duration,
    progress: &mut dyn FnMut(),
) -> anyhow::Result<Value> {
    let answer_by = Instant::now() + budget;
    let mut line = Vec::new();
    let mut limited = Read::take(&mut *reader, MAX_ANSWER_BYTES + 1);
    let read = loop {
        match limited.read_until(b'\n', &mut line) {
            Ok(_) => break line.len(),
            Err(error) if timed_out(&error) && Instant::now() < answer_by => progress(),
            Err(error) if timed_out(&error) => {
                return Err(stalled(error, "the machine did not answer the write stream", None));
            }
            Err(error) => {
                return Err(
                    Dropped(format!("the write stream to the machine dropped: {error}")).into()
                );
            }
        }
    };
    if read == 0 || line.last() != Some(&b'\n') {
        return Err(Dropped("the machine daemon closed the write stream".into()).into());
    }
    let answer: Value = serde_json::from_slice(&line).context("the answer is not JSON")?;
    if answer.get("id") != Some(&json!(id)) {
        bail!("the machine daemon answered another request on a write stream");
    }
    Ok(answer)
}

/// Whether a stream answer says `ok: true`.
pub(crate) fn answered_ok(answer: &Value) -> bool {
    answer.get("ok").and_then(Value::as_bool) == Some(true)
}

/// The refusal an `ok: false` answer carries.
pub(crate) fn refusal_of(answer: &Value) -> FsRefusal {
    FsRefusal {
        code: answer.get("error_code").and_then(Value::as_str).unwrap_or("fs.unknown").to_string(),
        message: answer.get("error").and_then(Value::as_str).unwrap_or_default().to_string(),
    }
}

pub(crate) fn revision_of(data: &Value) -> anyhow::Result<String> {
    data.get("entry")
        .and_then(|entry| entry.get("revision"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| anyhow!("the write answered no revision"))
}

/// `path`'s parent folder and last name.
pub(crate) fn split(path: &str) -> anyhow::Result<(&str, &str)> {
    let trimmed = path.trim_end_matches('/');
    let (parent, name) =
        trimmed.rsplit_once('/').ok_or_else(|| anyhow!("not an absolute path: {path}"))?;
    Ok((if parent.is_empty() { "/" } else { parent }, name))
}
