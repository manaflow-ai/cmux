//! The design system's rules (RFD why-swift, "Design system" row): what the macOS app's
//! CmuxNextDesign and CmuxNextDesignTokens decided in Swift, moved here so Linux and Windows
//! shells get the same answers. The app keeps the drawing (AppKit views, panels, layers).
//!
//! One module per sub-area. Each answers JSON ops named `AREA.NAME` through [`ops::call`],
//! The C ABI (`cmux_design_call`, ffi.rs and its cbindgen header) was dropped until Swift calls it
//! (the port's step B; `git log -- cmux-tui/crates/cmux-design-core/src/ffi.rs` has it).

pub mod dialog;
pub mod hover;
pub mod launch;
pub mod menu;
pub mod motion;
pub mod ops;
pub mod overlay;
pub mod toast;
pub mod tokens;
pub mod wallpaper;
pub mod window;
