//! Extensions (`cmux ext`), customization (`cmux customize`), community packs
//! (`cmux community`), themes (`cmux theme`), wallpapers (`cmux wallpaper`),
//! packs (`cmux pack`), and agent configuration (`cmux agent-config`) CLIs
//! extracted from `cmux-tui` so they compile in parallel ahead of the monolith
//! with zero `ghostty-vt` / Zig dependency.

pub mod agent_config;
pub mod community;
pub mod customize;
pub mod ext;
pub mod host;
pub mod pack;
pub mod theme_file;
pub mod theme_scheme;
pub mod wallpaper;

#[cfg(test)]
pub(crate) mod test_exec;

pub use host::{GlobalArgs, HostHooks, OutputMode, install_host};
