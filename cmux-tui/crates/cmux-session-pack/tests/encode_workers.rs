//! A pack capped to one encode worker (`with_encode_workers`) spends its CPU on the calling thread
//! alone, so a priority that thread set holds for all of it, and packs the same chunks as an
//! uncapped one.
//!
//! cmux#85724: acpmux's background seals lowered their own thread and then encoded at zstd level
//! 19 on one spawned thread a core, each at normal priority: an idle daemon at 100-180% CPU.
//! Its own binary, one test: the process's CPU clock is this test's alone.

use cmux_session_pack::{Params, Store, encode_workers, pack, with_encode_workers};
use std::fmt::Write as _;

fn log(lines: usize) -> Vec<u8> {
    let mut out = String::new();
    let mut x = 0x2545_f491_4f6c_dd1du64;
    let mut rnd = || {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x
    };
    for i in 0..lines {
        let text: String =
            (0..(rnd() % 700)).map(|_| char::from(b'a' + (rnd() % 26) as u8)).collect();
        writeln!(out, "{{\"seq\":{i},\"at\":{i},\"dir\":\"in\",\"kind\":\"agent_message\",\"msg\":{{\"text\":\"{text}\"}}}}").unwrap();
    }
    out.into_bytes()
}

#[cfg(unix)]
fn cpu(clock: libc::clockid_t) -> std::time::Duration {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: a valid clock id and an out pointer to a timespec.
    assert_eq!(unsafe { libc::clock_gettime(clock, &raw mut ts) }, 0);
    std::time::Duration::new(ts.tv_sec as u64, ts.tv_nsec as u32)
}

#[test]
#[cfg(unix)]
fn one_encode_worker_packs_on_the_calling_thread_alone() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("log.ndjson");
    std::fs::write(&file, log(6000)).unwrap();
    // Many small segments at a slow level: enough chunks that an uncapped pack spreads them.
    let params = Params { segment_bytes: 32 << 10, level: 12, ..Params::default() };

    assert_eq!(with_encode_workers(1, || encode_workers(64)), 1);
    assert_eq!(with_encode_workers(0, || encode_workers(64)), 1, "never fewer than one");
    assert_eq!(with_encode_workers(3, || with_encode_workers(1, || encode_workers(64))), 1);
    assert_eq!(with_encode_workers(3, || encode_workers(64)), 3);
    let cores = std::thread::available_parallelism().map_or(1, usize::from);
    assert_eq!(encode_workers(64), cores.min(64), "the cap ends with its call");

    let capped_store = Store::new(dir.path().join("capped"));
    let (thread0, process0) =
        (cpu(libc::CLOCK_THREAD_CPUTIME_ID), cpu(libc::CLOCK_PROCESS_CPUTIME_ID));
    let (capped, stats) = with_encode_workers(1, || {
        pack(&capped_store, "s", std::slice::from_ref(&file), &params, false).unwrap()
    });
    let thread = cpu(libc::CLOCK_THREAD_CPUTIME_ID) - thread0;
    let process = cpu(libc::CLOCK_PROCESS_CPUTIME_ID) - process0;
    assert!(capped.segments.len() > 20, "{} segments", capped.segments.len());
    assert!(stats.new_chunks > 20, "{stats:?}");
    // Every encode ran here: the process spent (almost) nothing on any other thread.
    assert!(
        thread.as_secs_f64() >= process.as_secs_f64() * 0.9,
        "a capped pack spent {process:?} of CPU, only {thread:?} of it on the calling thread"
    );

    let free_store = Store::new(dir.path().join("free"));
    let (free, _) = pack(&free_store, "s", &[file], &params, false).unwrap();
    assert_eq!(capped.segments, free.segments, "the cap changes no chunk");
}
