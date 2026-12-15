# Delayed stops after a daemon handoff

An app or CLI can decide to stop a daemon before another caller finishes replacing it. The home, socket and even a connection can outlive the process. A targeted `_acpmux/shutdown` now carries `expectedPid` from status. The receiver checks it before swapping or stopping. Requests without a target keep their existing behavior.

`cargo test -p acpmux --test durable_agents delayed_shutdown_cannot_stop_the_daemon_that_took_over` reproduced a successful stale stop on the base. With the check, the replacement refused that stop, answered status and accepted a stop addressed to its own PID. No extra round trip is needed.
