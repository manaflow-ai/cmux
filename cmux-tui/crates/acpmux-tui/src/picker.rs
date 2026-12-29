//! Part of the TUI `App`; see `tui/mod.rs`.

use super::*;

pub struct Picker {
    pub title: String,
    /// Every row. Headers are not selectable.
    pub rows: Vec<PickRow>,
    /// Indexes into `rows` that match the filter, in order.
    pub visible: Vec<usize>,
    /// Position in `visible`.
    pub cursor: usize,
    pub filter: Editor,
    pub on_pick: PickTarget,
    /// Screen rects of drawn rows: (rect, index into `visible`).
    pub row_rects: Vec<(Rect, usize)>,
    pub hint: String,
    /// Scroll the cursor row into view on the next draw. Set by keyboard
    /// moves and filtering, never by hover, so a scrollbar drag is not
    /// pulled back to the hovered row.
    pub reveal: bool,
}

#[derive(Debug, Clone)]
pub struct PickRow {
    pub value: String,
    pub label: String,
    /// Group header, drawn dim and never selectable.
    pub header: bool,
    /// Extra data for the pick target, e.g. the harness of a model row.
    pub group: String,
    pub note: String,
}

impl Picker {
    pub fn new(
        title: &str,
        rows: Vec<PickRow>,
        current: Option<&str>,
        on_pick: PickTarget,
        hint: &str,
    ) -> Self {
        let mut p = Self {
            title: title.into(),
            rows,
            visible: Vec::new(),
            cursor: 0,
            filter: Editor::default(),
            on_pick,
            row_rects: Vec::new(),
            hint: hint.into(),
            reveal: true,
        };
        p.refilter();
        if let Some(cur) = current
            && let Some(i) = p
                .visible
                .iter()
                .position(|&r| p.rows.get(r).is_some_and(|row| !row.header && row.value == cur))
        {
            p.cursor = i;
        }
        p
    }
    pub fn refilter(&mut self) {
        let f = self.filter.text().to_lowercase();
        let mut vis = Vec::new();
        for (i, r) in self.rows.iter().enumerate() {
            if f.is_empty() {
                vis.push(i);
                continue;
            }
            if r.header {
                // Keep a header when any of its rows match.
                let any =
                    self.rows.iter().skip(i.saturating_add(1)).take_while(|x| !x.header).any(|x| {
                        x.label.to_lowercase().contains(&f)
                            || x.value.to_lowercase().contains(&f)
                            || x.group.to_lowercase().contains(&f)
                    });
                if any {
                    vis.push(i);
                }
            } else if r.label.to_lowercase().contains(&f)
                || r.value.to_lowercase().contains(&f)
                || r.group.to_lowercase().contains(&f)
            {
                vis.push(i);
            }
        }
        self.visible = vis;
        self.cursor = self.cursor.min(self.visible.len().saturating_sub(1));
        self.snap_cursor(1);
        self.reveal = true;
    }
    /// Move the cursor off headers in the given direction.
    fn snap_cursor(&mut self, dir: isize) {
        let n = self.visible.len();
        if n == 0 {
            return;
        }
        let mut c = self.cursor.min(n.saturating_sub(1));
        let mut steps = 0;
        while self.visible.get(c).and_then(|&i| self.rows.get(i)).is_none_or(|row| row.header)
            && steps < n
        {
            if dir > 0 {
                c = c.saturating_add(1).checked_rem(n).unwrap_or(0)
            } else {
                c = c.saturating_add(n.saturating_sub(1)).checked_rem(n).unwrap_or(0)
            }
            steps = steps.saturating_add(1);
        }
        self.cursor = c;
    }
    /// Move to the next selectable row in `dir`, skipping headers. At either
    /// end the cursor stays put; it never wraps around.
    pub fn move_by(&mut self, dir: isize) {
        let n = self.visible.len();
        if n == 0 {
            return;
        }
        let mut c = self.cursor.min(n.saturating_sub(1));
        loop {
            let next = if dir > 0 { c.saturating_add(1) } else { c.wrapping_sub(1) };
            if next >= n {
                break;
            }
            c = next;
            if self.visible.get(c).and_then(|&i| self.rows.get(i)).is_some_and(|row| !row.header) {
                self.cursor = c;
                break;
            }
        }
        self.reveal = true;
    }
    pub fn selected(&self) -> Option<&PickRow> {
        self.visible.get(self.cursor).and_then(|&i| self.rows.get(i))
    }
}

#[cfg(test)]
#[path = "picker_tests.rs"]
mod tests;
