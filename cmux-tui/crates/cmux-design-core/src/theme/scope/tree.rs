//! The theme scope tree's rules: CmuxNextDesign/ThemeScope.swift without the AppKit views,
//! repaint batching and observation. A tree is a flat list of scopes that name their parent
//! and the scope they show by index; the app keeps the objects and asks these questions.

use super::cascade::MAXIMUM_WORKSPACE_TINT;
use crate::ops::OpError;
use serde::{Deserialize, Serialize};

/// Where a scope sits (Swift `ThemeLevel`, CmuxNextDesignTokens/ThemeLayers.swift:4-15).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ThemeLevel {
    Config,
    Room,
    Workspace,
    Terminal,
}

impl ThemeLevel {
    /// The level a new scope takes: `ThemeScope.init(level:parent:)` makes a `config` level a
    /// room (ThemeScope.swift:257).
    pub fn for_new_scope(level: ThemeLevel) -> ThemeLevel {
        if level == ThemeLevel::Config { ThemeLevel::Room } else { level }
    }
}

/// How a scope pins its background (Swift `BackdropPin`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum BackdropPin {
    /// Follow the parent.
    Inherit,
    /// Pin no background.
    None,
    /// Pin this selection id.
    Selection { id: String },
}

/// The fields `pinBackdrop` writes (ThemeScope.swift:108-126).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PinState {
    pub selected: Option<String>,
    pub pins_no_backdrop: bool,
    pub is_pinned: bool,
}

impl PinState {
    /// `pinBackdrop(_:)`: `inherit` clears, `none` pins nothing, a selection pins it.
    pub fn pin(pin: &BackdropPin) -> PinState {
        let (selected, none) = match pin {
            BackdropPin::Inherit => (None, false),
            BackdropPin::None => (None, true),
            BackdropPin::Selection { id } => (Some(id.clone()), false),
        };
        let is_pinned = selected.is_some();
        PinState { selected, pins_no_backdrop: none, is_pinned }
    }
}

/// A tint a scope keeps (`pinBackdropTint`, `setWindowBackdropTint`, ThemeScope.swift:131,141):
/// a non-finite tint follows the work's, else it clamps to 0...`maximumWorkspaceTint`.
pub fn clamp_tint(tint: Option<f64>) -> Option<f64> {
    tint.and_then(|t| t.is_finite().then(|| t.clamp(0.0, MAXIMUM_WORKSPACE_TINT)))
}

/// One scope's own state.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScopeNode {
    pub level: ThemeLevel,
    /// The parent's index; none for the app's config scope.
    #[serde(default)]
    pub parent: Option<usize>,
    /// The scope this one shows (`show(_:)`), by index.
    #[serde(default)]
    pub shown: Option<usize>,
    /// `setBackdropsHidden`.
    #[serde(default)]
    pub backdrops_hidden: bool,
    /// `selectedBackdropSelection`.
    #[serde(default)]
    pub selected: Option<String>,
    #[serde(default)]
    pub pins_no_backdrop: bool,
    #[serde(default)]
    pub is_pinned: bool,
    #[serde(default)]
    pub pinned_tint: Option<f64>,
    #[serde(default)]
    pub window_tint: Option<f64>,
    /// Whether the scope has its own theme (`spec != nil`).
    #[serde(default)]
    pub has_spec: bool,
    /// Whether it carries an override input (`overrideInput != nil`).
    #[serde(default)]
    pub has_override_input: bool,
    /// Whether its emphasis is `.full`.
    #[serde(default = "yes")]
    pub full_emphasis: bool,
}

fn yes() -> bool {
    true
}

/// Where a scope's colors come from (`inheritedInput`, ThemeScope.swift:423-428).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum InputSource {
    /// The store's chrome input (`store.input`).
    Store,
    /// The Ghostty config's input (`store.configInput`): a terminal with no theme of its own.
    ConfigInput,
    /// The override input of the scope at `scope`.
    Override { scope: usize },
}

/// Where a scope's theme accent comes from (`themeAccentColor`, ThemeScope.swift:165-170).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum AccentSource {
    /// `store.input.accentColor`.
    Store,
    /// The override input of the scope at `scope`.
    Override { scope: usize },
}

/// What a scope resolves to.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScopeResolved {
    pub backdrop_selection: Option<String>,
    pub backdrop_tint_opacity: Option<f64>,
    pub source: ThemeLevel,
    pub effective_spec_scope: Option<usize>,
    pub full_strength: usize,
    pub input_source: InputSource,
    pub theme_accent_source: AccentSource,
}

/// One link a scope chain follows: to the parent or to the shown scope.
type Step = fn(&ScopeNode) -> Option<usize>;

/// What `node` answers for an index past the end: a root config scope with nothing set.
static OUT_OF_RANGE: ScopeNode = ScopeNode {
    level: ThemeLevel::Config,
    parent: None,
    shown: None,
    backdrops_hidden: false,
    selected: None,
    pins_no_backdrop: false,
    is_pinned: false,
    pinned_tint: None,
    window_tint: None,
    has_spec: false,
    has_override_input: false,
    full_emphasis: true,
};

/// A scope tree.
pub struct ScopeTree<'a> {
    nodes: &'a [ScopeNode],
}

impl<'a> ScopeTree<'a> {
    /// Checks that every index is in range and that no parent chain or shown chain loops.
    pub fn new(nodes: &'a [ScopeNode]) -> Result<Self, OpError> {
        let bad = |what: &str, i: usize| OpError::Invalid(format!("scope {i}: {what}"));
        for (i, node) in nodes.iter().enumerate() {
            if node.parent.is_some_and(|p| p >= nodes.len())
                || node.shown.is_some_and(|s| s >= nodes.len())
            {
                return Err(bad("index out of range", i));
            }
            let steps: [(&str, Step); 2] = [("parent", |n| n.parent), ("shown", |n| n.shown)];
            for (step, next) in steps {
                let mut at = next(node);
                let mut hops = 0;
                while let Some(j) = at {
                    hops += 1;
                    if hops > nodes.len() {
                        return Err(bad(&format!("{step} chain loops"), i));
                    }
                    at = nodes.get(j).and_then(next);
                }
            }
        }
        Ok(ScopeTree { nodes })
    }

    /// Scope `i`. Every parent and shown link is in range (checked in `new`), and the op checks
    /// the asked scope; an index past the end reads as an empty root scope rather than panicking.
    fn node(&self, i: usize) -> &ScopeNode {
        self.nodes.get(i).unwrap_or(&OUT_OF_RANGE)
    }

    /// `hidesBackdrops` (ThemeScope.swift:55).
    pub fn hides_backdrops(&self, i: usize) -> bool {
        let n = self.node(i);
        n.backdrops_hidden || n.parent.is_some_and(|p| self.hides_backdrops(p))
    }

    fn pins_backdrop(&self, i: usize) -> bool {
        let n = self.node(i);
        n.pins_no_backdrop || n.is_pinned
    }

    /// `backdropSelection` (ThemeScope.swift:37-41).
    pub fn backdrop_selection(&self, i: usize) -> Option<String> {
        if self.hides_backdrops(i) {
            return None;
        }
        let n = self.node(i);
        if let Some(shown) = n.shown.filter(|s| self.pins_backdrop(*s)) {
            return self.backdrop_selection(shown);
        }
        if n.pins_no_backdrop {
            return None;
        }
        n.selected.clone().or_else(|| n.parent.and_then(|p| self.backdrop_selection(p)))
    }

    fn inherited_window_tint(&self, i: usize) -> Option<f64> {
        let n = self.node(i);
        n.window_tint.or_else(|| n.parent.and_then(|p| self.inherited_window_tint(p)))
    }

    /// `backdropTintOpacity` (ThemeScope.swift:46).
    pub fn backdrop_tint_opacity(&self, i: usize) -> Option<f64> {
        let n = self.node(i);
        n.shown
            .and_then(|s| self.node(s).pinned_tint)
            .or(n.pinned_tint)
            .or_else(|| self.inherited_window_tint(i))
    }

    /// The scope whose spec is the effective one (`effectiveSpec`, ThemeScope.swift:272).
    pub fn effective_spec_scope(&self, i: usize) -> Option<usize> {
        let n = self.node(i);
        if n.has_spec { Some(i) } else { n.parent.and_then(|p| self.effective_spec_scope(p)) }
    }

    /// `source` (ThemeScope.swift:275-278).
    pub fn source(&self, i: usize) -> ThemeLevel {
        let n = self.node(i);
        if n.has_spec {
            return n.level;
        }
        n.parent.map_or(ThemeLevel::Config, |p| self.source(p))
    }

    /// `fullStrength` (ThemeScope.swift:303-307).
    pub fn full_strength(&self, i: usize) -> usize {
        let mut at = i;
        while !self.node(at).full_emphasis {
            match self.node(at).parent {
                Some(p) => at = p,
                None => break,
            }
        }
        at
    }

    /// `inheritedInput` (ThemeScope.swift:423-428).
    pub fn input_source(&self, i: usize) -> InputSource {
        let n = self.node(i);
        if n.level == ThemeLevel::Config {
            return InputSource::Store;
        }
        if n.has_override_input {
            return InputSource::Override { scope: i };
        }
        if n.level == ThemeLevel::Terminal && self.effective_spec_scope(i).is_none() {
            return InputSource::ConfigInput;
        }
        n.parent.map_or(InputSource::Store, |p| self.input_source(p))
    }

    /// `themeAccentColor` (ThemeScope.swift:165-170).
    pub fn theme_accent_source(&self, i: usize) -> AccentSource {
        let n = self.node(i);
        if n.level == ThemeLevel::Config {
            return AccentSource::Store;
        }
        if n.has_override_input {
            return AccentSource::Override { scope: i };
        }
        n.parent.map_or(AccentSource::Store, |p| self.theme_accent_source(p))
    }

    /// Whether `show(candidate)` takes on scope `i`: a chain that leads back to `i` would never
    /// resolve (ThemeScope.swift:337-345).
    pub fn can_show(&self, i: usize, candidate: Option<usize>) -> bool {
        let mut next = candidate;
        while let Some(c) = next {
            if c == i {
                return false;
            }
            next = self.node(c).shown;
        }
        true
    }

    /// Everything above for scope `i`.
    pub fn resolve(&self, i: usize) -> ScopeResolved {
        ScopeResolved {
            backdrop_selection: self.backdrop_selection(i),
            backdrop_tint_opacity: self.backdrop_tint_opacity(i),
            source: self.source(i),
            effective_spec_scope: self.effective_spec_scope(i),
            full_strength: self.full_strength(i),
            input_source: self.input_source(i),
            theme_accent_source: self.theme_accent_source(i),
        }
    }
}

/// `setOverride(_:input:)` (ThemeScope.swift:291-299): the scope keeps a spec only with an
/// input. Returns `(has_spec, has_override_input)`.
pub fn set_override(has_spec: bool, has_input: bool) -> (bool, bool) {
    let resolved = has_spec && has_input;
    (resolved, resolved)
}

/// Whether a scope sets an explicit appearance on its views: only when its light/dark differs
/// from its parent's; a root inherits its own (`applyAppearance`, ThemeScope.swift:506-509).
pub fn explicit_appearance(parent_is_dark: Option<bool>, is_dark: bool) -> bool {
    parent_is_dark.unwrap_or(is_dark) != is_dark
}
