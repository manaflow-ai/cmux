//! Overlay glyph projection for [`TerminalPredictionEngine`].

use super::{Keystroke, PredictedGlyph, Standing, TerminalPredictionEngine};

impl TerminalPredictionEngine {
    /// What the host draws, left to right, with offsets from the live cursor.
    ///
    /// The host anchors on the cursor ghostty reports, and ghostty's parser has
    /// already advanced it past every echo this engine confirmed (the engine
    /// sees output just before the parser). So confirmed glyphs, always the
    /// leading entries, sit at negative offsets, exactly over the cells their
    /// echo landed in. Speculative glyphs start at offset 0. Entries typed
    /// before the run armed are never drawn, but still occupy their cell.
    pub fn glyphs(&self) -> Vec<PredictedGlyph> {
        if self.is_full_screen() {
            return self.full_screen.glyphs();
        }
        if self.entries.is_empty() {
            return Vec::new();
        }
        let rewound = i32::try_from(self.rewound.len()).unwrap_or(i32::MAX);
        let echoed: i32 =
            self.entries.iter().fold(0i32, |acc, entry| acc.saturating_add(entry.echoed_advance()));
        let cursor = echoed.saturating_sub(rewound);
        let (mut cell, mut has_erased) = (0i32, false);
        let mut drawn = Vec::with_capacity(self.entries.len());
        // Track non-erased glyph offsets in [-64, 63] in a single u128 bitset (zero alloc);
        // fall back to a small Vec only if an offset falls outside that window.
        let mut lettered_bits = 0u128;
        let mut lettered_overflow: Vec<i32> = Vec::new();
        for entry in &self.entries {
            if entry.is_blanked() {
                has_erased = true;
                drawn.push(PredictedGlyph {
                    character: b' ',
                    offset: cell.saturating_sub(cursor),
                    standing: Standing::Erased,
                });
            } else if entry.is_drawn()
                && let Keystroke::Glyph(character) = entry.keystroke
            {
                let offset = cell.saturating_sub(cursor);
                if let Some(bit) = offset.checked_add(64).and_then(|v| u32::try_from(v).ok())
                    && bit < 128
                {
                    lettered_bits |= 1u128 << bit;
                } else {
                    lettered_overflow.push(offset);
                }
                drawn.push(PredictedGlyph { character, offset, standing: entry.standing });
            }
            cell = cell.saturating_add(entry.cell_advance());
        }
        if !has_erased {
            return drawn;
        }
        // A glyph typed after Backspace replaces the blank on the same cell.
        drawn.retain(|glyph| {
            if glyph.standing != Standing::Erased {
                return true;
            }
            if let Some(bit) = glyph.offset.checked_add(64).and_then(|v| u32::try_from(v).ok())
                && bit < 128
            {
                return (lettered_bits & (1u128 << bit)) == 0;
            }
            !lettered_overflow.contains(&glyph.offset)
        });
        drawn
    }
}
