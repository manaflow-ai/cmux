//! What the theme does with files: the prompt theme file other programs read
//! (PromptThemeFile.swift `publish`) and the theme's fonts (ThemeFonts.swift `use`). The app
//! does the writing and the CoreText calls; these are the choices.

use serde::{Deserialize, Serialize};

/// What `PromptThemeFile.publish(_:enabled:)` does with the file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PublishAction {
    /// Leave it: another build owns the state, a test runs, or there is no file path.
    Skip,
    /// The switch is off: remove it.
    Remove,
    /// Write the theme to it, atomically.
    Write,
}

/// The facts `publish` reads.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PublishInputs {
    /// `BuildStatePaths.current.ownsState`.
    pub owns_state: bool,
    /// `XCTestConfigurationFilePath` is set.
    #[serde(default)]
    pub under_tests: bool,
    /// `PromptTheme.defaultURL != nil`.
    pub has_path: bool,
    /// The `enabled` argument.
    pub enabled: bool,
}

/// `PromptThemeFile.publish` (PromptThemeFile.swift 14-29).
pub fn publish(inputs: &PublishInputs) -> PublishAction {
    if inputs.owns_state || inputs.under_tests || !inputs.has_path {
        PublishAction::Skip
    } else if inputs.enabled {
        PublishAction::Write
    } else {
        PublishAction::Remove
    }
}

/// The font files `ThemeFonts.use(_:)` registers and unregisters, in its order.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FontChange {
    pub unregister: Vec<String>,
    pub register: Vec<String>,
    /// What is registered after (`registered = files`).
    pub registered: Vec<String>,
}

/// `ThemeFonts.use(_:)` (ThemeFonts.swift 18-33): nothing when `files` is what is registered;
/// else unregister the registered files `files` lacks, then register the new ones, each in its
/// list's order.
pub fn use_fonts(registered: &[String], files: &[String]) -> FontChange {
    if files == registered {
        return FontChange { registered: registered.to_vec(), ..FontChange::default() };
    }
    FontChange {
        unregister: registered.iter().filter(|f| !files.contains(f)).cloned().collect(),
        register: files.iter().filter(|f| !registered.contains(f)).cloned().collect(),
        registered: files.to_vec(),
    }
}
