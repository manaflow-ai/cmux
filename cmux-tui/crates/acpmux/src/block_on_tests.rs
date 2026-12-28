use super::{BlockOnErased as _, on_handle, run};

#[test]
fn runtime_block_on_erased_borrows_local_state_and_returns_value() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let mut seen = vec![10, 20];
    let sum = rt.block_on_erased(async {
        tokio::task::yield_now().await;
        seen.push(12);
        seen.iter().sum::<i32>()
    });
    assert_eq!(sum, 42);
    assert_eq!(seen, vec![10, 20, 12]);
}

#[test]
fn run_helper_and_handle_block_on_erased_work() {
    let rt =
        tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap();
    assert_eq!(run(&rt, async { 7 * 6 }), 42);
    let handle = rt.handle().clone();
    let joined = std::thread::spawn(move || {
        let local = String::from("ok");
        let len = handle.block_on_erased(async {
            tokio::task::yield_now().await;
            local.len()
        });
        let twice = on_handle(&handle, async { len * 2 });
        (local, twice)
    })
    .join()
    .unwrap();
    assert_eq!(joined, ("ok".to_string(), 4));
}

#[test]
#[should_panic(expected = "boom from future")]
fn runtime_block_on_erased_propagates_panic() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    rt.block_on_erased(async {
        panic!("boom from future");
    });
}
