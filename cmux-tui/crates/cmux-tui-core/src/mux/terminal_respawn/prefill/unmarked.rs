//! Recognising the prompt of a shell that marks none (macOS's own /bin/bash).

use super::*;

/// Whether the cursor stands after an empty prompt: the last thing on its line
/// is one of the signs prompts end in. A question of a startup file (`read -e`
/// uses the prompt's line editor) ends in its own words, `?`, `:` or `]`, and
/// a line someone started ends in what they typed.
pub(super) fn empty_prompt_line(term: &mut ghostty_vt::Terminal) -> bool {
    let Some((column, row)) = term.cursor_position() else { return false };
    let Ok(text) = term.viewport_text() else { return false };
    let line = text.lines().nth(usize::from(row)).unwrap_or_default().trim_end();
    line.chars().count() <= usize::from(column)
        && line.ends_with(['$', '%', '#', '>', '❯', '➜', '»', 'λ'])
}

/// Whether `surface`'s own shell waits for a command in its line editor. True
/// at every prompt of a shell with one, marked or not; startup files and the
/// programs they run leave the terminal in line mode, a `read` included.
pub(super) fn unmarked_prompt(surface: &Surface) -> bool {
    surface.process_id().is_some_and(|pid| {
        crate::platform::shell_holds_foreground(pid) && surface.line_editor_reads()
    })
}
