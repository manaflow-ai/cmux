//! Revalidation of install authorization for live Cloud carrier connections.

use std::collections::BTreeMap;
use std::time::Duration;

use cmux_link::carrier_grant::MAX_INSTALL_AUTHORIZATIONS;

use crate::daemon::RemoteDaemon;

/// Recheck each distinct Cloud install authorization while it has live sessions.
pub async fn watch(daemon: &RemoteDaemon, refresh: impl AsyncFn(Vec<String>) -> Option<Vec<bool>>) {
    const AUTHORIZATION_LEASE: Duration = Duration::from_secs(60);

    let mut renew_by = BTreeMap::<String, tokio::time::Instant>::new();
    let mut interval = tokio::time::interval(Duration::from_secs(15));
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        interval.tick().await;
        let mut by_handle = BTreeMap::<String, Vec<_>>::new();
        for connection in daemon.connections().await {
            let Some(handle) = connection.service_authority().install_authorization() else {
                continue;
            };
            by_handle.entry(handle.to_owned()).or_default().push(connection);
        }
        renew_by.retain(|handle, _| by_handle.contains_key(handle));
        let entries = by_handle.into_iter().collect::<Vec<_>>();
        for batch in entries.chunks(MAX_INSTALL_AUTHORIZATIONS) {
            let handles = batch.iter().map(|(handle, _)| handle.clone()).collect();
            let started = tokio::time::Instant::now();
            let active = refresh(handles).await;
            let checked = tokio::time::Instant::now();
            for (index, (handle, connections)) in batch.iter().enumerate() {
                let deadline =
                    renew_by.entry(handle.clone()).or_insert(started + AUTHORIZATION_LEASE);
                let answer = active.as_ref().and_then(|statuses| statuses.get(index)).copied();
                if answer == Some(true) {
                    *deadline = checked + AUTHORIZATION_LEASE;
                }
                if answer == Some(false) || checked >= *deadline {
                    for connection in connections {
                        let connection = connection.clone();
                        tokio::spawn(async move {
                            let _ = connection.close().await;
                        });
                    }
                }
            }
        }
    }
}
