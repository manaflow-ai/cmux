//! The list layer of `app.keyStyle`: strokes to list commands, with pending sequences (vim's
//! `gg`) and the `inText` rule (key-vectors.json's `$listComment`).

use crate::table::{Row, StyleTable, table};
use crate::{Candidates, KeyEvent, KeyStyle, ListCommand, ShortcutLayout, key_candidates};

/// What a key does in a list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// The key is this list command; the surface consumes it.
    Command(ListCommand),
    /// The key starts (or continues) a sequence such as vim's `gg`; the surface consumes it
    /// and waits for the next key.
    Pending,
    /// The key is not the style's: it is left to the surface (typing, arrows, shortcuts).
    Pass,
}

/// One list's key state: the style, the shortcut layout and any pending sequence.
#[derive(Debug, Clone)]
pub struct ListKeys {
    style: KeyStyle,
    layout: ShortcutLayout,
    /// Strokes of a sequence matched so far (0: nothing pending).
    depth: usize,
    /// Indexes of the style's rows whose first `depth` strokes matched.
    alive: Vec<usize>,
}

impl ListKeys {
    pub fn new(style: KeyStyle, layout: ShortcutLayout) -> Self {
        ListKeys { style, layout, depth: 0, alive: Vec::new() }
    }

    pub fn style(&self) -> KeyStyle {
        self.style
    }

    pub fn layout(&self) -> ShortcutLayout {
        self.layout
    }

    /// Whether a sequence is pending (the first `g` of `gg`).
    pub fn is_pending(&self) -> bool {
        self.depth > 0
    }

    /// Drops a pending sequence (focus moved, a timeout, the list closed).
    pub fn reset(&mut self) {
        self.depth = 0;
        self.alive.clear();
    }

    /// Feeds one key. `in_text`: a text field has the keyboard, so only `inText` rows apply.
    /// A key that does not continue a pending sequence drops it and is judged on its own.
    pub fn feed(&mut self, event: &KeyEvent<'_>, in_text: bool) -> Outcome {
        let style_table = table().style(self.style);
        if style_table.rows.is_empty() {
            return Outcome::Pass;
        }
        if self.depth == 0 {
            if in_text && style_table.in_text_indices.is_empty() {
                return Outcome::Pass;
            }
            let cands = key_candidates(self.layout, event);
            if cands.is_empty() {
                return Outcome::Pass;
            }
            return self.step_root(style_table, &cands, in_text);
        }
        let cands = key_candidates(self.layout, event);
        if cands.is_empty() {
            self.reset();
            return Outcome::Pass;
        }
        let outcome = self.step_pending(&style_table.rows, &cands, in_text);
        if outcome != Outcome::Pass {
            return outcome;
        }
        self.reset();
        if in_text && style_table.in_text_indices.is_empty() {
            return Outcome::Pass;
        }
        self.step_root(style_table, &cands, in_text)
    }

    /// Matches stroke 0 of `style_table` against precomputed `cands`, using precomputed
    /// modifier bitmasks and `inText` row indices to avoid unnecessary scans.
    fn step_root(
        &mut self,
        style_table: &StyleTable,
        cands: &Candidates,
        in_text: bool,
    ) -> Outcome {
        let mods_mask = cands.mods_mask();
        let present = if in_text {
            style_table.in_text_first_mods_mask
        } else {
            style_table.all_first_mods_mask
        };
        if mods_mask & present == 0 {
            return Outcome::Pass;
        }
        self.alive.clear();
        if in_text {
            for &index in &style_table.in_text_indices {
                let Some(row) = style_table.rows.get(index) else { continue };
                if row.first_mods_bit & mods_mask == 0 {
                    continue;
                }
                let Some(stroke) = row.strokes.first() else { continue };
                if !cands.contains(stroke) {
                    continue;
                }
                if row.strokes.len() == 1 {
                    self.reset();
                    return Outcome::Command(row.command);
                }
                self.alive.push(index);
            }
        } else {
            for (index, row) in style_table.rows.iter().enumerate() {
                if row.first_mods_bit & mods_mask == 0 {
                    continue;
                }
                let Some(stroke) = row.strokes.first() else { continue };
                if !cands.contains(stroke) {
                    continue;
                }
                if row.strokes.len() == 1 {
                    self.reset();
                    return Outcome::Command(row.command);
                }
                self.alive.push(index);
            }
        }
        if self.alive.is_empty() {
            return Outcome::Pass;
        }
        self.depth = 1;
        Outcome::Pending
    }

    /// Matches stroke `self.depth` of each alive candidate row against `cands`, compacting
    /// `self.alive` in place without reallocating.
    fn step_pending(&mut self, rows: &[Row], cands: &Candidates, in_text: bool) -> Outcome {
        let depth = self.depth;
        let next_depth = depth.saturating_add(1);
        let mut write = 0usize;
        for read in 0..self.alive.len() {
            let Some(&index) = self.alive.get(read) else { break };
            let Some(row) = rows.get(index) else { continue };
            if in_text && !row.in_text {
                continue;
            }
            let Some(stroke) = row.strokes.get(depth) else { continue };
            if !cands.contains(stroke) {
                continue;
            }
            if row.strokes.len() == next_depth {
                self.reset();
                return Outcome::Command(row.command);
            }
            if let Some(slot) = self.alive.get_mut(write) {
                *slot = index;
                write = write.saturating_add(1);
            }
        }
        self.alive.truncate(write);
        if write == 0 {
            return Outcome::Pass;
        }
        self.depth = next_depth;
        Outcome::Pending
    }
}
