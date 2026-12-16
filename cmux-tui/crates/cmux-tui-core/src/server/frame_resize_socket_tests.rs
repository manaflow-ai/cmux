//! A program that keeps one picture on the primary screen, parks its cursor
//! above the picture's end and repaints only the visible rows after a resize
//! (an inline renderer) keeps every row once through `resize-surface`.
//!
//! It counts on every row above the visible ones being in scrollback.
//! Before, each shrink trimmed the picture's blank last row first, so one
//! row less than the program counted on became history and its repaint
//! dropped that row for good (ten single-row steps: ten rows). Each grow
//! added blank rows below instead of pulling rows out of scrollback, so the
//! repaint showed rows that were still in scrollback (a 16-row grow: 16 rows
//! twice). A grow past the picture's height must bring back the picture's
//! own rows only: rows above the shell prompt the program started from stay
//! in scrollback, or the repaint erases them. The tests run the real program
//! in the daemon's PTY and read the daemon's terminal, scrollback first.

use super::*;
use crate::server::MuxClientRegistryExt as _;

/// The program, in sh. Its picture is `$1` numbered rows, two status rows
/// and the blank row its last line feed moves to. The cursor waits three
/// rows above that row, so two rows with text are below it. On a new size
/// it clears each visible row and paints the last rows of the picture from
/// the top-left corner. SIGWINCH ends its wait; the size is read again after
/// each wait, so a missed signal costs 0.2 s and not the test. The title
/// names the row count of the last finished paint.
///
/// With `$2` set it first prints that many rows of older output and a
/// command line with the prompt marks of a shell (OSC 133), as a program a
/// person starts from a shell finds them above its picture. The marks come
/// in a shell's order: the line feed of Enter, then the start of output.
const PROGRAM: &str = r#"
lines=$1
older=${2:-0}
total=$((lines + 3))
row() {
  if [ "$1" -lt "$lines" ]; then printf 'line %d' "$(($1 + 1))"
  elif [ "$1" -eq "$lines" ]; then printf 'status a'
  elif [ "$1" -eq "$((lines + 1))" ]; then printf 'status b'
  fi
}
paint() {
  i=$1
  while [ "$i" -lt "$total" ]; do
    if [ "$i" -gt "$1" ]; then printf '\r\n'; fi
    row "$i"
    i=$((i + 1))
  done
  printf '\033[3A\r\033]2;painted at %d rows\007' "$rows"
}
repaint() {
  printf '\033[H'
  i=0
  while [ "$i" -lt "$rows" ]; do printf '\033[2K\033[1B'; i=$((i + 1)); done
  printf '\033[H'
  count=$rows
  if [ "$count" -gt "$total" ]; then count=$total; fi
  paint "$((total - count))"
}
trap : WINCH
i=1
while [ "$i" -le "$older" ]; do printf 'old %d\r\n' "$i"; i=$((i + 1)); done
if [ "$older" -gt 0 ]; then printf '\033]133;A\007$ \033]133;B\007agent\r\n\033]133;C\007'; fi
set -- $(stty size)
rows=$1
paint 0
while :; do
  sleep 0.2 &
  wait $!
  set -- $(stty size)
  if [ "$1" != "$rows" ]; then rows=$1; repaint; fi
done
"#;

/// The program in a terminal of the daemon, and a control client.
struct Frame {
    mux: std::sync::Arc<Mux>,
    surface: std::sync::Arc<crate::Surface>,
    client: u64,
    writer: crate::server::MessageWriter,
    /// Numbered rows of the picture.
    lines: usize,
    /// Rows of older output above the command line, or 0 for neither.
    older: usize,
}

impl Frame {
    /// A picture of 60 numbered rows in an empty terminal.
    fn start(session: &str, rows: u16) -> Self {
        Self::start_with(session, rows, 60, 0)
    }

    fn start_with(session: &str, rows: u16, lines: usize, older: usize) -> Self {
        // A real PTY and a real process: `Mux::new_for_test` runs no program.
        let command = ["/bin/sh", "-c", PROGRAM, "sh", &lines.to_string(), &older.to_string()];
        let mux = Mux::new(
            session,
            SurfaceOptions {
                command: Some(command.iter().map(|part| part.to_string()).collect()),
                scrollback: 10_000_000,
                ..SurfaceOptions::default()
            },
        );
        let surface = mux.new_workspace(None, Some((80, rows))).unwrap();
        let (writer, _outbound) = captured_writer();
        let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
        let frame = Self { mux, surface, client, writer, lines, older };
        frame.wait_painted(rows);
        frame
    }

    /// Waits until the program finished a paint at `rows` rows.
    fn wait_painted(&self, rows: u16) {
        let want = format!("painted at {rows} rows");
        let deadline = Instant::now() + Duration::from_secs(30);
        while self.surface.title() != want {
            assert!(
                Instant::now() < deadline,
                "the program never painted at {rows} rows; title {:?}, screen:\n{}",
                self.surface.title(),
                self.text()
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// `resize-surface` to `rows` rows, then the program's repaint.
    fn resize(&self, rows: u16) {
        let request =
            json!({"cmd": "resize-surface", "surface": self.surface.id, "cols": 80, "rows": rows});
        handle_command(&self.mux, self.client, command(request), &self.writer).unwrap();
        self.wait_painted(rows);
    }

    /// The daemon's terminal as plain rows, scrollback first.
    fn text(&self) -> String {
        self.surface.with_terminal(|terminal| terminal.plain_text()).unwrap().unwrap()
    }

    /// Scrollback and screen hold each row once, in order: the older output
    /// and the command line (when the program printed them), then the
    /// picture.
    fn assert_whole(&self, what: &str) {
        let text = self.text();
        let mut got: Vec<&str> = text.lines().map(str::trim_end).collect();
        while got.last().is_some_and(|row| row.is_empty()) {
            got.pop();
        }
        let mut want: Vec<String> = (1..=self.older).map(|row| format!("old {row}")).collect();
        if self.older > 0 {
            want.push("$ agent".to_string());
        }
        want.extend((1..=self.lines).map(|line| format!("line {line}")));
        want.extend(["status a".to_string(), "status b".to_string()]);
        if got == want {
            return;
        }
        let count = |row: &str| got.iter().filter(|shown| **shown == row).count();
        let lost: Vec<&String> = want.iter().filter(|row| count(row) == 0).collect();
        let repeated: Vec<&String> = want.iter().filter(|row| count(row) > 1).collect();
        panic!(
            "{what}: the picture is not whole. Lost rows: {lost:?}. Repeated rows: {repeated:?}.\n{text}"
        );
    }

    fn end(self) {
        disconnect_client(&self.mux, self.client, false);
        self.mux.shutdown();
    }
}

#[test]
fn fewer_rows_keep_every_row_of_a_frame_drawn_below_the_cursor() {
    let frame = Frame::start("frame-resize-fewer-rows", 20);
    frame.assert_whole("the first draw");

    frame.resize(14);
    frame.assert_whole("20 -> 14 rows in one step");

    // Single rows, as a divider drag sends them; the program answers each.
    for rows in (8..14).rev() {
        frame.resize(rows);
    }
    frame.assert_whole("14 -> 8 rows in single-row steps");
    frame.end();
}

#[test]
fn more_rows_bring_back_the_rows_of_a_frame_drawn_below_the_cursor() {
    let frame = Frame::start("frame-resize-more-rows", 10);
    frame.assert_whole("the first draw");

    frame.resize(16);
    frame.assert_whole("10 -> 16 rows in one step");

    for rows in 17..=24 {
        frame.resize(rows);
    }
    frame.assert_whole("16 -> 24 rows in single-row steps");

    // A pane that gets shorter and then taller again, as a split and its
    // close do.
    frame.resize(12);
    frame.resize(24);
    frame.assert_whole("24 -> 12 -> 24 rows");
    frame.end();
}

#[test]
fn more_rows_leave_the_rows_above_a_shell_prompt_in_scrollback() {
    // 20 rows of older output, the command line, then a picture of 33 rows
    // on a screen of 12: the picture's first 21 rows are in scrollback,
    // below the command line.
    let frame = Frame::start_with("frame-resize-above-a-prompt", 12, 30, 20);
    frame.assert_whole("the first draw");

    // 40 rows hold the whole picture. The program clears the screen and
    // paints the picture from the top-left corner, so only the picture's
    // own rows may come back: an older row that came back would be erased.
    frame.resize(40);
    frame.assert_whole("12 -> 40 rows in one step");

    // Shorter than the picture again, then taller in single-row steps.
    frame.resize(16);
    frame.assert_whole("40 -> 16 rows");
    for rows in 17..=40 {
        frame.resize(rows);
    }
    frame.assert_whole("16 -> 40 rows in single-row steps");
    frame.end();
}

#[test]
fn a_frame_shorter_than_the_screen_stays_whole_through_a_resize() {
    // 63 rows of picture on a screen of 80: the picture starts at the top
    // and 17 rows below it are free.
    let frame = Frame::start("frame-resize-short-frame", 80);
    frame.assert_whole("the first draw");

    // The free rows go first, so nothing becomes history yet.
    frame.resize(70);
    frame.assert_whole("80 -> 70 rows");

    // Fewer rows than the picture has, then more again.
    frame.resize(40);
    frame.assert_whole("70 -> 40 rows");
    frame.resize(90);
    frame.assert_whole("40 -> 90 rows");
    frame.end();
}
