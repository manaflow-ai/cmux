# Delayed stops after a daemon handoff

An app or CLI can decide to stop a daemon before another caller finishes replacing it. The home, socket and even a connection can outlive the process. A targeted `_acpmux/shutdown` now carries `expectedPid` from status. The receiver checks it before swapping or stopping. Requests without a target keep their existing behavior.

Run `cargo test -p acpmux --test durable_agents delayed_shutdown_cannot_stop_the_daemon_that_took_over` from `cmux-tui`. The test reads the old PID on an initialized connection, keeps that connection open across takeover and sends the delayed stop as its first request to the replacement. The next status on that connection must identify the new child. A separate connection exercises `swapIfReplaced` with the old PID and malformed targets, then stops the replacement using its own PID.
