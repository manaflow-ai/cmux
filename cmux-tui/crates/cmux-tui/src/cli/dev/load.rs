//! `cmux dev load [--cpu-threads N] [--cpu-duty PCT] [--ram-mb MB] [--seconds N]`: CPU and memory
//! pressure on this Mac, held until SIGTERM or SIGINT, for the Dev Knobs' Load section (cmux-config
//! `dev_knobs.rs` `Plan::processes`, the app starts and stops it). The load is `cmux-fault`'s, the
//! harness's own: N spinning threads at PCT of each 10 ms slice, and MB of written, so resident,
//! memory.
//!
//! It also ends when its parent goes (looked at every second), so an app that crashed or was
//! killed never leaves load behind. One JSON line on stdout says what it holds once it holds it,
//! one more why it let go. `--seconds` (tests, scripts) ends it after that long.

use std::sync::OnceLock;
use std::time::{Duration, Instant};

use cmux_fault::Trace;
use cmux_fault::load::{CPU_THREADS_MAX, CpuLoad, RamLoad};
use serde_json::json;

const USAGE: &str =
    "usage: cmux dev load [--cpu-threads N] [--cpu-duty PCT] [--ram-mb MB] [--seconds N]
  holds CPU load (N spinning threads, each busy PCT of the time; PCT defaults to 90) and MB of
  resident memory until SIGTERM, SIGINT or its parent exits; --seconds ends it after that long";

/// The most memory it holds: the Dev Knobs' own ceiling (`load.ramMb`), twice over.
pub(super) const RAM_MB_MAX: u64 = 65_536;
const DEFAULT_DUTY: u32 = 90;
/// How often it looks for a signal or a gone parent.
const POLL: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Options {
    pub cpu_threads: usize,
    pub cpu_duty: u32,
    pub ram_mb: u64,
    pub seconds: Option<u64>,
}

/// The words after `dev load`; `Err` is the message to print, `Ok(None)` asks for help.
pub(super) fn parse(words: &[String]) -> Result<Option<Options>, String> {
    let mut options = Options { cpu_threads: 0, cpu_duty: DEFAULT_DUTY, ram_mb: 0, seconds: None };
    let mut words = words.iter();
    while let Some(word) = words.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        if matches!(flag, "-h" | "--help") {
            return Ok(None);
        }
        let mut value = |max: u64| -> Result<u64, String> {
            let text = inline
                .clone()
                .or_else(|| words.next().cloned())
                .ok_or_else(|| format!("{flag} takes a number"))?;
            text.parse::<u64>()
                .ok()
                .filter(|n| *n <= max)
                .ok_or_else(|| format!("{flag} takes 0 to {max}, not {text:?}"))
        };
        match flag {
            "--cpu-threads" => options.cpu_threads = value(CPU_THREADS_MAX as u64)? as usize,
            "--cpu-duty" => options.cpu_duty = value(100)? as u32,
            "--ram-mb" => options.ram_mb = value(RAM_MB_MAX)?,
            "--seconds" => options.seconds = Some(value(u64::from(u32::MAX))?).filter(|s| *s > 0),
            _ => return Err(format!("unknown option {word:?}")),
        }
    }
    if options.cpu_threads == 0 && options.ram_mb == 0 {
        return Err("nothing to hold: give --cpu-threads or --ram-mb".to_owned());
    }
    Ok(Some(options))
}

/// `cmux dev load ...`; None for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let rest = args.strip_prefix(&["dev".to_owned(), "load".to_owned()])?;
    Some(match parse(rest) {
        Ok(Some(options)) => run(&options),
        Ok(None) => {
            println!("{USAGE}");
            0
        }
        Err(message) => {
            eprintln!("cmux dev load: {message}\n{USAGE}");
            2
        }
    })
}

/// Why the load ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum End {
    Signal,
    ParentGone,
    Seconds,
}

fn run(options: &Options) -> i32 {
    // The parent as it was at the start: every later look compares with it.
    let _ = parent_gone();
    let trace = Trace::new();
    let cpu = (options.cpu_threads > 0).then(|| {
        let load = CpuLoad::start(options.cpu_threads, &trace);
        load.set_duty(options.cpu_duty);
        load
    });
    let bytes = options.ram_mb << 20;
    let mut ram = RamLoad::with_ceiling(bytes, &trace);
    ram.set(bytes);
    let started = Instant::now();
    println!(
        "{}",
        json!({
            "event": "holding",
            "pid": std::process::id(),
            "cpu_threads": cpu.as_ref().map_or(0, CpuLoad::threads),
            "cpu_duty": cpu.as_ref().map_or(0, CpuLoad::duty),
            "ram_mb": ram.held() >> 20,
        })
    );
    let end = loop {
        if crate::shutdown_requested() {
            break End::Signal;
        }
        if parent_gone() {
            break End::ParentGone;
        }
        let left =
            options.seconds.map(|s| Duration::from_secs(s).saturating_sub(started.elapsed()));
        if left.is_some_and(|left| left.is_zero()) {
            break End::Seconds;
        }
        std::thread::sleep(left.map_or(POLL, |left| left.min(POLL)));
    };
    ram.set(0);
    drop(cpu);
    let reason = match end {
        End::Signal => "signal",
        End::ParentGone => "parent-gone",
        End::Seconds => "seconds",
    };
    println!(
        "{}",
        json!({"event": "released", "reason": reason, "held_ms": started.elapsed().as_millis() as u64})
    );
    0
}

/// Whether this process's parent is gone: its parent now is not the one of the first call (an
/// orphan is handed to launchd, init or a subreaper). A helper the app starts ends on its own when
/// the app crashes (`dev load`, `app perf sim`); call it once at the start to name the parent.
pub(in crate::cli) fn parent_gone() -> bool {
    static FIRST: OnceLock<libc::pid_t> = OnceLock::new();
    // SAFETY: getppid has no preconditions and cannot fail.
    let now = unsafe { libc::getppid() };
    now != *FIRST.get_or_init(|| now)
}

#[cfg(test)]
#[path = "load_tests.rs"]
mod tests;
