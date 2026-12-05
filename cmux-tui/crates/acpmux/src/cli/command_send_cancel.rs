//! Outbox cancellation and age-based expiration flags for `acpmux send`.

use clap::Args;

#[derive(Args, Debug, Clone, Default)]
pub struct SendCancelArgs {
    /// Cancel one unsettled outbox delivery by its ID, failing and bouncing it so it stops
    /// retrying without restarting the daemon.
    #[arg(long, value_name = "ID", conflicts_with_all = ["session", "no_wait", "wait", "status", "expire_older_than"])]
    pub cancel: Option<String>,
    /// Expire every unsettled outbox delivery at least DURATION old (e.g. 30m, 1h), failing
    /// and bouncing each one so stuck messages are cleared without restarting the daemon.
    #[arg(long, value_name = "DURATION", value_parser = crate::prompt_class::parse_within, conflicts_with_all = ["session", "no_wait", "wait", "status", "cancel"])]
    pub expire_older_than: Option<u64>,
}
