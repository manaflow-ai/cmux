//! `__resume-exec FILE`: what a respawned terminal's shell runs to resume a
//! program that reported its own resume command (OSC 7577,
//! docs/program-resume.md). The daemon wrote FILE once, private to this
//! user, with the program's argv and directory; this reads it, removes it,
//! enters the directory and becomes the program (execvp), so the program is
//! the shell's foreground job and no argument is ever shell source.

/// `cmux __resume-exec FILE`, what a respawned terminal resuming its program
/// (OSC 7577) runs: checked first in `main`, before any other setup, so the
/// program starts as from the shell. `None` for any other command line.
pub(crate) fn from_args() -> Option<u8> {
    let mut args = std::env::args_os().skip(1);
    if args.next().as_deref() != Some(std::ffi::OsStr::new("__resume-exec")) {
        return None;
    }
    Some(run(&args.next()?))
}

#[cfg(unix)]
pub(crate) fn run(path: &std::ffi::OsStr) -> u8 {
    use std::io::Read as _;
    use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};

    let path = std::path::Path::new(path);
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let private = |meta: &std::fs::Metadata| meta.uid() == uid && meta.mode() & 0o077 == 0;
    // Only a file the daemon wrote: `<state>/resume-exec/<16 chars>.json`, in
    // a private folder of this user. Any other path (a typo, a pasted line)
    // is never opened, let alone removed.
    let in_folder = path.is_absolute()
        && resume_file_name(path)
        && path.parent().is_some_and(|dir| {
            dir.file_name().is_some_and(|name| name == "resume-exec")
                && std::fs::symlink_metadata(dir).is_ok_and(|meta| meta.is_dir() && private(&meta))
        });
    if !in_folder {
        eprintln!("cmux: not resuming: {} is no resume file of cmux", path.display());
        return 1;
    }
    // No symlink, and no wait on a FIFO; the checks read the open file.
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(path);
    let Ok(mut file) = file else {
        eprintln!("cmux: this resume was already used or is gone");
        return 1;
    };
    if !file.metadata().is_ok_and(|meta| meta.is_file() && private(&meta)) {
        eprintln!("cmux: not resuming: the resume file is not private");
        return 1;
    }
    // One use: removed before it is read, so it never runs twice.
    let _ = std::fs::remove_file(path);
    let mut text = String::new();
    if file.read_to_string(&mut text).is_err() {
        eprintln!("cmux: not resuming: the resume file cannot be read");
        return 1;
    }
    let Ok(body) = serde_json::from_str::<serde_json::Value>(&text) else {
        eprintln!("cmux: not resuming: the resume file is damaged");
        return 1;
    };
    let argv: Vec<String> = body
        .get("argv")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|arg| arg.as_str().map(str::to_string))
        .collect();
    let Some((program, args)) = argv.split_first() else {
        eprintln!("cmux: not resuming: the resume file names no program");
        return 1;
    };
    if let Some(cwd) = body.get("cwd").and_then(serde_json::Value::as_str)
        && std::env::set_current_dir(cwd).is_err()
        && body.get("cwd_from_key").and_then(serde_json::Value::as_bool) == Some(true)
    {
        eprintln!("cmux: not resuming {program}: {cwd} is gone");
        return 1;
    }
    let Some(path) = find_program(program) else {
        eprintln!("cmux: could not resume {program}: not found");
        return 127;
    };
    let error = cmux_process::exec_replace(&path, args, std::env::vars_os());
    eprintln!("cmux: could not resume {program}: {error}");
    127
}

/// Whether `path`'s file name is one the daemon's `write_exec_file` makes:
/// 16 URL-safe base64 characters and `.json`.
#[cfg(unix)]
fn resume_file_name(path: &std::path::Path) -> bool {
    path.file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_suffix(".json"))
        .is_some_and(|stem| {
            stem.len() == 16
                && stem.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        })
}

/// `program` as the shell would run it: a path when it names one, else the
/// first executable file of that name on `PATH`.
#[cfg(unix)]
pub(crate) fn find_program(program: &str) -> Option<std::path::PathBuf> {
    use std::os::unix::fs::PermissionsExt as _;
    let runnable = |path: &std::path::Path| {
        std::fs::metadata(path)
            .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
    };
    if program.contains('/') {
        let path = std::path::PathBuf::from(program);
        return runnable(&path).then_some(path);
    }
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .filter(|dir| !dir.as_os_str().is_empty())
        .map(|dir| dir.join(program))
        .find(|candidate| runnable(candidate))
}

#[cfg(not(unix))]
pub(crate) fn run(_path: &std::ffi::OsStr) -> u8 {
    eprintln!("cmux: resuming a program is not supported here");
    1
}
