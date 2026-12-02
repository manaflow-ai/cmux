//! `__resume-exec FILE`: what a respawned terminal's shell runs to resume a
//! program that reported its own resume command (OSC 7577,
//! docs/program-resume.md). The daemon wrote FILE once, private to this
//! user, with the program's argv and directory; this reads it, removes it,
//! enters the directory and becomes the program (execvp), so the program is
//! the shell's foreground job and no argument is ever shell source.

#[cfg(unix)]
pub(crate) fn run(path: &std::ffi::OsStr) -> u8 {
    use std::io::Read as _;
    use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
    use std::os::unix::process::CommandExt as _;

    let path = std::path::Path::new(path);
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path);
    let Ok(mut file) = file else {
        eprintln!("cmux: this resume was already used or is gone");
        return 1;
    };
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    let private = file
        .metadata()
        .is_ok_and(|meta| meta.is_file() && meta.uid() == uid && meta.mode() & 0o077 == 0);
    let _ = std::fs::remove_file(path);
    if !private {
        eprintln!("cmux: not resuming: the resume file is not private");
        return 1;
    }
    let mut text = String::new();
    if file.read_to_string(&mut text).is_err() {
        eprintln!("cmux: not resuming: the resume file cannot be read");
        return 1;
    }
    let Ok(body) = serde_json::from_str::<serde_json::Value>(&text) else {
        eprintln!("cmux: not resuming: the resume file is damaged");
        return 1;
    };
    let argv: Vec<String> = body["argv"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|arg| arg.as_str().map(str::to_string))
        .collect();
    let Some((program, args)) = argv.split_first() else {
        eprintln!("cmux: not resuming: the resume file names no program");
        return 1;
    };
    if let Some(cwd) = body["cwd"].as_str()
        && std::env::set_current_dir(cwd).is_err()
        && body["cwd_from_key"].as_bool() == Some(true)
    {
        eprintln!("cmux: not resuming {program}: {cwd} is gone");
        return 1;
    }
    let error = std::process::Command::new(program).args(args).exec();
    eprintln!("cmux: could not resume {program}: {error}");
    127
}

#[cfg(not(unix))]
pub(crate) fn run(_path: &std::ffi::OsStr) -> u8 {
    eprintln!("cmux: resuming a program is not supported here");
    1
}
