//! Consolidated CLI integration tests (suite B): cloud, app, env, vm, customize, community, start_stages, local_repo, dev_reaper.

mod cli_suite_b {
    #[cfg(unix)]
    mod app_chat_perf;
    #[cfg(unix)]
    mod app_launch_times;
    #[cfg(unix)]
    mod app_live;
    #[cfg(unix)]
    mod app_nightly;
    #[cfg(unix)]
    mod app_web_cas;
    #[cfg(unix)]
    mod app_web_pieces;
    #[cfg(unix)]
    mod chat_start_local_repo;
    #[cfg(unix)]
    mod cloud_hands;
    #[cfg(unix)]
    mod community;
    #[cfg(unix)]
    mod dev_reaper;
    #[cfg(unix)]
    mod env_command;
    #[cfg(unix)]
    mod env_command_revision;
    #[cfg(unix)]
    mod start_stages;
    #[cfg(unix)]
    mod vm_ready;
    #[cfg(unix)]
    mod vm_short;
}
