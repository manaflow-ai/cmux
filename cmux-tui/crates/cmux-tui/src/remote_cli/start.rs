//! How a connecting command starts, and what it says when it ends there.

use super::*;

/// The far machine's daemon is at no relay: it is off, or it sleeps.
const NOT_SERVING: &str = "carrier.not_serving";

impl ConnectFlags {
    /// For a command that goes on by itself once it runs (a forwarded port, a proxy, a tunnel, a
    /// command that may run elsewhere): it starts a machine cmux paused only where a person sits.
    pub(crate) fn unless_at_a_terminal(mut self) -> Self {
        self.by_itself = !cmux_remote::provider::at_a_terminal();
        self
    }
}

pub(super) fn start_connected(flags: ConnectFlags) -> anyhow::Result<ConnectedRuntime> {
    let json = flags.json;
    let machine = flags.via_machine.clone();
    // The command that would have started it, where this one did not by itself.
    let starts = (flags.by_itself && !flags.exit_with_parent).then(|| {
        let mut words = vec!["cmux remote exec"];
        words.extend(flags.route.as_deref());
        words.extend(machine.as_deref().map(|_| "--via-machine"));
        words.extend(machine.as_deref());
        words.push("-- true");
        words.join(" ")
    });
    let asleep = |said: String| match &starts {
        Some(command) => format!("{said}; {}", catalog().remote_client.not_started(command)),
        None => said,
    };
    start_connected_inner(flags).map_err(|error| {
        let Some(refusal) = crate::remote_runtime::startup_refusal(&error) else {
            // A machine reached through another one that never answered may only sleep.
            return if machine.is_some() { anyhow!(asleep(format!("{error:#}"))) } else { error };
        };
        let mut said = catalog().remote_client.machine_refused(&refusal.reason, &refusal.message);
        if refusal.reason == NOT_SERVING {
            said = asleep(said);
        }
        if json {
            println!(
                "{}",
                serde_json::json!({
                    "event": "refused",
                    "reason": refusal.reason,
                    "error": said,
                    "machine": machine,
                })
            );
            let _ = io::stdout().flush();
        }
        anyhow!(said)
    })
}
