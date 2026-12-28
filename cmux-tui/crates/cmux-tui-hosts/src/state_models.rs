//! Pure daemon state data models, catalog parsers, and privacy scrubbers
//! extracted from `cmux-tui-core::state`.

pub mod agent_message_schema;
pub mod browser_devices;
#[cfg(test)]
mod browser_devices_data_tests;
pub mod closed_history_privacy;
#[cfg(test)]
mod closed_history_privacy_tests;
pub mod palette_usage;
pub mod project_sources;
pub mod projects;
pub mod projects_store;
