//! Consolidated unrun end-to-end integration test harness for `cmux-remote`.

#[cfg(unix)]
#[path = "../first_dial_e2e.rs"]
mod first_dial_e2e;
#[cfg(unix)]
#[path = "../machine_scale_stress_e2e.rs"]
mod machine_scale_stress_e2e;
#[cfg(unix)]
#[path = "../rc_faults.rs"]
mod rc_faults;
#[cfg(unix)]
#[path = "../redial_budget_e2e.rs"]
mod redial_budget_e2e;
#[path = "../relay_busy_backoff_e2e.rs"]
mod relay_busy_backoff_e2e;
#[path = "../relay_do_batch_e2e.rs"]
mod relay_do_batch_e2e;
#[path = "../relay_mint_down_e2e.rs"]
mod relay_mint_down_e2e;
#[path = "../relay_registration_renewal_e2e.rs"]
mod relay_registration_renewal_e2e;
#[cfg(unix)]
#[path = "../switch_duplicate_e2e.rs"]
mod switch_duplicate_e2e;
