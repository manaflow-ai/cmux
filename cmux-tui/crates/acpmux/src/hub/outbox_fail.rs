//! Failing the deliveries a refused start leaves waiting ([`Outbox::fail_unsettled_to`]).

use super::*;

impl Outbox {
    /// Fails every delivery not settled yet whose target `named` matches, with `error`, and
    /// answers their ids: a start of the session they wait for was refused, so none of them can
    /// arrive (`mesh_control_send::starting`). Each one goes into failed once and bounces once
    /// (`hub/dead_letters.rs`); one a later attempt fails again is settled and left alone.
    pub fn fail_unsettled_to(&self, named: impl Fn(&str) -> bool, error: &str) -> Vec<String> {
        let ids: Vec<String> = self
            .book()
            .deliveries
            .values()
            .filter(|d| {
                !d.settled() && !d.projection_only() && !d.is_team_receipt() && named(&d.target)
            })
            .map(|d| d.id.clone())
            .collect();
        for id in &ids {
            self.update(id, |d| {
                if d.settled() {
                    return;
                }
                d.state = State::Failed;
                let last = d.error.take().map(|e| format!("; last error: {e}")).unwrap_or_default();
                d.error = Some(format!("{error}{last}"));
                crate::attach::strip(&mut d.request);
            });
        }
        ids
    }
}
