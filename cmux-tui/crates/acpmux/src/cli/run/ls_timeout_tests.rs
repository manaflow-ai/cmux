//! `ls`'s bounds: a stalled step, the total budget, and a read answered request by request.

use super::*;

#[tokio::test(start_paused = true)]
async fn a_stalled_step_names_machine_route_and_step() {
    let budget = ListBudget {
        deadline: tokio::time::Instant::now() + LS_STEP_DEADLINE,
        machine: "joined-vm".to_owned(),
        route: "hub/carrier",
    };
    let pending = tokio::spawn(async move {
        bounded_step(&budget, "handshake", std::future::pending::<()>()).await
    });
    tokio::task::yield_now().await;
    tokio::time::advance(LS_STEP_DEADLINE).await;
    let error = pending.await.unwrap().unwrap_err().to_string();
    assert!(error.contains("joined-vm"));
    assert!(error.contains("hub/carrier"));
    assert!(error.contains("handshake step stalled"));
}

#[tokio::test(start_paused = true)]
async fn a_stalled_listing_names_the_total_read_bound() {
    let budget = ListBudget {
        deadline: tokio::time::Instant::now() + LS_TOTAL_DEADLINE,
        machine: "joined-vm".to_owned(),
        route: "hub/carrier",
    };
    let pending =
        tokio::spawn(
            async move { bounded_total(&budget, "read", std::future::pending::<()>()).await },
        );
    tokio::task::yield_now().await;
    tokio::time::advance(LS_TOTAL_DEADLINE).await;
    let error = pending.await.unwrap().unwrap_err().to_string();
    assert!(error.contains("joined-vm"));
    assert!(error.contains("hub/carrier"));
    assert!(error.contains("read step stalled after 15s"));
}

/// A read whose every request is answered within the step's bound runs past that bound: it
/// ends with the read. One that stops being answered ends a step's bound later.
#[tokio::test(start_paused = true)]
async fn a_read_that_is_answered_request_by_request_outlasts_one_steps_bound() {
    let budget = ListBudget {
        deadline: tokio::time::Instant::now() + LS_TOTAL_DEADLINE,
        machine: "local".to_owned(),
        route: LOCAL_ROUTE,
    };
    let answered = std::sync::atomic::AtomicU64::new(0);
    // Sixteen requests of 600 ms: 9.6 s, more than two step bounds.
    let read = async {
        for _ in 0..16 {
            tokio::time::sleep(Duration::from_millis(600)).await;
            answered.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        16
    };
    let from = tokio::time::Instant::now();
    assert_eq!(bounded_answering(&budget, "read", &answered, read).await.unwrap(), 16);
    assert!(from.elapsed() > LS_STEP_DEADLINE * 2);

    // Two requests answered, then none: stalled a step's bound after the last.
    let budget = ListBudget {
        deadline: tokio::time::Instant::now() + LS_TOTAL_DEADLINE,
        machine: "local".to_owned(),
        route: LOCAL_ROUTE,
    };
    let stuck = async {
        for _ in 0..2 {
            tokio::time::sleep(Duration::from_millis(600)).await;
            answered.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        std::future::pending::<()>().await
    };
    let from = tokio::time::Instant::now();
    let error = bounded_answering(&budget, "read", &answered, stuck).await.unwrap_err();
    assert!(error.to_string().contains("read step stalled after 4s"), "{error}");
    assert!(from.elapsed() <= LS_STEP_DEADLINE * 2, "it ends within two step bounds");
}

/// A send relay listing that never answers ends at the far budget, well before the total,
/// so `ls` prints this machine's rows (#50974's case: gcp-codex-swarm-02/03, 2026-11-22).
#[cfg(unix)]
#[tokio::test]
async fn a_relay_listing_that_never_answers_gives_up_before_the_total() {
    let budget = ListBudget {
        deadline: tokio::time::Instant::now() + crate::cli::ls_far::FAR_BUDGET * 2,
        machine: "local".to_owned(),
        route: "local daemon",
    };
    let dir = tempfile::tempdir().unwrap();
    let far = crate::cli::ls_far::start_with(
        Some(crate::cli::ls_far::tests::stalled_relay()),
        dir.path().join(crate::cli::ls_far::CACHE_FILE),
        None,
        crate::cli::ls_far::FAR_BUDGET,
    );
    let read = bounded_total(&budget, "read", far.finish()).await;
    let relay = read.expect("the relay listing outlived the listing's total").relay.unwrap();
    assert!(relay.rows.is_empty() && relay.missed.is_some(), "a warning, not rows");
}

/// A stalled local read is a `timeout` to retry, naming the step and the budget, never
/// `daemon_unreachable` (the daemon answered the connect).
#[tokio::test(start_paused = true)]
async fn a_stalled_local_read_is_a_retryable_timeout() {
    let budget = ListBudget::new(None);
    let pending =
        tokio::spawn(
            async move { bounded_total(&budget, "read", std::future::pending::<()>()).await },
        );
    tokio::task::yield_now().await;
    tokio::time::advance(LS_TOTAL_DEADLINE).await;
    let error = pending.await.unwrap().unwrap_err();
    let app = errors::classify(&error);
    assert_eq!(app.detail, "timeout", "{app:?}");
    assert!(app.retryable);
    assert!(app.message.contains("\"local\" via local daemon: read step stalled after 15s"));
    assert!(app.message.contains("ls budget 15s"), "{}", app.message);
    assert!(app.message.contains("daemon status"), "{}", app.message);
    // The same words from anywhere else are a timeout too.
    let plain = anyhow::anyhow!("acpmux ls via local daemon: read step stalled after 4s");
    assert_eq!(errors::classify(&plain).detail, "timeout");
}
