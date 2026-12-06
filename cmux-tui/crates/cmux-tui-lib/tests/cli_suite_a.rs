//! Consolidated CLI integration tests (suite A): command, terminal_talk, agent_start, ext, agents.

mod cli_suite_a {
    mod command_git;
    mod command_state;
    #[cfg(unix)]
    mod agent_start;
    #[cfg(unix)]
    mod agents_chat;
    #[cfg(unix)]
    mod agents_turn;
    #[cfg(unix)]
    mod ext_design;
    #[cfg(unix)]
    mod ext_publish;
    #[cfg(unix)]
    mod ext_remix;
    #[cfg(unix)]
    mod ext_tests;
    #[cfg(unix)]
    mod terminal_talk;
}
