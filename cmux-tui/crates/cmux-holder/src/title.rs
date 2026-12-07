//! The holder's process title: what `ps` shows for it.
//!
//! A holder outlives every daemon (its parent is launchd once its first
//! daemon is gone) and its `--owner` mark names the daemon that started
//! it, which a later daemon replaces. On 2026-12-06 an agent short of PTYs
//! read such a line (`--owner ...@1210`, parent 1, 44 h old) as a leaked,
//! orphaned holder and killed it with its 434 shells: every terminal of the
//! person's cmux, served by a live daemon all along. So the holder says in
//! its own command line, while it runs, whether a daemon uses it now (and
//! which), how many terminals it keeps open, and that ending it closes them.
//!
//! The daemon reserves the room: [`STATUS_FLAG`] and [`reserved_status`]
//! (spaces) first on the holder's command line. The holder overwrites that
//! argument's bytes in place, which is what `ps` reads (`KERN_PROCARGS2`
//! reads the process's own argument area). Never past the reserved bytes:
//! nothing else of the command line (`--socket`, `--owner`) changes, so
//! `tag_teardown.py` finds the holder as before. Without the slot (a test's
//! or an older daemon's command line) the holder changes nothing.

/// The argument whose value is the holder's status.
pub const STATUS_FLAG: &str = "--status";

/// Bytes of status the daemon reserves.
pub const STATUS_WIDTH: usize = 112;

/// The value a daemon passes after [`STATUS_FLAG`]: room for the status.
pub fn reserved_status() -> String {
    format!("{:<STATUS_WIDTH$}", "starting")
}

/// What the holder says about itself.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Status {
    /// A daemon is linked; its pid when the socket tells it.
    pub linked: Option<Option<i32>>,
    pub terminals: usize,
}

impl Status {
    pub(crate) fn text(self) -> String {
        let plural = if self.terminals == 1 { "" } else { "s" };
        let n = self.terminals;
        match self.linked {
            Some(Some(pid)) => {
                format!(
                    "in use: {n} open terminal{plural} of cmux pid {pid}; ending this closes them"
                )
            }
            Some(None) => {
                format!("in use: {n} open terminal{plural} of cmux; ending this closes them")
            }
            None if n == 0 => "idle: no terminal, no cmux linked; exits by itself".to_owned(),
            None => format!(
                "waiting for cmux: {n} open terminal{plural}; ends them by itself if cmux does not come back"
            ),
        }
    }
}

/// The reserved argument's bytes, when the command line has one.
pub(crate) struct Title {
    /// Address and length (an address, so the holder stays `Send`).
    #[cfg(target_vendor = "apple")]
    slot: Option<(usize, usize)>,
    shown: Option<Status>,
}

impl Title {
    /// Find the value after [`STATUS_FLAG`] in this process's arguments.
    /// Call before any thread exists; the holder is single-threaded.
    pub(crate) fn find() -> Self {
        Self {
            #[cfg(target_vendor = "apple")]
            // SAFETY: the holder is single-threaded; see `apple_slot`.
            slot: unsafe { apple_slot() },
            shown: None,
        }
    }

    /// Show `status`, when it changed.
    pub(crate) fn show(&mut self, status: Status) {
        if self.shown == Some(status) {
            return;
        }
        self.shown = Some(status);
        #[cfg(target_vendor = "apple")]
        if let Some((start, len)) = self.slot {
            let start = start as *mut u8;
            let text = status.text();
            let bytes = text.as_bytes();
            for index in 0..len {
                // Spaces after the text, never a NUL: `ps` splits arguments
                // at NULs, and the count of them must stay as it was.
                let byte = bytes.get(index).copied().filter(|byte| *byte != 0).unwrap_or(b' ');
                // SAFETY: `start..start + len` is the reserved argument's
                // bytes (`apple_slot`), short of its NUL.
                unsafe { start.add(index).write(byte) };
            }
        }
    }
}

/// The bytes of the argument after [`STATUS_FLAG`], short of its NUL.
///
/// # Safety
///
/// No other thread may read or write the process's arguments meanwhile.
#[cfg(target_vendor = "apple")]
unsafe fn apple_slot() -> Option<(usize, usize)> {
    // SAFETY: dyld's own argc/argv, valid for the life of the process.
    let (argc, argv) = unsafe { (*libc::_NSGetArgc(), *libc::_NSGetArgv()) };
    if argv.is_null() {
        return None;
    }
    let args: Vec<*mut libc::c_char> =
        // SAFETY: argv holds argc pointers.
        (0..usize::try_from(argc).ok()?).map(|index| unsafe { *argv.add(index) }).collect();
    let at = args.iter().position(|arg| {
        // SAFETY: each argument is a NUL-terminated string.
        !arg.is_null()
            && unsafe { std::ffi::CStr::from_ptr(*arg) }.to_bytes() == STATUS_FLAG.as_bytes()
    })?;
    let value = *args.get(at + 1)?;
    // SAFETY: NUL-terminated.
    let len = unsafe { std::ffi::CStr::from_ptr(value) }.to_bytes().len();
    (len > 0).then_some((value as usize, len))
}
