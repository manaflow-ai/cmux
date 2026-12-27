//! Built-in customization recipe definitions and packed template/theme assets.

use crate::{Group, Recipe};
use cmux_embed::{PackedStr, packed_str};

macro_rules! packed_asset {
    ($packed:expr) => {{
        static PACKED: PackedStr = $packed;
        &PACKED
    }};
}

static MY_PRS: &[(&str, &PackedStr)] = &[
    (
        "customize/cmux-app.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../skills/cmux-customization/templates/my-prs/cmux-app.json"
        ))),
    ),
    (
        "customize/main.js",
        packed_asset!(packed_str!(include_str!(
            "../../../../skills/cmux-customization/templates/my-prs/main.js"
        ))),
    ),
];

static CLOCK_WEATHER: &[(&str, &PackedStr)] = &[
    (
        "customize/cmux-app.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../skills/cmux-customization/templates/clock-weather/cmux-app.json"
        ))),
    ),
    (
        "customize/main.js",
        packed_asset!(packed_str!(include_str!(
            "../../../../skills/cmux-customization/templates/clock-weather/main.js"
        ))),
    ),
];

/// A look-alike carries its theme file and its chat stylesheet, kept as real
/// files beside the recipe so they read and diff like any theme or stylesheet.
static CODEX_APP: &[(&str, &PackedStr)] = &[
    (
        "themes/codex-app.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/codex-app/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/codex-app/agent-pane.css"))),
    ),
];

static CLAUDE_CODE_APP: &[(&str, &PackedStr)] = &[
    (
        "themes/claude-code-app.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/claude-code-app/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/claude-code-app/agent-pane.css"))),
    ),
];

/// Lamina: a layered, translucent desktop look. Each recipe carries its own theme file (dark or
/// light) and the variant's chat stylesheet, which both modes share.
static LAMINA: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina/agent-pane.css"))),
    ),
];

static LAMINA_LIGHT: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-light.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina/theme-light.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina/agent-pane.css"))),
    ),
];

static LAMINA_MIST: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-mist.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-mist/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-mist/agent-pane.css"))),
    ),
];

static LAMINA_MIST_LIGHT: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-mist-light.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-mist/theme-light.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-mist/agent-pane.css"))),
    ),
];

static LAMINA_SLATE: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-slate.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-slate/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-slate/agent-pane.css"))),
    ),
];

static LAMINA_SLATE_LIGHT: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-slate-light.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-slate/theme-light.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-slate/agent-pane.css"))),
    ),
];

static LAMINA_TIDE: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-tide.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-tide/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-tide/agent-pane.css"))),
    ),
];

static LAMINA_TIDE_LIGHT: &[(&str, &PackedStr)] = &[
    (
        "themes/lamina-tide-light.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-tide/theme-light.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/lamina-tide/agent-pane.css"))),
    ),
];

/// A tonal theme: its light and dark theme files and its chat stylesheet, beside the recipe.
static TONAL: &[(&str, &PackedStr)] = &[
    (
        "themes/tonal.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/tonal/theme.json"))),
    ),
    (
        "themes/tonal-dark.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/tonal/theme-dark.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/tonal/agent-pane.css"))),
    ),
];

/// Layout and behaviour looks (c-07be086806, Leo: "im saying the big stuff"): each is a look
/// folder in `examples/looks`, and the recipe is that look's `cmux-setup.json` with its
/// `keybindings.json`, so the gallery's install test and these tests hold the same files.
static LEADER: &[(&str, &PackedStr)] = &[(
    "keybindings.json",
    packed_asset!(packed_str!(include_str!("../../../../examples/looks/leader/keybindings.json"))),
)];

static REVIEW_DESK: &[(&str, &PackedStr)] = &[(
    "keybindings.json",
    packed_asset!(packed_str!(include_str!(
        "../../../../examples/looks/review-desk/keybindings.json"
    ))),
)];

/// Hairline carries the gallery look's own files, so the recipe and the
/// installable look stay one design.
static HAIRLINE: &[(&str, &PackedStr)] = &[
    (
        "themes/hairline.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/themes/hairline.json"
        ))),
    ),
    (
        "themes/hairline-light.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/themes/hairline-light.json"
        ))),
    ),
    (
        "themes/hairline-slate.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/themes/hairline-slate.json"
        ))),
    ),
    (
        "themes/hairline-slate-light.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/themes/hairline-slate-light.json"
        ))),
    ),
    (
        "themes/hairline-stone.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/themes/hairline-stone.json"
        ))),
    ),
    (
        "themes/hairline-stone-light.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/themes/hairline-stone-light.json"
        ))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/agent-pane/theme.css"
        ))),
    ),
    (
        "markdown/theme.css",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/hairline/markdown/theme.css"
        ))),
    ),
];

/// A look's theme file, kept beside its recipe in `recipes/looks/NAME/theme.json`.
macro_rules! look {
    ($name:literal, $packed:expr) => {
        &[(concat!("themes/", $name, ".json"), packed_asset!($packed))]
    };
}

static CODEX_APP_DARK: &[(&str, &PackedStr)] = &[
    (
        "themes/codex-app-dark.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/codex-app-dark/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/codex-app-dark/agent-pane.css"))),
    ),
];

static WEB_CODING_APP: &[(&str, &PackedStr)] = &[
    (
        "themes/web-coding-app.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/web-coding-app/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/web-coding-app/agent-pane.css"))),
    ),
];
static VIOLET_APP: &[(&str, &PackedStr)] = &[
    (
        "themes/violet-app.json",
        packed_asset!(packed_str!(include_str!("../recipes/apps/violet-app/theme.json"))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!("../recipes/apps/violet-app/agent-pane.css"))),
    ),
];

/// Every recipe, in the order a guide lists them.
/// Plush (examples/looks/plush): six theme files (three tints, each light and
/// dark) and its chat and Markdown stylesheets, taken from the look itself.
static PLUSH: &[(&str, &PackedStr)] = &[
    (
        "themes/plush.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/themes/plush.json"
        ))),
    ),
    (
        "themes/plush-dark.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/themes/plush-dark.json"
        ))),
    ),
    (
        "themes/plush-dusk.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/themes/plush-dusk.json"
        ))),
    ),
    (
        "themes/plush-dusk-dark.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/themes/plush-dusk-dark.json"
        ))),
    ),
    (
        "themes/plush-clay.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/themes/plush-clay.json"
        ))),
    ),
    (
        "themes/plush-clay-dark.json",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/themes/plush-clay-dark.json"
        ))),
    ),
    (
        "agent-pane/theme.css",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/agent-pane/theme.css"
        ))),
    ),
    (
        "markdown/theme.css",
        packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/plush/markdown/theme.css"
        ))),
    ),
];

/// `static`, not `const`: every crate that reads a `const` slice can emit its own copy of
/// the embedded files.
pub static RECIPES: &[Recipe] = &[
    Recipe {
        name: "compact-sidebar",
        title: "A compact sidebar",
        group: Group::Layout,
        ask: "make the sidebar compact",
        profile: packed_asset!(packed_str!(include_str!("../recipes/compact-sidebar.json"))),
        includes: &[],
    },
    Recipe {
        name: "different-font",
        title: "A different font",
        group: Group::Type,
        ask: "use Geist in the chats and Menlo for code",
        profile: packed_asset!(packed_str!(include_str!("../recipes/different-font.json"))),
        includes: &[],
    },
    Recipe {
        name: "pr-widget",
        title: "Your pull requests in the sidebar",
        group: Group::Widgets,
        ask: "add a PR widget to the sidebar",
        profile: packed_asset!(packed_str!(include_str!("../recipes/pr-widget.json"))),
        includes: MY_PRS,
    },
    Recipe {
        name: "tiling-look",
        title: "A tiling window manager look",
        group: Group::Look,
        ask: "make it look like a tiling window manager",
        profile: packed_asset!(packed_str!(include_str!("../recipes/tiling-look.json"))),
        includes: &[],
    },
    Recipe {
        name: "pane-keys",
        title: "Move between panes with H J K L",
        group: Group::Keys,
        ask: "let me move between panes with ctrl-cmd-h, j, k and l",
        profile: packed_asset!(packed_str!(include_str!("../recipes/pane-keys.json"))),
        includes: &[],
    },
    Recipe {
        name: "clock-weather",
        title: "The time and the weather",
        group: Group::Widgets,
        ask: "show the time and the weather in the sidebar",
        profile: packed_asset!(packed_str!(include_str!("../recipes/clock-weather.json"))),
        includes: CLOCK_WEATHER,
    },
    Recipe {
        name: "vertical-tabs",
        title: "Vertical tabs",
        group: Group::Layout,
        ask: "put my tabs in a vertical list",
        profile: packed_asset!(packed_str!(include_str!("../recipes/vertical-tabs.json"))),
        includes: &[],
    },
    Recipe {
        name: "calm",
        title: "Calm: no motion",
        group: Group::Look,
        ask: "turn off the animations and make it calm",
        profile: packed_asset!(packed_str!(include_str!("../recipes/calm.json"))),
        includes: &[],
    },
    Recipe {
        name: "larger-text",
        title: "Larger text",
        group: Group::Type,
        ask: "make the text bigger everywhere",
        profile: packed_asset!(packed_str!(include_str!("../recipes/larger-text.json"))),
        includes: &[],
    },
    Recipe {
        name: "glass",
        title: "Glass",
        group: Group::Look,
        ask: "make the window see-through glass",
        profile: packed_asset!(packed_str!(include_str!("../recipes/glass.json"))),
        includes: &[],
    },
    Recipe {
        name: "plush",
        title: "Plush: soft raised surfaces",
        group: Group::Look,
        ask: "make it soft and plush, raised surfaces with no borders or glass",
        profile: packed_asset!(packed_str!(include_str!("../recipes/plush.json"))),
        includes: PLUSH,
    },
    Recipe {
        name: "tonal",
        title: "Tonal: one seed, every color",
        group: Group::Look,
        ask: "make cmux one calm tonal theme from a single seed color, opaque, no glass",
        profile: packed_asset!(packed_str!(include_str!("../recipes/tonal.json"))),
        includes: TONAL,
    },
    Recipe {
        name: "hairline",
        title: "Hairline: flat and neutral",
        group: Group::Look,
        ask: "make cmux flat and neutral: gray surfaces, one-pixel lines, one corner radius, a focus ring and no glass",
        profile: packed_asset!(packed_str!(include_str!("../recipes/hairline.json"))),
        includes: HAIRLINE,
    },
    Recipe {
        name: "codex-app",
        title: "Like the Codex app",
        group: Group::Apps,
        ask: "make cmux look and work like the Codex app",
        profile: packed_asset!(packed_str!(include_str!("../recipes/codex-app.json"))),
        includes: CODEX_APP,
    },
    Recipe {
        name: "claude-code-app",
        title: "Like the Claude desktop app",
        group: Group::Apps,
        ask: "make cmux look and work like the Claude desktop app's Code tab",
        profile: packed_asset!(packed_str!(include_str!("../recipes/claude-code-app.json"))),
        includes: CLAUDE_CODE_APP,
    },
    Recipe {
        name: "lamina",
        title: "Lamina",
        group: Group::Look,
        ask: "make cmux look like Lamina, compact and balanced",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina.json"))),
        includes: LAMINA,
    },
    Recipe {
        name: "lamina-light",
        title: "Lamina light",
        group: Group::Look,
        ask: "make cmux look like Lamina, compact and balanced, light",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-light.json"))),
        includes: LAMINA_LIGHT,
    },
    Recipe {
        name: "lamina-mist",
        title: "Lamina Mist",
        group: Group::Look,
        ask: "make cmux look like Lamina Mist, cool and more translucent",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-mist.json"))),
        includes: LAMINA_MIST,
    },
    Recipe {
        name: "lamina-mist-light",
        title: "Lamina Mist light",
        group: Group::Look,
        ask: "make cmux look like Lamina Mist, cool and more translucent, light",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-mist-light.json"))),
        includes: LAMINA_MIST_LIGHT,
    },
    Recipe {
        name: "lamina-slate",
        title: "Lamina Slate",
        group: Group::Look,
        ask: "make cmux look like Lamina Slate, neutral, flatter and denser",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-slate.json"))),
        includes: LAMINA_SLATE,
    },
    Recipe {
        name: "lamina-slate-light",
        title: "Lamina Slate light",
        group: Group::Look,
        ask: "make cmux look like Lamina Slate, neutral, flatter and denser, light",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-slate-light.json"))),
        includes: LAMINA_SLATE_LIGHT,
    },
    Recipe {
        name: "lamina-tide",
        title: "Lamina Tide",
        group: Group::Look,
        ask: "make cmux look like Lamina Tide, accent-forward teal",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-tide.json"))),
        includes: LAMINA_TIDE,
    },
    Recipe {
        name: "lamina-tide-light",
        title: "Lamina Tide light",
        group: Group::Look,
        ask: "make cmux look like Lamina Tide, accent-forward teal, light",
        profile: packed_asset!(packed_str!(include_str!("../recipes/lamina-tide-light.json"))),
        includes: LAMINA_TIDE_LIGHT,
    },
    Recipe {
        name: "claude-code-notification-levels",
        title: "Claude Code notification levels",
        group: Group::Apps,
        ask: "show permission banners and question badges, with task-complete alerts off",
        profile: packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/claude-code/notification-levels/cmux-setup.json"
        ))),
        includes: &[],
    },
    Recipe {
        name: "review-desk",
        title: "A review desk",
        group: Group::Layout,
        ask: "set up a review layout with the chat, the diff and a terminal side by side",
        profile: packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/review-desk/cmux-setup.json"
        ))),
        includes: REVIEW_DESK,
    },
    Recipe {
        name: "bottom-deck",
        title: "Every bar at the bottom",
        group: Group::Layout,
        ask: "move the tab bar, the address bars and the docks to the bottom",
        profile: packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/bottom-deck/cmux-setup.json"
        ))),
        includes: &[],
    },
    Recipe {
        name: "workspace-tabs",
        title: "Workspaces like browser tabs",
        group: Group::Layout,
        ask: "make my workspaces work like browser tabs",
        profile: packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/workspace-tabs/cmux-setup.json"
        ))),
        includes: &[],
    },
    Recipe {
        name: "leader",
        title: "A keyboard mode on Command-J",
        group: Group::Keys,
        ask: "give me leader keys to split, zoom, resize and move panes",
        profile: packed_asset!(packed_str!(include_str!(
            "../../../../examples/looks/leader/cmux-setup.json"
        ))),
        includes: LEADER,
    },
    Recipe {
        name: "ukiyo-e",
        title: "Ukiyo-e: the Great Wave",
        group: Group::Look,
        ask: "make it look like a Japanese woodblock print",
        profile: packed_asset!(packed_str!(include_str!("../recipes/ukiyo-e.json"))),
        includes: look!(
            "ukiyo-e",
            packed_str!(include_str!("../recipes/looks/ukiyo-e/theme.json"))
        ),
    },
    Recipe {
        name: "hiroshige-dusk",
        title: "Hiroshige at dusk",
        group: Group::Look,
        ask: "make it look like a Hiroshige print at dusk",
        profile: packed_asset!(packed_str!(include_str!("../recipes/hiroshige-dusk.json"))),
        includes: look!(
            "hiroshige-dusk",
            packed_str!(include_str!("../recipes/looks/hiroshige-dusk/theme.json"))
        ),
    },
    Recipe {
        name: "fuji-mist",
        title: "Fuji in mist",
        group: Group::Look,
        ask: "make it pale and misty like a Hokusai Fuji view",
        profile: packed_asset!(packed_str!(include_str!("../recipes/fuji-mist.json"))),
        includes: look!(
            "fuji-mist",
            packed_str!(include_str!("../recipes/looks/fuji-mist/theme.json"))
        ),
    },
    Recipe {
        name: "nio-guardian",
        title: "Nio guardian",
        group: Group::Look,
        ask: "make it dark and warm like a Kano school painting",
        profile: packed_asset!(packed_str!(include_str!("../recipes/nio-guardian.json"))),
        includes: look!(
            "nio-guardian",
            packed_str!(include_str!("../recipes/looks/nio-guardian/theme.json"))
        ),
    },
    Recipe {
        name: "sumi-ink",
        title: "Sumi ink",
        group: Group::Look,
        ask: "make it black ink on rice paper",
        profile: packed_asset!(packed_str!(include_str!("../recipes/sumi-ink.json"))),
        includes: look!(
            "sumi-ink",
            packed_str!(include_str!("../recipes/looks/sumi-ink/theme.json"))
        ),
    },
    Recipe {
        name: "water-lilies",
        title: "Water lilies",
        group: Group::Look,
        ask: "make it look like Monet's water lilies",
        profile: packed_asset!(packed_str!(include_str!("../recipes/water-lilies.json"))),
        includes: look!(
            "water-lilies",
            packed_str!(include_str!("../recipes/looks/water-lilies/theme.json"))
        ),
    },
    Recipe {
        name: "starry-night",
        title: "Starry night",
        group: Group::Look,
        ask: "make it look like The Starry Night",
        profile: packed_asset!(packed_str!(include_str!("../recipes/starry-night.json"))),
        includes: look!(
            "starry-night",
            packed_str!(include_str!("../recipes/looks/starry-night/theme.json"))
        ),
    },
    Recipe {
        name: "gilded",
        title: "Gilded",
        group: Group::Look,
        ask: "make it gold like a Klimt painting",
        profile: packed_asset!(packed_str!(include_str!("../recipes/gilded.json"))),
        includes: look!("gilded", packed_str!(include_str!("../recipes/looks/gilded/theme.json"))),
    },
    Recipe {
        name: "moonrise",
        title: "Moonrise",
        group: Group::Look,
        ask: "make it quiet and moonlit like Friedrich",
        profile: packed_asset!(packed_str!(include_str!("../recipes/moonrise.json"))),
        includes: look!(
            "moonrise",
            packed_str!(include_str!("../recipes/looks/moonrise/theme.json"))
        ),
    },
    Recipe {
        name: "engraving",
        title: "Engraving",
        group: Group::Look,
        ask: "make it black and white like a Dore engraving",
        profile: packed_asset!(packed_str!(include_str!("../recipes/engraving.json"))),
        includes: look!(
            "engraving",
            packed_str!(include_str!("../recipes/looks/engraving/theme.json"))
        ),
    },
    Recipe {
        name: "aurora-night",
        title: "Aurora",
        group: Group::Look,
        ask: "put a moving aurora behind the window",
        profile: packed_asset!(packed_str!(include_str!("../recipes/aurora-night.json"))),
        includes: look!(
            "aurora-night",
            packed_str!(include_str!("../recipes/looks/aurora-night/theme.json"))
        ),
    },
    Recipe {
        name: "still-water",
        title: "Still water",
        group: Group::Look,
        ask: "put moving ripples behind the window",
        profile: packed_asset!(packed_str!(include_str!("../recipes/still-water.json"))),
        includes: look!(
            "still-water",
            packed_str!(include_str!("../recipes/looks/still-water/theme.json"))
        ),
    },
    Recipe {
        name: "deep-currents",
        title: "Deep currents",
        group: Group::Look,
        ask: "put moving ocean currents behind the window",
        profile: packed_asset!(packed_str!(include_str!("../recipes/deep-currents.json"))),
        includes: look!(
            "deep-currents",
            packed_str!(include_str!("../recipes/looks/deep-currents/theme.json"))
        ),
    },
    Recipe {
        name: "dot-grid",
        title: "Dot grid",
        group: Group::Look,
        ask: "put a moving dot grid behind a black and white window",
        profile: packed_asset!(packed_str!(include_str!("../recipes/dot-grid.json"))),
        includes: look!(
            "dot-grid",
            packed_str!(include_str!("../recipes/looks/dot-grid/theme.json"))
        ),
    },
    Recipe {
        name: "grid",
        title: "Grid",
        group: Group::Look,
        ask: "make it a strict grid: square corners, thin rules, one accent",
        profile: packed_asset!(packed_str!(include_str!("../recipes/grid.json"))),
        includes: look!("grid", packed_str!(include_str!("../recipes/looks/grid/theme.json"))),
    },
    Recipe {
        name: "aero-sky",
        title: "Aero sky",
        group: Group::Look,
        ask: "put a glossy moving sky behind a light window",
        profile: packed_asset!(packed_str!(include_str!("../recipes/aero-sky.json"))),
        includes: look!(
            "aero-sky",
            packed_str!(include_str!("../recipes/looks/aero-sky/theme.json"))
        ),
    },
    Recipe {
        name: "editorial-type",
        title: "Editorial type",
        group: Group::Type,
        ask: "use a serif for the chats and the pages",
        profile: packed_asset!(packed_str!(include_str!("../recipes/editorial-type.json"))),
        includes: &[],
    },
    Recipe {
        name: "readable-type",
        title: "Readable type",
        group: Group::Type,
        ask: "use the most readable font everywhere",
        profile: packed_asset!(packed_str!(include_str!("../recipes/readable-type.json"))),
        includes: &[],
    },
    Recipe {
        name: "codex-app-dark",
        title: "Like the Codex app, dark",
        group: Group::Apps,
        ask: "make cmux look like the Codex app, in dark",
        profile: packed_asset!(packed_str!(include_str!("../recipes/codex-app-dark.json"))),
        includes: CODEX_APP_DARK,
    },
    Recipe {
        name: "violet-app",
        title: "A violet coding app",
        group: Group::Apps,
        ask: "make cmux look like a violet desktop coding app",
        profile: packed_asset!(packed_str!(include_str!("../recipes/violet-app.json"))),
        includes: VIOLET_APP,
    },
    Recipe {
        name: "web-coding-app",
        title: "A light web coding app",
        group: Group::Apps,
        ask: "make cmux look like a light web coding agent, with workspaces as tabs",
        profile: packed_asset!(packed_str!(include_str!("../recipes/web-coding-app.json"))),
        includes: WEB_CODING_APP,
    },
];
