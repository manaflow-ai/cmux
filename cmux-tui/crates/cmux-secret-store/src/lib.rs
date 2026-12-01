//! The OS secret store through its command line tools: the macOS Keychain (`/usr/bin/security`)
//! and the Secret Service (`secret-tool`). A value only ever goes to the tool's stdin, never to
//! argv, a log or an error; values read from a person come from a no-echo prompt or stdin.
//! Moved out of acpmux (`cli::harness_secret`, `config::profile_env`) for `cmux vault` and
//! `cmux keys`.

use std::io::{BufRead, IsTerminal, Read, Write};

use anyhow::{Result, anyhow, bail};
use zeroize::Zeroizing;

pub mod store;

/// Largest value read from stdin, in bytes.
pub const MAX_SECRET_BYTES: usize = 64 * 1024;

/// How to store a value: the program, its arguments (never the value) and
/// what goes to its stdin. `stdin` holds the value: it is zeroed on drop.
#[derive(PartialEq, Eq)]
pub struct StoreCommand {
    pub argv: Vec<String>,
    pub stdin: Zeroizing<String>,
}

impl StoreCommand {
    /// The program it runs (`argv[0]`), for messages.
    fn program(&self) -> &str {
        self.argv.first().map_or("", String::as_str)
    }
}

impl std::fmt::Debug for StoreCommand {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StoreCommand").field("argv", &self.argv).field("stdin", &"***").finish()
    }
}

/// The command that deletes one item by its service and account.
pub fn delete_item(os: &str, service: &str, account: &str) -> StoreCommand {
    let argv: Vec<String> = if os == "macos" {
        ["/usr/bin/security", "delete-generic-password", "-s", service, "-a", account]
            .iter()
            .map(|s| (*s).to_owned())
            .collect()
    } else {
        ["secret-tool", "clear", "service", service, "account", account]
            .iter()
            .map(|s| (*s).to_owned())
            .collect()
    };
    StoreCommand { argv, stdin: Zeroizing::new(String::new()) }
}

/// The store command for one secret store item (`service`, `account`, `label`); the value only
/// ever goes to the command's stdin. Also `cmux cloud secret set` (service `cmux-cloud-secret`).
pub fn store_item(
    os: &str,
    service: &str,
    account: &str,
    label: &str,
    value: &str,
) -> Result<StoreCommand> {
    if value.is_empty() {
        bail!("the value is empty");
    }
    if value.contains(['\n', '\r', '\0']) {
        bail!("the value has a line break or NUL byte; a secret must be one line");
    }
    Ok(if os == "macos" {
        let head = format!(
            "add-generic-password -U -s {} -a {} -l {} -w ",
            security_quote(service),
            security_quote(account),
            security_quote(label)
        );
        // Every value byte may need an escape, plus the quotes and line end.
        let mut stdin = Zeroizing::new(String::with_capacity(head.len() + 2 * value.len() + 3));
        stdin.push_str(&head);
        push_security_quoted(&mut stdin, value);
        stdin.push('\n');
        StoreCommand { argv: vec!["/usr/bin/security".into(), "-i".into()], stdin }
    } else {
        let mut stdin = Zeroizing::new(String::with_capacity(value.len()));
        stdin.push_str(value);
        StoreCommand {
            argv: [
                "secret-tool",
                "store",
                "--label",
                label,
                "service",
                service,
                "account",
                account,
            ]
            .iter()
            .map(|s| (*s).to_owned())
            .collect(),
            stdin,
        }
    })
}

/// A word for `security -i`'s command parser: double quotes, with `\` and
/// `"` escaped.
fn security_quote(text: &str) -> String {
    let mut out = String::with_capacity(2 * text.len() + 2);
    push_security_quoted(&mut out, text);
    out
}

/// Appends `text` as a `security -i` word to `out` without a temporary copy.
fn push_security_quoted(out: &mut String, text: &str) {
    out.push('"');
    for c in text.chars() {
        if matches!(c, '\\' | '"') {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
}

/// Run the store command. Its output is discarded: `security` may echo.
pub fn run_store(cmd: &StoreCommand) -> Result<()> {
    match run_status(cmd, "nothing was stored")? {
        status if status.success() => Ok(()),
        status => bail!("{} failed ({status}); nothing was stored", cmd.argv[0]),
    }
}

/// `security delete-generic-password`'s exit status for an item that is not there
/// (errSecItemNotFound).
const SECURITY_ITEM_NOT_FOUND: i32 = 44;

/// Run a [`delete_item`]. An item already gone is fine (`security` exits 44;
/// `secret-tool clear` exits 0 either way); any other failure is an error, which a
/// remove reports instead of claiming the key is gone.
pub fn run_delete(cmd: &StoreCommand) -> Result<()> {
    match run_status(cmd, "the key may still be there")? {
        status if status.success() => Ok(()),
        status
            if status.code() == Some(SECURITY_ITEM_NOT_FOUND)
                && cmd.argv.first().is_some_and(|a| a.ends_with("/security")) =>
        {
            Ok(())
        }
        status => bail!("{} failed ({status})", cmd.program()),
    }
}

/// Runs `cmd` (its stdin written, its output discarded) for at most 60 s; `left`
/// says what a timeout leaves behind.
fn run_status(cmd: &StoreCommand, left: &str) -> Result<std::process::ExitStatus> {
    use std::process::{Command, Stdio};
    use wait_timeout::ChildExt;
    let mut child = Command::new(&cmd.argv[0])
        .args(&cmd.argv[1..])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| anyhow!("cannot run {}: {e}", cmd.argv[0]))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(cmd.stdin.as_bytes())?;
    }
    match child.wait_timeout(std::time::Duration::from_secs(60))? {
        Some(status) => Ok(status),
        None => {
            let _ = child.kill();
            let _ = child.wait();
            bail!("{} did not finish in 60 s; {left}", cmd.program())
        }
    }
}

/// Read the value: a no-echo prompt on a terminal, else all of stdin with
/// one trailing line break removed.
pub fn read_value(key: &str) -> Result<Zeroizing<String>> {
    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        let value = read_hidden_line(&format!("Value for {key} (input hidden): "))?;
        eprintln!();
        return Ok(value);
    }
    read_secret_from(&mut stdin.lock())
}

/// All of `input` (at most [`MAX_SECRET_BYTES`]) with one trailing line
/// break removed. One buffer, sized before the read, holds the value from
/// the read to the drop (zeroed then), so no reallocation leaves a copy.
pub fn read_secret_from(input: &mut impl Read) -> Result<Zeroizing<String>> {
    let mut buf = Zeroizing::new(Vec::with_capacity(MAX_SECRET_BYTES + 1));
    input.take(MAX_SECRET_BYTES as u64 + 1).read_to_end(&mut buf)?;
    if buf.len() > MAX_SECRET_BYTES {
        bail!("the value is longer than {MAX_SECRET_BYTES} bytes");
    }
    let mut value = match String::from_utf8(std::mem::take(&mut *buf)) {
        Ok(text) => Zeroizing::new(text),
        Err(e) => {
            drop(Zeroizing::new(e.into_bytes()));
            bail!("the value is not UTF-8");
        }
    };
    if value.ends_with('\n') {
        value.pop();
        if value.ends_with('\r') {
            value.pop();
        }
    }
    Ok(value)
}

/// One line from the terminal with echo off; echo is restored on every path.
/// The line goes into one presized buffer that is zeroed on drop; a line
/// longer than [`MAX_SECRET_BYTES`] is refused.
#[cfg(unix)]
fn read_hidden_line(prompt: &str) -> Result<Zeroizing<String>> {
    let fd = libc::STDIN_FILENO;
    let mut saved = std::mem::MaybeUninit::<libc::termios>::uninit();
    // SAFETY: tcgetattr fills `saved` for a valid fd or fails without touching it.
    if unsafe { libc::tcgetattr(fd, saved.as_mut_ptr()) } != 0 {
        bail!("cannot read the terminal settings");
    }
    // SAFETY: tcgetattr succeeded, so `saved` is initialized.
    let saved = unsafe { saved.assume_init() };
    let mut quiet = saved;
    quiet.c_lflag &= !libc::ECHO;
    // SAFETY: a termios copied from tcgetattr, for the same fd.
    if unsafe { libc::tcsetattr(fd, libc::TCSAFLUSH, &quiet) } != 0 {
        bail!("cannot turn off terminal echo; pipe the value on stdin instead");
    }
    // The prompt only once echo is off: a value typed (or pasted) early never shows.
    eprint!("{prompt}");
    let _ = std::io::stderr().flush();
    let mut line = Zeroizing::new(String::with_capacity(MAX_SECRET_BYTES + 2));
    let read = std::io::stdin().lock().take(MAX_SECRET_BYTES as u64 + 2).read_line(&mut line);
    // SAFETY: restores the settings read above.
    unsafe { libc::tcsetattr(fd, libc::TCSAFLUSH, &saved) };
    read?;
    let end = line.trim_end_matches(['\n', '\r']).len();
    line.truncate(end);
    if line.len() > MAX_SECRET_BYTES {
        bail!("the value is longer than {MAX_SECRET_BYTES} bytes");
    }
    Ok(line)
}
/// Windows port: console echo control comes in a later landing; a value
/// piped on stdin works.
#[cfg(not(unix))]
fn read_hidden_line(_prompt: &str) -> Result<Zeroizing<String>> {
    bail!("cannot turn off terminal echo; pipe the value on stdin instead")
}

/// The password in `security find-generic-password -g` output (stderr):
/// `password: "text"` for printable ASCII, `password: 0x<HEX>  "<escaped>"`
/// for anything else (UTF-8 included), `password: ` for an empty one. The
/// `0x` form is the only one decoded, so an ASCII secret that looks like hex
/// stays as it is. (`-w` prints bare hex for non-ASCII and cannot be told
/// apart from such a secret.)
pub fn parse_security_password(stderr: &str) -> Option<String> {
    let line = stderr
        .lines()
        .find_map(|l| l.strip_prefix("password: ").or_else(|| (l == "password:").then_some("")))?;
    if let Some(hex) = line.strip_prefix("0x") {
        let hex = hex.split_whitespace().next().unwrap_or_default();
        if hex.len() % 2 != 0 {
            return None;
        }
        let bytes: Option<Vec<u8>> = (0..hex.len())
            .step_by(2)
            .map(|i| hex.get(i..i + 2).and_then(|pair| u8::from_str_radix(pair, 16).ok()))
            .collect();
        return String::from_utf8(bytes?).ok();
    }
    if line.is_empty() {
        return Some(String::new());
    }
    let inner = line.strip_prefix('"')?.strip_suffix('"')?;
    Some(inner.to_owned())
}
