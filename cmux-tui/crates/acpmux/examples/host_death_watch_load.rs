//! Load on the agent-host death watch (`src/agent_host/wait.rs`): N live hosts, each waited on
//! with `wait_dead_async` every round the way `hub/hosts.rs` waits on a host whose link closed,
//! for SECONDS. A child process holds the N live locks as hosts do; at the end it is killed and
//! every death must be seen. Prints one `DEATHWATCH {json}` line with this process's CPU% per
//! second (getrusage, median and p90) and its thread count per second (median and max).
//!
//! `cargo run --release -p acpmux --example host_death_watch_load -- DIR N SECONDS [ROUND_MS]`
//! scripts/measure/acpmux-host-death-watch-ab.sh builds it at two commits and compares them.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

fn live(dir: &Path, i: usize) -> PathBuf {
    dir.join(format!("s{i}.n.live"))
}

/// The holder child: locks every live file, says so, then sleeps until killed.
fn hold(dir: &Path, n: usize) -> ! {
    let files: Vec<std::fs::File> = (0..n)
        .map(|i| {
            let f = std::fs::File::create(live(dir, i)).expect("create live lock");
            f.lock().expect("lock live lock");
            f
        })
        .collect();
    println!("ready");
    loop {
        std::thread::sleep(Duration::from_secs(3600));
        let _ = &files;
    }
}

#[cfg(unix)]
fn cpu_s() -> f64 {
    // SAFETY: getrusage writes the struct it is given.
    let mut u: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut u) };
    let t = |v: libc::timeval| v.tv_sec as f64 + v.tv_usec as f64 / 1e6;
    t(u.ru_utime) + t(u.ru_stime)
}

/// getrusage is unix-only; this harness measures Linux and macOS hosts.
#[cfg(not(unix))]
fn cpu_s() -> f64 {
    unimplemented!("host_death_watch_load reads getrusage, which Windows lacks")
}

/// This process's thread count: /proc on Linux, the kernel's task info on macOS.
fn threads() -> usize {
    if let Ok(d) = std::fs::read_dir("/proc/self/task") {
        return d.count();
    }
    #[cfg(target_os = "macos")]
    {
        // SAFETY: proc_pidinfo writes at most `size` bytes into the struct it is given.
        let mut info: libc::proc_taskinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_taskinfo>() as libc::c_int;
        let got = unsafe {
            libc::proc_pidinfo(
                std::process::id() as libc::c_int,
                libc::PROC_PIDTASKINFO,
                0,
                (&raw mut info).cast(),
                size,
            )
        };
        if got == size {
            return info.pti_threadnum as usize;
        }
    }
    0
}

/// Every host waited on at once with `budget`; the count that came back dead.
async fn wait_all(dir: &Path, n: usize, budget: Duration) -> usize {
    let tasks: Vec<_> = (0..n)
        .map(|i| {
            tokio::spawn(acpmux::agent_host::wait_dead_async(
                dir.to_path_buf(),
                format!("s{i}"),
                "n".into(),
                budget,
            ))
        })
        .collect();
    let mut dead = 0;
    for t in tasks {
        dead += usize::from(t.await.unwrap_or(false));
    }
    dead
}

fn pct(v: &mut [f64], p: f64) -> f64 {
    v.sort_by(f64::total_cmp);
    if v.is_empty() { 0.0 } else { v[((v.len() - 1) as f64 * p).round() as usize] }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let usage = "usage: host_death_watch_load DIR N SECONDS [ROUND_MS] | hold DIR N";
    if args.first().map(String::as_str) == Some("hold") {
        hold(Path::new(args.get(1).expect(usage)), args.get(2).expect(usage).parse().expect(usage));
    }
    let dir = PathBuf::from(args.first().expect(usage));
    let n: usize = args.get(1).expect(usage).parse().expect(usage);
    let seconds: u64 = args.get(2).expect(usage).parse().expect(usage);
    let round_ms: u64 = args.get(3).map(|v| v.parse().expect(usage)).unwrap_or(1000);
    std::fs::create_dir_all(&dir).expect("dir");
    let mut holder = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["hold", dir.to_str().unwrap(), &n.to_string()])
        .stdout(std::process::Stdio::piped())
        .spawn()
        .expect("holder");
    let mut line = String::new();
    std::io::BufRead::read_line(
        &mut std::io::BufReader::new(holder.stdout.take().unwrap()),
        &mut line,
    )
    .unwrap();
    assert_eq!(line.trim(), "ready");

    let rt =
        tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build().unwrap();
    let threads_idle = threads();
    let result = rt.block_on(async {
        let sampler = tokio::spawn(async move {
            let (mut cpu, mut thr) = (Vec::new(), Vec::new());
            let mut last = (Instant::now(), cpu_s());
            let mut tick = tokio::time::interval(Duration::from_secs(1));
            tick.tick().await;
            for _ in 0..seconds {
                tick.tick().await;
                let now = (Instant::now(), cpu_s());
                cpu.push(100.0 * (now.1 - last.1) / now.0.duration_since(last.0).as_secs_f64());
                thr.push(threads() as f64);
                last = now;
            }
            (cpu, thr)
        });
        let end = Instant::now() + Duration::from_secs(seconds);
        let (mut rounds, mut false_deaths) = (0u64, 0usize);
        while Instant::now() < end {
            // A live host: its wait runs to its budget and says alive.
            false_deaths += wait_all(&dir, n, Duration::from_secs(2)).await;
            rounds += 1;
            tokio::time::sleep(Duration::from_millis(round_ms)).await;
        }
        let (cpu, thr) = sampler.await.unwrap();
        (cpu, thr, rounds, false_deaths)
    });
    let (mut cpu, mut thr, rounds, false_deaths) = result;
    let _ = holder.kill();
    let _ = holder.wait();
    let killed = Instant::now();
    let deaths_seen = rt.block_on(wait_all(&dir, n, Duration::from_secs(5)));
    let death_ms = killed.elapsed().as_millis();
    let json = serde_json::json!({
        "n": n, "seconds": seconds, "rounds": rounds, "threads_idle": threads_idle,
        "cpu_pct_median": (pct(&mut cpu, 0.5) * 10.0).round() / 10.0,
        "cpu_pct_p90": (pct(&mut cpu, 0.9) * 10.0).round() / 10.0,
        "threads_median": pct(&mut thr, 0.5), "threads_max": pct(&mut thr, 1.0),
        "false_deaths": false_deaths, "deaths_seen": deaths_seen, "deaths_ms": death_ms,
        "os": std::env::consts::OS,
    });
    println!("DEATHWATCH {json}");
}
