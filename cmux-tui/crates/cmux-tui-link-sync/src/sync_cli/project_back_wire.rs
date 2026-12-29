use super::*;

/// What [`apply`] did.
#[derive(Default)]
pub(crate) struct Applied {
    pub(crate) written: u64,
    pub(crate) deleted: u64,
    pub(crate) modes: u64,
    /// By conflicting path: the file the machine's version went to (none when nothing to keep,
    /// or this Mac already had the same bytes).
    pub(crate) beside: BTreeMap<String, Option<String>>,
}

/// SHA-256 of this Mac's file at `relative` and its permissions, as a transaction checks it.
pub(crate) fn expected_here(root: &Dir, relative: &str) -> anyhow::Result<Expected> {
    let (parent, name) =
        place::parent_of(root, relative)?.with_context(|| format!("{relative} is gone here"))?;
    let mut file = parent.open_file(&name)?;
    let permissions = local::permissions_of(file.metadata()?.mode());
    let mut hasher = Sha256::new();
    std::io::copy(&mut file, &mut hasher)?;
    Ok(Expected { sha256: hex(&hasher.finalize()), permissions })
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Applies the plan's files as one transaction (module docs), then its modes and the conflicts'
/// files beside.
pub(crate) fn apply(
    root_path: &Path,
    staging: &Staging,
    received: &Path,
    manifest: &Manifest,
    plan: &Plan,
) -> anyhow::Result<Applied> {
    let root = Dir::open(root_path)?;
    let mut applied = Applied::default();
    // Each check before the transaction moves anything: hashes of what it replaces or deletes.
    let mut expected: BTreeMap<String, Expected> = BTreeMap::new();
    for delete in plan.deletes.iter().filter(|delete| delete.kind == Kind::File) {
        expected.insert(delete.path.clone(), expected_here(&root, &delete.path)?);
    }
    for write in plan.writes.iter().filter(|write| write.replaces == Some(Kind::File)) {
        expected.insert(write.path.clone(), expected_here(&root, &write.path)?);
    }
    let expected_of = |path: &str| {
        expected.get(path).with_context(|| format!("{path} was not checked before the change"))
    };
    let mut transaction = Transaction::new(root_path, &staging.0)?;
    let mut staged_number = 0u64;
    let outcome = (|| -> anyhow::Result<()> {
        for delete in &plan.deletes {
            match delete.kind {
                Kind::File => transaction.delete(&delete.path, expected_of(&delete.path)?)?,
                Kind::Link => {
                    let text = manifest
                        .resolve(&delete.path)
                        .and_then(|index| manifest.entry(index))
                        .and_then(|entry| entry.link.clone())
                        .unwrap_or_default();
                    transaction.remove_link(&delete.path, &text)?;
                }
                // Folders go once empty, after the transaction.
                Kind::Dir => continue,
            }
            applied.deleted += 1;
        }
        for write in &plan.writes {
            match write.replaces {
                Some(Kind::Link) => {
                    let text = manifest
                        .resolve(&write.path)
                        .and_then(|index| manifest.entry(index))
                        .and_then(|entry| entry.link.clone())
                        .unwrap_or_default();
                    transaction.remove_link(&write.path, &text)?;
                }
                Some(Kind::File) if write.kind != Kind::File => {
                    transaction.delete(&write.path, expected_of(&write.path)?)?;
                }
                Some(Kind::Dir) if write.kind != Kind::Dir => {
                    let (parent, name) = place::parent_of(&root, &write.path)?
                        .with_context(|| format!("{} is gone here", write.path))?;
                    parent.remove_empty_dir(&name).with_context(|| {
                        format!("{} here still holds files; the machine made it a file", write.path)
                    })?;
                }
                _ => {}
            }
            match write.kind {
                Kind::File => {
                    staged_number += 1;
                    let name = format!("back-{staged_number}");
                    let staged = staging.0.join(&name);
                    std::fs::rename(received.join(&write.path), &staged)?;
                    std::fs::set_permissions(
                        &staged,
                        std::fs::Permissions::from_mode(local::permissions_of(write.mode)),
                    )?;
                    let replaced = if write.replaces == Some(Kind::File) {
                        Some(expected_of(&write.path)?)
                    } else {
                        None
                    };
                    transaction.write(&write.path, &name, replaced)?;
                }
                Kind::Link => {
                    transaction.link(&write.path, write.link.as_deref().unwrap_or_default())?;
                }
                Kind::Dir => transaction.folder(&write.path)?,
            }
            applied.written += 1;
        }
        Ok(())
    })();
    if let Err(error) = outcome {
        if let Err(left) = transaction.roll_back() {
            staging.keep();
            bail!(
                "{error:#}; these could not be put back and are in {}: {}",
                staging.0.display(),
                left.join(", ")
            );
        }
        return Err(error.context("nothing changed here"));
    }
    transaction.finish();
    for delete in plan.deletes.iter().filter(|delete| delete.kind == Kind::Dir) {
        if let Ok(Some((parent, name))) = place::parent_of(&root, &delete.path) {
            let _ = parent.remove_empty_dir(&name);
        }
    }
    for chmod in &plan.modes {
        let (file, _, _) = place::open_beneath(root_path, &chmod.path)?;
        file.set_permissions(std::fs::Permissions::from_mode(local::permissions_of(chmod.mode)))?;
        applied.modes += 1;
    }
    for conflict in &plan.conflicts {
        let machine = received.join(&conflict.path);
        let side = if conflict.beside && machine.is_file() {
            let bytes = std::fs::read(&machine)?;
            let same = place::open_beneath(root_path, &conflict.path).ok().is_some_and(
                |(mut file, _, _)| {
                    let mut here = Vec::new();
                    file.read_to_end(&mut here).is_ok() && here == bytes
                },
            );
            if same { None } else { Some(merge::write_conflict(&root, &conflict.path, &bytes)?) }
        } else {
            None
        };
        applied.beside.insert(conflict.path.clone(), side);
    }
    Ok(applied)
}

/// One request-only dial (`projection.brought_back`, `projection.release`): the machine's answer,
/// `Err` with it when refused.
pub(crate) fn dial_answer(socket: &Path, line: &Value) -> anyhow::Result<Result<Value, Value>> {
    dial_answer_with(socket, line, ANSWER_WAIT, &BRING_BACK_MARK)
}

/// [`dial_answer`], waiting up to `wait` for the answer (a pin fetches before it answers).
pub(crate) fn dial_answer_within(
    socket: &Path,
    line: &Value,
    wait: Duration,
) -> anyhow::Result<Result<Value, Value>> {
    dial_answer_with(socket, line, wait, &ONCE)
}

pub(crate) fn dial_answer_with(
    socket: &Path,
    line: &Value,
    wait: Duration,
    patience: &Patience,
) -> anyhow::Result<Result<Value, Value>> {
    let (answer, _) = dial_raw(socket, line, &[], wait, patience)?;
    Ok(if field(&answer, "/ok").as_bool() == Some(true) { Ok(answer) } else { Err(answer) })
}

/// The value at `pointer` in a machine's answer, `null` when it has none.
pub(crate) fn field<'a>(answer: &'a Value, pointer: &str) -> &'a Value {
    static NULL: Value = Value::Null;
    answer.pointer(pointer).unwrap_or(&NULL)
}

/// One Bring Back read (`projection.layer`, `projection.files`): `line` (with an id added) and
/// `body`, then the machine's answer line,
/// refused unless ok; the stream after it.
pub(crate) fn dial(
    socket: &Path,
    line: &Value,
    body: &[u8],
) -> anyhow::Result<(Value, Steady<BufReader<UnixStream>>)> {
    let (answer, reader) = dial_raw(socket, line, body, ANSWER_WAIT, &BRING_BACK_READ)?;
    let reader = Steady { inner: reader, wait: ANSWER_WAIT };
    if field(&answer, "/ok").as_bool() != Some(true) {
        let code = answer.get("error_code");
        if code.is_none_or(|code| code.as_str() == Some("projection.unavailable")) {
            bail!("the machine does not serve Bring Back for projected folders: {answer}");
        }
        bail!("{}", field(&answer, "/error").as_str().unwrap_or("the machine refused Bring Back"));
    }
    Ok((answer, reader))
}

/// How a dial asks again when the machine gave no answer.
pub(crate) struct Patience {
    /// The pause before each new ask after the machine could not be reached or closed the link
    /// without a word: one ask more than pauses, then the dial fails naming every ask.
    pub(crate) pauses: &'static [Duration],
    /// Asks more after a whole wait went unanswered, for a request the machine may take twice
    /// (a listing or a read, never a mark or a drop).
    pub(crate) silent_again: usize,
}

/// Why a dial got no answer line.
#[derive(Debug)]
pub(crate) enum NoAnswer {
    /// Nothing listened at the link's socket (the link not started, or restarting).
    Unreachable(std::io::Error),
    /// The link took the request and closed without a word: the machine asleep, restarting or
    /// out of reach (its link drops the circuit it cannot carry).
    Closed,
    /// The whole wait passed with no answer line. A socket read past its timeout reads as
    /// `WouldBlock` on macOS ("Resource temporarily unavailable (os error 35)") and `TimedOut`
    /// on Linux: never shown as such.
    Silent,
}

impl NoAnswer {
    pub(crate) fn of_io(error: std::io::Error) -> Result<Self, std::io::Error> {
        use std::io::ErrorKind::{
            BrokenPipe, ConnectionAborted, ConnectionReset, TimedOut, UnexpectedEof, WouldBlock,
        };
        match error.kind() {
            WouldBlock | TimedOut => Ok(Self::Silent),
            BrokenPipe | ConnectionAborted | ConnectionReset | UnexpectedEof => Ok(Self::Closed),
            _ => Err(error),
        }
    }

    pub(crate) fn of_connect(error: std::io::Error) -> Result<Self, std::io::Error> {
        use std::io::ErrorKind::{ConnectionRefused, NotFound};
        match error.kind() {
            ConnectionRefused | NotFound => Ok(Self::Unreachable(error)),
            _ => Self::of_io(error),
        }
    }

    pub(crate) fn why(&self, socket: &Path, wait: Duration) -> String {
        match self {
            Self::Unreachable(error) => {
                format!("the machine's link at {} is not up ({error})", socket.display())
            }
            Self::Closed => "the machine closed the link without answering (asleep, restarting \
                             or out of reach)"
                .to_owned(),
            Self::Silent => format!("the machine did not answer within {wait:?}"),
        }
    }
}

/// [`dial`], ok or not: asked again as `patience` says while the machine gives no answer.
pub(crate) fn dial_raw(
    socket: &Path,
    line: &Value,
    body: &[u8],
    wait: Duration,
    patience: &Patience,
) -> anyhow::Result<(Value, BufReader<UnixStream>)> {
    let began = Instant::now();
    let (mut asks, mut silent) = (0usize, 0usize);
    loop {
        asks += 1;
        // The whole pull's deadline caps this ask's wait, so a hung-up machine ends it clearly.
        let wait = match left_of_pull()? {
            Some(left) => wait.min(left),
            None => wait,
        };
        let missed = match ask_once(socket, line, body, wait)? {
            Ok(answered) => return Ok(answered),
            Err(missed) => missed,
        };
        let again = match missed {
            NoAnswer::Silent => {
                silent += 1;
                silent <= patience.silent_again && asks <= patience.pauses.len()
            }
            NoAnswer::Unreachable(_) | NoAnswer::Closed => asks <= patience.pauses.len(),
        };
        if !again {
            let why = missed.why(socket, wait);
            if asks == 1 {
                bail!("{why}");
            }
            bail!("{why}; asked {asks} times over {} s", began.elapsed().as_secs());
        }
        let pause = patience.pauses.get(asks - 1).or(patience.pauses.last());
        std::thread::sleep(pause.copied().unwrap_or_default());
    }
}

/// One ask: the machine's answer line and the stream after it, or why it gave none.
pub(crate) fn ask_once(
    socket: &Path,
    line: &Value,
    body: &[u8],
    wait: Duration,
) -> anyhow::Result<Result<(Value, BufReader<UnixStream>), NoAnswer>> {
    let mut stream = match UnixStream::connect(socket) {
        Ok(stream) => stream,
        Err(error) => {
            return match NoAnswer::of_connect(error) {
                Ok(missed) => Ok(Err(missed)),
                Err(error) => Err(anyhow::Error::new(error)
                    .context(format!("cannot reach the machine at {}", socket.display()))),
            };
        }
    };
    let mut line = line.clone();
    if let Some(fields) = line.as_object_mut() {
        fields.insert("id".to_owned(), json!(1));
    }
    let mut bytes = serde_json::to_vec(&line)?;
    bytes.push(b'\n');
    let sent = stream
        .write_all(&bytes)
        .and_then(|()| stream.write_all(body))
        .and_then(|()| stream.flush());
    if let Err(error) = sent {
        return Ok(Err(NoAnswer::of_io(error)?));
    }
    stream.set_read_timeout(Some(wait))?;
    let mut reader = BufReader::with_capacity(256 * 1024, stream);
    let mut answer = String::new();
    match reader.read_line(&mut answer) {
        Ok(0) => return Ok(Err(NoAnswer::Closed)),
        Ok(_) => {}
        // A partial line before the cut is still a machine that never answered.
        Err(error) => return Ok(Err(NoAnswer::of_io(error)?)),
    }
    if answer.trim().is_empty() {
        return Ok(Err(NoAnswer::Closed));
    }
    let answer: Value = serde_json::from_str(answer.trim())
        .with_context(|| format!("the machine answered {answer:?}"))?;
    Ok(Ok((answer, reader)))
}

/// The stream after a machine's answer line, read to its end: a read that would block (a spurious
/// `EAGAIN`, or `EINTR`) is read again, and only a whole wait of silence fails, named as that,
/// never as "Resource temporarily unavailable (os error 35)".
pub(crate) struct Steady<R> {
    pub(crate) inner: R,
    pub(crate) wait: Duration,
}

impl<R: std::io::Read> std::io::Read for Steady<R> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        use std::io::ErrorKind::{Interrupted, TimedOut, WouldBlock};
        let silent_since = Instant::now();
        loop {
            match self.inner.read(buf) {
                Err(error) if matches!(error.kind(), Interrupted | WouldBlock | TimedOut) => {
                    if silent_since.elapsed() >= self.wait {
                        return Err(std::io::Error::new(
                            TimedOut,
                            format!(
                                "the machine went silent for {:?} in the middle of its answer",
                                self.wait
                            ),
                        ));
                    }
                    if error.kind() != Interrupted {
                        std::thread::sleep(Duration::from_millis(20));
                    }
                }
                read => return read,
            }
        }
    }
}

/// Exactly `bytes` of the machine's `what` from `reader`, however many reads it takes; an end
/// before them is named as the copy breaking off, never taken as a shorter `what`.
pub(crate) fn body(
    reader: &mut impl std::io::Read,
    bytes: u64,
    what: &str,
) -> anyhow::Result<Vec<u8>> {
    let mut raw = Vec::new();
    reader.take(bytes).read_to_end(&mut raw).map_err(|error| broke_off(error.into(), what))?;
    anyhow::ensure!(
        raw.len() as u64 == bytes,
        "the machine's {what} ended early ({} of {bytes} bytes); nothing changed here",
        raw.len()
    );
    Ok(raw)
}

/// A stream read that failed part way, in words: Bring Back changed nothing yet.
pub(crate) fn broke_off(error: anyhow::Error, what: &str) -> anyhow::Error {
    let ended = error
        .downcast_ref::<std::io::Error>()
        .is_some_and(|io| io.kind() == std::io::ErrorKind::UnexpectedEof);
    if ended {
        return anyhow::anyhow!("the machine's {what} ended early; nothing changed here");
    }
    error.context(format!("the machine's {what} broke off; nothing changed here"))
}
