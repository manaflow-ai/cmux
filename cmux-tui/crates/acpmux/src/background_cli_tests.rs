use super::*;
use futures::FutureExt as _;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

#[test]
fn the_budget_is_one_below_16_cpus_and_never_more_than_two() {
    assert_eq!(budget_for(0), 1);
    assert_eq!(budget_for(2), 1);
    assert_eq!(budget_for(8), 1);
    assert_eq!(budget_for(15), 1);
    assert_eq!(budget_for(16), 2);
    assert_eq!(budget_for(128), 2);
    assert!((1..=2).contains(&budget()));
}

/// Many background starts from the three former pools at once: never more than the budget run
/// together, and every one of them completes.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn background_starts_never_exceed_the_budget_and_all_complete() {
    for budget in [1, 2] {
        let gate: &'static Gate = Box::leak(Box::new(Gate::new(budget)));
        let running = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let done = Arc::new(AtomicUsize::new(0));
        let jobs: Vec<_> = (0..24)
            .map(|_| {
                let (running, peak, done) = (running.clone(), peak.clone(), done.clone());
                tokio::spawn(async move {
                    let _slot = gate.slot(Asker::Background).await;
                    let now = running.fetch_add(1, Ordering::SeqCst) + 1;
                    peak.fetch_max(now, Ordering::SeqCst);
                    // The CLI's run: yields let the others try to get in meanwhile.
                    for _ in 0..8 {
                        tokio::task::yield_now().await;
                    }
                    running.fetch_sub(1, Ordering::SeqCst);
                    done.fetch_add(1, Ordering::SeqCst);
                })
            })
            .collect();
        for job in jobs {
            job.await.unwrap();
        }
        assert_eq!(done.load(Ordering::SeqCst), 24, "every queued start completes");
        assert!(peak.load(Ordering::SeqCst) <= budget, "budget {budget} exceeded");
        assert_eq!(gate.slots.available_permits(), budget, "every slot came back");
    }
}

/// A person's start overtakes background ones already queued: it takes no slot and is not
/// behind them.
#[tokio::test]
async fn a_persons_start_overtakes_queued_background_ones() {
    let gate = Gate::new(1);
    let held = gate.slot(Asker::Background).await;
    assert!(held.is_some());
    let mut queued = Box::pin(gate.slot(Asker::Background));
    assert!((&mut queued).now_or_never().is_none(), "the gate is full: the second queues");
    // The person's start resolves at once, the background one still queued.
    assert!(matches!(gate.slot(Asker::Person).now_or_never(), Some(None)));
    let mut queued_too = Box::pin(gate.slot(Asker::Background));
    assert!((&mut queued_too).now_or_never().is_none());
    // The slot passes on in order once the first run ends.
    drop(held);
    let second = queued.await;
    assert!(second.is_some());
    assert!((&mut queued_too).now_or_never().is_none(), "the third waits for the second");
    drop(second);
    assert!(queued_too.await.is_some());
}

/// A background run a person comes to wait on (a check holding the check lock) stops queueing
/// the moment the person arrives, and goes back to the gate once nobody waits.
#[tokio::test]
async fn a_queued_background_start_runs_once_a_person_waits_on_it() {
    let gate = Gate::new(1);
    let person = PersonWaits::default();
    let held = gate.slot(Asker::Background).await;
    let mut queued = Box::pin(gate.slot_unless(Asker::Background, &person));
    assert!((&mut queued).now_or_never().is_none());
    let waiting = person.wait();
    assert!(matches!(queued.now_or_never(), Some(None)), "promoted: runs with no slot");
    drop(waiting);
    // Nobody waits any more: the next background start queues again.
    assert!(gate.slot_unless(Asker::Background, &person).now_or_never().is_none());
    // A person's own start never queues.
    assert!(matches!(gate.slot_unless(Asker::Person, &person).now_or_never(), Some(None)));
    drop(held);
    assert!(gate.slot_unless(Asker::Background, &person).now_or_never().flatten().is_some());
}

/// A launch queued about 25 model probes on one slot; four hung to their 60 s bound, and
/// Antigravity's waited 7 minutes for its turn. A hung CLI now keeps its slot only for the
/// startup window: the next queued start begins then, not when the hung one ends.
#[cfg(unix)]
#[tokio::test]
async fn a_hung_cli_frees_its_slot_after_the_startup_window() {
    use std::time::{Duration, Instant};
    let gate: &'static Gate = Box::leak(Box::new(Gate::new(1)));
    let window = Duration::from_millis(400);
    let held = gate.slot(Asker::Background).await;
    let began = Instant::now();
    // A CLI that never answers (a harness hanging on the network).
    let mut hung_cli = tokio::process::Command::new("sleep");
    hung_cli.arg("30").kill_on_drop(true);
    let mut child = hung_cli.spawn().expect("sleep starts");
    let hung = tokio::spawn(async move {
        hold_for_startup(held, window, async move { child.wait().await }).await
    });
    let next = tokio::time::timeout(Duration::from_secs(10), gate.slot(Asker::Background))
        .await
        .expect("the next start waited on the hung CLI past the startup window");
    let waited = began.elapsed();
    assert!(next.is_some());
    assert!(waited >= window, "the slot was given back before the startup window: {waited:?}");
    assert!(!hung.is_finished(), "the hung CLI still runs, without the slot");
    // A run that ends inside the window gives its slot back at its end.
    let quick_began = Instant::now();
    let out = hold_for_startup(next, Duration::from_secs(30), async { 7 }).await;
    assert_eq!(out, 7);
    assert!(gate.slot(Asker::Background).now_or_never().flatten().is_some());
    assert!(quick_began.elapsed() < Duration::from_secs(5));
    // A person's run holds nothing.
    assert_eq!(hold_for_startup(None, window, async { 1 }).await, 1);
    hung.abort();
}

#[test]
fn the_background_mark_is_this_threads_and_ends_with_the_job() {
    assert!(!on_background_thread());
    on_this_thread(Asker::Background, || {
        assert!(on_background_thread());
        on_this_thread(Asker::Person, || assert!(!on_background_thread()));
        assert!(on_background_thread());
        std::thread::spawn(|| assert!(!on_background_thread())).join().unwrap();
    });
    assert!(!on_background_thread());
}

/// A background child starts at the agent tier's nice; a person's keeps the daemon's.
#[cfg(unix)]
#[test]
fn a_background_child_starts_at_the_agent_tiers_nice() {
    if !crate::qos::enabled() {
        return;
    }
    let nice_of = |background: bool| {
        let mut cmd = std::process::Command::new("sh");
        cmd.args(["-c", "nice"]);
        if background {
            lower_at_exec_std(&mut cmd);
        }
        let out = cmd.output().expect("sh runs");
        String::from_utf8_lossy(&out.stdout).trim().parse::<i32>().expect("nice prints a number")
    };
    // SAFETY: reads this process's nice.
    let ours = unsafe { libc::getpriority(libc::PRIO_PROCESS, 0) };
    assert_eq!(nice_of(false), ours);
    assert_eq!(nice_of(true), ours.max(crate::qos::AGENT_NICE));
}
