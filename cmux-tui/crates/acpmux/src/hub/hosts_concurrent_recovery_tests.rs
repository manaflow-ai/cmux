//! Changes that race the adoption snapshot remain visible after installation.

use super::*;

/// The recovery's fold of the log runs with the chat's permissions lock free, and a withdrawal
/// that lands during it is applied when its request is admitted, as when it waited for the lock.
#[tokio::test]
async fn a_withdrawal_during_the_recovery_fold_is_not_lost() {
    let log = asking_log();
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let (h, s) = (hub.clone(), session.clone());
    crate::hub::hosts::journal::AFTER_RECOVERY_FOLD.with(|hook| {
        hook.set(Some(Box::new(move || {
            assert!(s.permissions.try_lock().is_ok(), "the fold held the permissions lock");
            h.withdraw_permission(&s, Some("inc"), &json!(7));
        })))
    });
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    assert_eq!(work.requests.len(), 1);
    let key = crate::hub::permission_groups::AgentRequestKey::new(Some("inc"), &json!(7));
    {
        let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        assert!(state.active_requests.contains(&key), "the recovered request was not admitted");
        assert!(
            state.cancelled_requests.contains(&key),
            "the withdrawal during the fold vanished before recovery admitted its request"
        );
        assert_eq!(state.recovering, 0);
        assert!(state.unseen_withdrawn.is_empty() && state.unseen_finished.is_empty());
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

/// A cancel of every pending ask during the fold leaves none of its requests active, as when it
/// waited for the lock and cleared them after they were admitted.
#[tokio::test]
async fn a_cancel_during_the_recovery_fold_leaves_no_request_active() {
    let log = asking_log();
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let (h, s) = (hub.clone(), session.clone());
    crate::hub::hosts::journal::AFTER_RECOVERY_FOLD
        .with(|hook| hook.set(Some(Box::new(move || h.cancel_pending_permissions(&s)))));
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    assert_eq!(work.requests.len(), 1);
    {
        let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        assert!(state.active_requests.is_empty(), "a request cleared during the fold came back");
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn a_command_finishing_during_recovery_leaves_only_current_work_open() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
    log.turn(1, 0);
    for id in ["ended", "still-running"] {
        log.update(json!({"sessionUpdate":"tool_call","toolCallId":id,"status":"in_progress"}));
    }
    let (hub, root) = hub_with_meta(1, &log, json!({"agentSessionId":"own"})).await;
    let session = hub.resolve("chat0").unwrap();
    let _restoring = ToolGap::begin(&session);
    let s = session.clone();
    let through = log.host_seq;
    crate::hub::hosts::journal::AFTER_RECOVERY_FOLD.with(|hook|hook.set(Some(Box::new(move||{
        for (i,(owner,id,status)) in [("own","ended","completed"),("sub","still-running","completed"),("own","started","in_progress")].into_iter().enumerate(){
            let p=json!({"sessionId":owner,"update":{"sessionUpdate":"tool_call_update","toolCallId":id,"status":status}});
            ToolGap::observe(&s,&p,through+1+i as u64);
        }
    }))));
    let mut work = hub.recovery_work(&session, "inc", through);
    assert!(work.open_tools.contains("ended"));
    session.restoring_tools.lock().unwrap().take().unwrap().apply(&mut work);
    assert_eq!(
        work.open_tools,
        ["still-running".to_owned(), "started".to_owned()].into_iter().collect()
    );
    for id in ["started", "still-running"] {
        work.doing.note(
            &json!({"sessionUpdate":"tool_call_update","toolCallId":id,"status":"completed"}),
            1000,
        );
    }
    assert!(!work.doing.tool_in_flight());
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
}
