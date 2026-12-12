//! The To field's geometry (`HomeRecipientField.arrange(width:)`) and the suggestion list's height
//! (`HomeRecipientSuggestionsView.preferredHeight`): where each token chip and the text box go, how tall the
//! field grows, and how tall the list wants to be. The app measures the label, chips and text and places
//! the views at the frames this returns.

use super::field::{ListState, SuggestionRow};
use serde::{Deserialize, Serialize};

/// The field's side inset (`HomeRecipientField.inset`).
pub const INSET: f64 = 14.0;
/// One line of the field (`HomeRecipientField.lineHeight`).
pub const LINE_HEIGHT: f64 = 32.0;
/// A token chip's height (`HomeRecipientChip.height`).
pub const CHIP_HEIGHT: f64 = 22.0;
/// The gap between chips, and before the + button.
pub const GAP: f64 = 4.0;
/// The room the + button takes at the right.
pub const ADD_BUTTON: f64 = 24.0;
/// The space after the "To:" label.
pub const LABEL_GAP: f64 = 6.0;
/// The text box wraps to its own line when less than this is left beside the chips.
pub const MINIMUM_TEXT: f64 = 120.0;
/// The space under the last line.
pub const BOTTOM: f64 = 10.0;

/// A suggestion row's height (`rowHeight`).
pub const ROW_HEIGHT: f64 = 44.0;
/// A section title's height (`headerHeight`).
pub const HEADER_HEIGHT: f64 = 26.0;
/// The list grows to this many rows, then scrolls (`maxRows`).
pub const MAX_ROWS: usize = 9;
/// The list's height while it shows the empty line instead of rows.
pub const EMPTY_HEIGHT: f64 = 44.0;
/// The list's top and bottom padding together.
pub const LIST_PADDING: f64 = 8.0;

/// A frame, top-left origin (the field is flipped).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// `field.arrange`: what the app measured.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ArrangeRequest {
    pub width: f64,
    /// The "To:" label's intrinsic width (rounded up here).
    pub label_width: f64,
    /// Each chip's preferred width, in token order.
    pub chip_widths: Vec<f64>,
    /// The text box's intrinsic height (rounded up here).
    pub text_height: f64,
}

/// `field.arrange`'s reply: the chips' and text box's frames and the height the field needs.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Arranged {
    pub chips: Vec<Rect>,
    pub text: Rect,
    pub height: f64,
}

/// Lays the chips out left to right after the label, wrapping a chip that would cross the + button to
/// the next line, then puts the text box after them (on its own line when less than [`MINIMUM_TEXT`]
/// is left beside the chips).
pub fn arrange(request: &ArrangeRequest) -> Arranged {
    let label_width = request.label_width.ceil();
    let right = request.width - INSET - ADD_BUTTON - GAP;
    let start = INSET + label_width + LABEL_GAP;
    let widest = right - INSET - label_width - LABEL_GAP;
    let (mut x, mut y) = (start, 0.0);
    let mut chips = Vec::with_capacity(request.chip_widths.len());
    for preferred in &request.chip_widths {
        let width = preferred.min(widest);
        if x + width > right && x > start {
            x = start;
            y += LINE_HEIGHT;
        }
        chips.push(Rect {
            x,
            y: y + (LINE_HEIGHT - CHIP_HEIGHT) / 2.0,
            width,
            height: CHIP_HEIGHT,
        });
        x += width + GAP;
    }
    if right - x < MINIMUM_TEXT && !chips.is_empty() {
        x = start;
        y += LINE_HEIGHT;
    }
    let text_height = request.text_height.ceil();
    let text = Rect {
        x,
        y: y + (LINE_HEIGHT - text_height) / 2.0,
        width: (right - x).max(0.0),
        height: text_height,
    };
    Arranged { chips, text, height: y + LINE_HEIGHT + BOTTOM }
}

/// One row's height in the list.
pub fn row_height(row: &SuggestionRow) -> f64 {
    match row {
        SuggestionRow::Header { .. } => HEADER_HEIGHT,
        _ => ROW_HEIGHT,
    }
}

/// `list.preferredHeight`: the list's rows' height, at most [`MAX_ROWS`] rows' worth, plus padding; the
/// empty line's height while it shows instead of rows.
pub fn preferred_height(list: &ListState) -> f64 {
    if list.shows_empty_text {
        return EMPTY_HEIGHT;
    }
    let all: f64 = list.rows.iter().map(row_height).sum();
    all.min(MAX_ROWS as f64 * ROW_HEIGHT) + LIST_PADDING
}

/// `list.preferredHeight`'s request.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HeightRequest {
    pub list: ListState,
}
