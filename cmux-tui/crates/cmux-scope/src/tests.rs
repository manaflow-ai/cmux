use super::*;
use std::sync::atomic::AtomicUsize;

/// A task that ends at the scope's cancellation, counting its ends.
fn polite(scope: &Scope, name: &'static str, ended: &Arc<AtomicUsize>) {
    let stop = scope.cancelled();
    let ended = ended.clone();
    scope.spawn_named(name, async move {
        stop.await;
        ended.fetch_add(1, Ordering::SeqCst);
    });
}

#[tokio::test(start_paused = true)]
async fn close_cancels_and_joins_every_task() {
    let scope = Scope::new("test");
    let ended = Arc::new(AtomicUsize::new(0));
    for _ in 0..5 {
        polite(&scope, "polite", &ended);
    }
    tokio::task::yield_now().await;
    assert_eq!(scope.len(), 5);
    let report = scope.close(Duration::from_secs(1)).await;
    assert!(report.joined(), "{report}");
    assert_eq!(ended.load(Ordering::SeqCst), 5);
    assert!(scope.is_empty());
}

#[tokio::test(start_paused = true)]
async fn a_task_that_ignores_the_cancellation_is_named_and_aborted_at_the_deadline() {
    let scope = Scope::new("test");
    let ended = Arc::new(AtomicUsize::new(0));
    polite(&scope, "polite", &ended);
    let stubborn = scope.spawn_named("stubborn", async {
        tokio::time::sleep(Duration::from_secs(3600)).await;
    });
    let unnamed = scope.spawn(std::future::pending::<()>());
    let started = tokio::time::Instant::now();
    let report = scope.close(Duration::from_secs(2)).await;
    assert_eq!(started.elapsed(), Duration::from_secs(2), "the close waited out its deadline");
    assert_eq!(report.still_running.len(), 2, "{report}");
    assert!(report.still_running.contains(&"stubborn".to_owned()), "{report}");
    assert!(
        report.still_running.iter().any(|name| name.starts_with(file!())),
        "an unnamed task is named by where it was spawned: {report}"
    );
    assert!(stubborn.await.unwrap_err().is_cancelled(), "the stubborn task was aborted");
    assert!(unnamed.await.unwrap_err().is_cancelled());
    assert_eq!(ended.load(Ordering::SeqCst), 1);
}

#[tokio::test(start_paused = true)]
async fn a_child_closes_alone_and_a_parent_close_takes_its_children() {
    let parent = Scope::new("parent");
    let child = parent.child("child");
    let grandchild = child.child("grandchild");
    let ended = Arc::new(AtomicUsize::new(0));
    polite(&parent, "p", &ended);
    polite(&child, "c", &ended);
    polite(&grandchild, "g", &ended);
    tokio::task::yield_now().await;

    // The grandchild's close ends its own task, no other.
    assert!(grandchild.close(Duration::from_secs(1)).await.joined());
    assert_eq!(ended.load(Ordering::SeqCst), 1);
    assert!(!child.is_cancelled());

    // A stubborn task in the child is the parent's to report too.
    child.spawn_named("child-stubborn", std::future::pending::<()>());
    let report = parent.close(Duration::from_secs(1)).await;
    assert_eq!(report.still_running, vec!["child-stubborn".to_owned()], "{report}");
    assert!(child.is_cancelled(), "a parent's close cancels its child");
    assert_eq!(ended.load(Ordering::SeqCst), 3);
    // The child was cancelled and its stubborn task aborted: its own close joins at once.
    assert!(child.close(Duration::from_millis(1)).await.joined());
}

#[tokio::test(start_paused = true)]
async fn a_task_spawned_after_close_starts_cancelled_and_is_aborted() {
    let scope = Scope::new("test");
    assert!(scope.close(Duration::from_secs(1)).await.joined());
    assert!(scope.is_cancelled());
    let stop = scope.cancelled();
    let late = scope.spawn(stop);
    let ended = tokio::time::timeout(Duration::from_secs(1), late).await.unwrap();
    assert!(ended.is_err_and(|e| e.is_cancelled()));
}

#[tokio::test(start_paused = true)]
async fn a_scope_dropped_without_close_cancels_its_tasks_and_panics_in_tests() {
    let ended = Arc::new(AtomicUsize::new(0));
    let scope = Scope::new("forgetful-owner");
    polite(&scope, "polite", &ended);
    tokio::task::yield_now().await;
    let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(scope)))
        .expect_err("a drop without close must panic under cfg(test)");
    let message = panic.downcast_ref::<String>().cloned().unwrap_or_default();
    assert!(message.contains("forgetful-owner") && message.contains("polite"), "{message}");
    // It still cancelled them.
    tokio::task::yield_now().await;
    assert_eq!(ended.load(Ordering::SeqCst), 1);
}

#[tokio::test(start_paused = true)]
async fn a_scope_dropped_with_nothing_running_is_quiet() {
    let scope = Scope::new("test");
    scope.spawn(async {}).await.unwrap();
    drop(scope);
    drop(Scope::new("never used"));
}

#[test]
fn a_report_reads_as_a_sentence() {
    let joined = CloseReport { owner: "hub", still_running: Vec::new() };
    assert_eq!(joined.to_string(), "hub: every task joined");
    let late = CloseReport { owner: "hub", still_running: vec!["idle-reaper".into()] };
    assert_eq!(
        late.to_string(),
        "hub: 1 task(s) ignored the cancellation and were aborted at the deadline: idle-reaper"
    );
}

#[tokio::test(start_paused = true)]
async fn work_spawned_until_cancelled_stops_at_the_cancellation_and_is_not_reported() {
    let scope = Scope::new("test");
    let retry = scope.spawn_until_cancelled("retry", async {
        tokio::time::sleep(Duration::from_secs(3600)).await;
        "retried"
    });
    let quick = scope.spawn_until_cancelled("quick", async { "done" });
    assert_eq!(quick.await.unwrap(), Some("done"));
    let report = scope.close(Duration::from_secs(1)).await;
    assert!(report.joined(), "{report}");
    assert_eq!(retry.await.unwrap(), None);
}

#[tokio::test(start_paused = true)]
async fn a_task_that_holds_the_last_handle_of_its_owner_drops_it_quietly() {
    struct Owner {
        scope: Scope,
    }
    let owner = Arc::new(Owner { scope: Scope::new("owner") });
    let held = owner.clone();
    let task = owner.scope.spawn(async move {
        tokio::task::yield_now().await;
        let _kept_until_the_end = &held;
    });
    drop(owner);
    // The owner, and its scope, drop as the task that held it ends: no panic (strict here).
    task.await.unwrap();
}

/// #41081 F3: a spawn whose abort handle was not in its row yet when a close passed its deadline
/// is aborted by the spawn itself, under the table's lock, not left running unaborted.
#[tokio::test(start_paused = true)]
async fn a_task_registered_after_the_deadline_is_aborted_by_its_spawn() {
    let scope = Scope::new("test");
    // A spawn caught between its row and its handle: the row is in, the handle is not.
    let id = NEXT_TASK.fetch_add(1, Ordering::Relaxed);
    scope.live.lock().tasks.insert(id, (TaskName::Named("registering"), None));
    let report = scope.close(Duration::from_millis(10)).await;
    assert_eq!(report.still_running, vec!["registering".to_string()]);
    // The spawn goes on and fills its handle in: the close is past its wait, so it is aborted.
    let task = tokio::spawn(std::future::pending::<()>());
    scope.live.fill_in(id, &task.abort_handle());
    let ended = task.await.expect_err("aborted");
    assert!(ended.is_cancelled(), "{ended}");
}

/// #41081 F3: a task spawned after the close returned is aborted, even one that never looks at
/// the cancellation.
#[tokio::test(start_paused = true)]
async fn a_task_spawned_after_close_is_aborted() {
    let scope = Scope::new("test");
    let report = scope.close(Duration::from_secs(1)).await;
    assert!(report.joined(), "{report}");
    let late = scope.spawn_named("late", std::future::pending::<()>());
    let ended = late.await.expect_err("aborted");
    assert!(ended.is_cancelled(), "{ended}");
    assert!(scope.live.lock().tasks.is_empty());
}

/// #41081 F3: a child scope's task spawned after its parent's close is aborted too.
#[tokio::test(start_paused = true)]
async fn a_child_task_spawned_after_the_parent_closed_is_aborted() {
    let parent = Scope::new("parent");
    let child = parent.child("child");
    let report = parent.close(Duration::from_secs(1)).await;
    assert!(report.joined(), "{report}");
    let late = child.spawn_named("late", std::future::pending::<()>());
    let ended = late.await.expect_err("aborted");
    assert!(ended.is_cancelled(), "{ended}");
    drop(child);
}

/// A task stuck inside one poll (a blocking call on a worker, the stall `polling.rs` names) is
/// read by name from another thread while it is stuck, and is gone once its poll returns.
#[test]
fn a_task_stuck_in_its_poll_is_named_from_another_thread() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("test-worker")
        .enable_all()
        .build()
        .expect("runtime");
    let scope = runtime.block_on(async { Scope::new("test") });
    let (inside, entered) = std::sync::mpsc::channel();
    let (release, held) = std::sync::mpsc::channel::<()>();
    let task = {
        // A scope spawns onto the runtime it is entered in.
        let _entered = runtime.enter();
        scope.spawn_named("holds-the-worker", async move {
            inside.send(()).expect("send");
            // Blocks the worker inside this one poll, as a blocking read on the runtime does.
            held.recv().expect("release");
        })
    };
    entered.recv().expect("entered");
    std::thread::sleep(Duration::from_millis(50));
    let stuck = polling::polling_now();
    let named = stuck.iter().find(|p| &*p.name == "holds-the-worker").expect("named");
    assert_eq!(named.thread, "test-worker");
    assert!(named.for_ >= Duration::from_millis(50), "{:?}", named.for_);
    release.send(()).expect("release");
    runtime.block_on(task).expect("joined");
    assert!(
        polling::polling_now().iter().all(|p| &*p.name != "holds-the-worker"),
        "a finished poll is not named"
    );
    let report = runtime.block_on(scope.close(Duration::from_secs(1)));
    assert!(report.joined(), "{report}");
}

/// A name inside a name wins while the inner future is polled; the outer one comes back after.
#[test]
fn an_inner_name_wins_while_it_is_polled() {
    let runtime = tokio::runtime::Builder::new_current_thread().build().expect("runtime");
    runtime.block_on(polling::named(Arc::from("outer"), async {
        polling::named(Arc::from("inner"), async {
            let now = polling::polling_now();
            assert!(now.iter().any(|p| &*p.name == "inner"), "{now:?}");
            assert!(now.iter().all(|p| &*p.name != "outer"), "{now:?}");
        })
        .await;
        let now = polling::polling_now();
        assert!(now.iter().any(|p| &*p.name == "outer"), "{now:?}");
    }));
    assert!(polling::polling_now().iter().all(|p| &*p.name != "outer"));
}

#[test]
fn an_unnamed_task_stuck_in_its_poll_reports_its_location() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("loc-worker")
        .enable_all()
        .build()
        .expect("runtime");
    let scope = runtime.block_on(async { Scope::new("test") });
    let (inside, entered) = std::sync::mpsc::channel();
    let (release, held) = std::sync::mpsc::channel::<()>();
    let task = {
        let _entered = runtime.enter();
        scope.spawn(async move {
            inside.send(()).expect("send");
            held.recv().expect("release");
        })
    };
    entered.recv().expect("entered");
    let stuck = polling::polling_now();
    assert!(
        stuck.iter().any(|p| p.thread == "loc-worker" && p.name.starts_with(file!())),
        "expected file:line location in polling_now: {stuck:?}"
    );
    release.send(()).expect("release");
    runtime.block_on(task).expect("joined");
    let report = runtime.block_on(scope.close(Duration::from_secs(1)));
    assert!(report.joined(), "{report}");
}

#[test]
fn a_panicking_poll_restores_the_outer_name_in_the_slot() {
    let runtime = tokio::runtime::Builder::new_current_thread().build().expect("runtime");
    runtime.block_on(polling::named(Arc::from("outer-safe"), async {
        let mut inner = std::pin::pin!(polling::named(Arc::from("panicking-inner"), async {
            panic!("boom");
        }));
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let waker = std::task::Waker::noop();
            let mut cx = std::task::Context::from_waker(waker);
            let _ = inner.as_mut().poll(&mut cx);
        }));
        assert!(res.is_err());
        let now = polling::polling_now();
        assert!(now.iter().any(|p| &*p.name == "outer-safe"), "{now:?}");
        assert!(now.iter().all(|p| &*p.name != "panicking-inner"), "{now:?}");
    }));
    assert!(polling::polling_now().iter().all(|p| &*p.name != "outer-safe"));
}

#[tokio::test(start_paused = true)]
async fn child_scope_multi_level_spawns_clean_up_every_ancestor_table() {
    let root = Scope::new("root");
    let child = root.child("child");
    let grand = child.child("grand");
    let mut handles = Vec::new();
    for i in 0..32 {
        let h = grand.spawn_named("leaf", async move {
            tokio::task::yield_now().await;
            i
        });
        handles.push(h);
    }
    for (i, h) in handles.into_iter().enumerate() {
        assert_eq!(h.await.expect("joined"), i);
    }
    assert!(root.live.lock().tasks.is_empty());
    assert!(child.live.lock().tasks.is_empty());
    assert!(grand.live.lock().tasks.is_empty());
    assert!(grand.close(Duration::from_secs(1)).await.joined());
    assert!(child.close(Duration::from_secs(1)).await.joined());
    assert!(root.close(Duration::from_secs(1)).await.joined());
}
