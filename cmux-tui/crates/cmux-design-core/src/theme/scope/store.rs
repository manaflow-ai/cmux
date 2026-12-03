//! The theme store's state rules: CmuxNextDesign/ThemeStore.swift without the windows,
//! responders and snapshot publishing. Which input the chrome derives from, when a change
//! counts and when `generation` moves.

use crate::theme::colors::machine::MachineColorOverrides;
use crate::tokens::color::{Color, Rgb};
use cmux_theme_tokens::{ThemeAccent, ThemeInput, ThemeSelection, ThemeTokens};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::BTreeMap;

/// `ThemeInput` on the wire; a missing field takes Ghostty's default.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WireInput {
    pub background: Color,
    pub foreground: Color,
    pub palette: Vec<Color>,
    pub selection_background: Option<Color>,
    pub selection_foreground: Option<Color>,
    pub background_opacity: f64,
    pub background_blur: i32,
    pub cursor: Option<Color>,
    #[serde(serialize_with = "accent_out", deserialize_with = "accent_in")]
    pub accent: ThemeAccent,
    pub accent_color: Option<Color>,
    #[serde(serialize_with = "selection_out", deserialize_with = "selection_in")]
    pub selection: ThemeSelection,
}

fn accent_out<S: Serializer>(a: &ThemeAccent, s: S) -> Result<S::Ok, S::Error> {
    s.serialize_str(a.as_str())
}
fn accent_in<'de, D: Deserializer<'de>>(d: D) -> Result<ThemeAccent, D::Error> {
    let text = String::deserialize(d)?;
    ThemeAccent::parse(&text)
        .ok_or_else(|| serde::de::Error::custom(format!("unknown accent {text:?}")))
}
fn selection_out<S: Serializer>(v: &ThemeSelection, s: S) -> Result<S::Ok, S::Error> {
    s.serialize_str(v.as_str())
}
fn selection_in<'de, D: Deserializer<'de>>(d: D) -> Result<ThemeSelection, D::Error> {
    let text = String::deserialize(d)?;
    ThemeSelection::ALL
        .into_iter()
        .find(|v| v.as_str() == text)
        .ok_or_else(|| serde::de::Error::custom(format!("unknown selection {text:?}")))
}

impl Default for WireInput {
    fn default() -> Self {
        WireInput::from(&ThemeInput::GHOSTTY_DEFAULT)
    }
}

impl From<&ThemeInput> for WireInput {
    fn from(i: &ThemeInput) -> Self {
        WireInput {
            background: i.background.into(),
            foreground: i.foreground.into(),
            palette: i.palette.iter().map(|c| Color::from(*c)).collect(),
            selection_background: i.selection_background.map(Color::from),
            selection_foreground: i.selection_foreground.map(Color::from),
            background_opacity: i.background_opacity,
            background_blur: i.background_blur,
            cursor: i.cursor.map(Color::from),
            accent: i.accent,
            accent_color: i.accent_color.map(Color::from),
            selection: i.selection,
        }
    }
}

impl WireInput {
    /// The `ThemeInput`; palette slots past the given ones keep Ghostty's.
    pub fn input(&self) -> ThemeInput {
        let mut input = ThemeInput::GHOSTTY_DEFAULT;
        input.background = self.background.into();
        input.foreground = self.foreground.into();
        for (slot, c) in input.palette.iter_mut().zip(&self.palette) {
            *slot = (*c).into();
        }
        input.selection_background = self.selection_background.map(Rgb::from);
        input.selection_foreground = self.selection_foreground.map(Rgb::from);
        input.background_opacity = self.background_opacity;
        input.background_blur = self.background_blur;
        input.cursor = self.cursor.map(Rgb::from);
        input.accent = self.accent;
        input.accent_color = self.accent_color.map(Rgb::from);
        input.selection = self.selection;
        input
    }
}

/// The store's state (ThemeStore.swift:31-61). `tokens` is always `derive(input)`.
#[derive(Debug, Clone, PartialEq)]
pub struct ThemeStore {
    pub input: ThemeInput,
    pub config_input: ThemeInput,
    pub app_input: Option<ThemeInput>,
    pub generation: i64,
    pub accent: ThemeAccent,
    pub selection: ThemeSelection,
    pub accent_follows_art: bool,
    pub machine_colors: MachineColorOverrides,
}

impl Default for ThemeStore {
    /// `init(publishesGlobally:)` (ThemeStore.swift:83-88): Ghostty's defaults, a neutral accent
    /// and an accent selection.
    fn default() -> Self {
        ThemeStore {
            input: ThemeInput::GHOSTTY_DEFAULT,
            config_input: ThemeInput::GHOSTTY_DEFAULT,
            app_input: None,
            generation: 0,
            accent: ThemeAccent::Neutral,
            selection: ThemeSelection::Accent,
            accent_follows_art: false,
            machine_colors: MachineColorOverrides::default(),
        }
    }
}

impl ThemeStore {
    /// The chrome's tokens.
    pub fn tokens(&self) -> ThemeTokens {
        ThemeTokens::derive(&self.input)
    }

    fn stamped(&self, mut input: ThemeInput) -> ThemeInput {
        input.accent = self.accent;
        input.selection = self.selection;
        input
    }

    /// `apply(_:)` (ThemeStore.swift:99-115): the Ghostty config's input.
    pub fn apply(&mut self, input: ThemeInput) -> bool {
        let input = self.stamped(input);
        let previous_config = self.config_input;
        self.config_input = input;
        let changed = self.apply_chrome();
        if !changed && self.app_input.is_some() && self.config_input != previous_config {
            self.generation += 1;
        }
        changed
    }

    /// `applyChrome` (ThemeStore.swift:126-161): true when the tokens moved.
    fn apply_chrome(&mut self) -> bool {
        let input = self.stamped(self.app_input.unwrap_or(self.config_input));
        let previous = self.input;
        let before = ThemeTokens::derive(&previous);
        self.input = input;
        let derived = ThemeTokens::derive(&input);
        if derived == before {
            if input != previous {
                self.generation += 1;
            }
            return false;
        }
        self.generation += 1;
        true
    }

    /// `setAppTheme(from:)` (ThemeStore.swift:172-185).
    pub fn set_app_theme(&mut self, input: Option<ThemeInput>) -> bool {
        let input = input.map(|i| self.stamped(i));
        if input == self.app_input {
            return false;
        }
        self.app_input = input;
        self.generation += 1;
        self.apply_chrome();
        true
    }

    /// `applyBackground(opacity:blur:)` (ThemeStore.swift:188-198).
    pub fn apply_background(&mut self, opacity: f64, blur: i32) -> bool {
        self.config_input.background_opacity = opacity;
        self.config_input.background_blur = blur;
        if let Some(app) = &mut self.app_input {
            app.background_opacity = opacity;
            app.background_blur = blur;
        }
        self.apply_chrome()
    }

    /// `setAccent(_:)` (ThemeStore.swift:201-221).
    pub fn set_accent(&mut self, accent: ThemeAccent) -> bool {
        if accent == self.accent {
            return false;
        }
        self.accent = accent;
        if let Some(app) = &mut self.app_input {
            app.accent = accent;
        }
        self.config_input.accent = accent;
        self.apply_chrome();
        true
    }

    /// `setSelection(_:)` (ThemeStore.swift:224-241).
    pub fn set_selection(&mut self, selection: ThemeSelection) -> bool {
        if selection == self.selection {
            return false;
        }
        self.selection = selection;
        if let Some(app) = &mut self.app_input {
            app.selection = selection;
        }
        self.config_input.selection = selection;
        self.apply_chrome();
        true
    }

    /// `setAccentFollowsArt(_:)` (ThemeStore.swift:244-259).
    pub fn set_accent_follows_art(&mut self, follows: bool) -> bool {
        if follows == self.accent_follows_art {
            return false;
        }
        self.accent_follows_art = follows;
        self.generation += 1;
        true
    }

    /// `setMachineColors(_:)` (ThemeStore.swift:262-268).
    pub fn set_machine_colors(&mut self, colors: MachineColorOverrides) -> bool {
        if colors == self.machine_colors {
            return false;
        }
        self.machine_colors = colors;
        self.generation += 1;
        true
    }
}

/// The store on the wire.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WireStore {
    pub input: WireInput,
    pub config_input: WireInput,
    pub app_input: Option<WireInput>,
    pub generation: i64,
    #[serde(serialize_with = "accent_out", deserialize_with = "accent_in")]
    pub accent: ThemeAccent,
    #[serde(serialize_with = "selection_out", deserialize_with = "selection_in")]
    pub selection: ThemeSelection,
    pub accent_follows_art: bool,
    /// The machine colour settings (`MachineColorOverrides(entries)`).
    pub machine_colors: BTreeMap<String, String>,
}

impl WireStore {
    /// The store.
    pub fn store(&self) -> ThemeStore {
        ThemeStore {
            input: self.input.input(),
            config_input: self.config_input.input(),
            app_input: self.app_input.as_ref().map(WireInput::input),
            generation: self.generation,
            accent: self.accent,
            selection: self.selection,
            accent_follows_art: self.accent_follows_art,
            machine_colors: MachineColorOverrides::new(&self.machine_colors),
        }
    }

    /// Back to the wire, keeping `entries` for the machine colours.
    pub fn from_store(store: &ThemeStore, machine_colors: BTreeMap<String, String>) -> Self {
        WireStore {
            input: WireInput::from(&store.input),
            config_input: WireInput::from(&store.config_input),
            app_input: store.app_input.as_ref().map(WireInput::from),
            generation: store.generation,
            accent: store.accent,
            selection: store.selection,
            accent_follows_art: store.accent_follows_art,
            machine_colors,
        }
    }
}
