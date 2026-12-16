//! A program that keeps one picture on the primary screen, lays it out for
//! the width it reads and repaints every visible row after a resize (an
//! inline renderer: an agent's terminal UI) keeps every row once through a
//! change of the column count.
//!
//! Before, each narrower width wrapped the wide rows on the screen (a table
//! border, a rule) onto a second row, so the picture's top rows became
//! history, and the repaint showed them again: a divider drag left one more
//! copy of those rows in scrollback per width step (a turn of 152 rows grew
//! to 481 over twelve steps of four columns in an isolated daemon). The
//! terminal now keeps each row of such a frame as one row through a column
//! change, once the program showed that it repaints from the top row. The
//! tests run the real program in the daemon's PTY and read the daemon's
//! terminal, scrollback first.

use super::*;

/// The program, in sh. Its picture is `$1` numbered rows, each above a rule
/// as wide as the screen, two status rows and the blank row its last line
/// feed moves to. The cursor waits three rows above that row, so two rows
/// with text are below it. On a new size it
/// clears each visible row and paints the last rows of the picture, laid out
/// for the new width, from the top-left corner, in one synchronized update.
/// SIGWINCH ends its wait; the size is read again after each wait, so a
/// missed signal costs 0.2 s and not the test. The title names the size of
/// the last finished paint.
const PROGRAM: &str = r#"
lines=$1
total=$((lines * 2 + 3))
size() {
  set -- $(stty size)
  rows=$1
  cols=$2
  rule=''
  i=0
  while [ "$i" -lt "$cols" ]; do rule="$rule-"; i=$((i + 1)); done
}
row() {
  if [ "$1" -eq "$((lines * 2))" ]; then printf 'status a'
  elif [ "$1" -eq "$((lines * 2 + 1))" ]; then printf 'status b'
  elif [ "$1" -gt "$((lines * 2))" ]; then :
  elif [ "$(($1 % 2))" -eq 0 ]; then printf 'line %d' "$(($1 / 2 + 1))"
  else printf '%s' "$rule"
  fi
}
paint() {
  i=$1
  while [ "$i" -lt "$total" ]; do
    if [ "$i" -gt "$1" ]; then printf '\r\n'; fi
    row "$i"
    i=$((i + 1))
  done
  printf '\033[3A\r'
}
repaint() {
  printf '\033[?2026h\033[H'
  i=0
  while [ "$i" -lt "$rows" ]; do printf '\033[2K\033[1B'; i=$((i + 1)); done
  printf '\033[H'
  count=$rows
  if [ "$count" -gt "$total" ]; then count=$total; fi
  paint "$((total - count))"
  printf '\033[?2026l'
}
trap : WINCH
size
paint 0
printf '\033]2;painted at %dx%d\007' "$cols" "$rows"
while :; do
  sleep 0.2 &
  wait $!
  was="$cols $rows"
  size
  if [ "$cols $rows" != "$was" ]; then
    repaint
    printf '\033]2;painted at %dx%d\007' "$cols" "$rows"
  fi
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
}

impl Frame {
    fn start(session: &str, cols: u16, rows: u16, lines: usize) -> Self {
        // A real PTY and a real process: `Mux::new_for_test` runs no program.
        let command = ["/bin/sh", "-c", PROGRAM, "sh", &lines.to_string()];
        let mux = Mux::new(
            session,
            SurfaceOptions {
                command: Some(command.iter().map(|part| part.to_string()).collect()),
                scrollback: 10_000_000,
                ..SurfaceOptions::default()
            },
        );
        let surface = mux.new_workspace(None, Some((cols, rows))).unwrap();
        let (writer, _outbound) = captured_writer();
        let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
        let frame = Self { mux, surface, client, writer, lines };
        frame.wait_painted(cols, rows);
        frame
    }

    /// Waits until the program finished a paint at this size.
    fn wait_painted(&self, cols: u16, rows: u16) {
        let want = format!("painted at {cols}x{rows}");
        let deadline = Instant::now() + Duration::from_secs(30);
        while self.surface.title() != want {
            assert!(
                Instant::now() < deadline,
                "the program never painted at {cols}x{rows}; title {:?}, screen:\n{}",
                self.surface.title(),
                self.text()
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// `resize-surface` to this size, then the program's repaint.
    fn resize(&self, cols: u16, rows: u16) {
        let request = json!({
            "cmd": "resize-surface", "surface": self.surface.id, "cols": cols, "rows": rows,
        });
        handle_command(&self.mux, self.client, command(request), &self.writer).unwrap();
        self.wait_painted(cols, rows);
    }

    /// The daemon's terminal as plain rows, scrollback first.
    fn text(&self) -> String {
        self.surface.with_terminal(|terminal| terminal.plain_text()).unwrap().unwrap()
    }

    /// Scrollback and screen hold each numbered row and each status row
    /// once, in order, and a rule (or the end of one that wrapped) below
    /// each numbered row. The width of a rule is not compared: the ones in
    /// scrollback keep the width they were drawn at and rewrap.
    fn assert_whole(&self, what: &str) {
        let text = self.text();
        let rows: Vec<&str> = text.lines().map(str::trim_end).collect();
        for (at, row) in rows.iter().enumerate() {
            if row.starts_with("line ") {
                let below = rows.get(at + 1).copied().unwrap_or_default();
                assert!(
                    !below.is_empty() && below.chars().all(|c| c == '-'),
                    "{what}: no rule below {row:?}, but {below:?}.\n{text}"
                );
            }
        }
        let got: Vec<&str> = text
            .lines()
            .map(str::trim_end)
            .filter(|row| row.starts_with("line ") || row.starts_with("status "))
            .collect();
        let mut want: Vec<String> = (1..=self.lines).map(|line| format!("line {line}")).collect();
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
fn fewer_columns_keep_every_row_of_a_frame_the_program_repaints() {
    let frame = Frame::start("frame-resize-fewer-cols", 80, 20, 40);
    frame.assert_whole("the first draw");

    // The program's answer to a first resize shows the terminal that it
    // repaints from the top row.
    frame.resize(80, 19);
    frame.assert_whole("80x20 -> 80x19");

    // Narrower by one column, then in steps of two, as a divider drag sends
    // them; the program answers each. Every rule on the screen is too wide for the
    // next width.
    for cols in (60..80).rev().step_by(2) {
        frame.resize(cols, 19);
        frame.assert_whole(&format!("-> {cols}x19"));
    }
    frame.end();
}

#[test]
fn a_frame_the_program_repaints_stays_whole_through_wider_and_mixed_resizes() {
    let frame = Frame::start("frame-resize-mixed-cols", 60, 16, 40);
    frame.resize(60, 15);
    frame.assert_whole("60x16 -> 60x15");

    // Narrower, then wider past the first width.
    frame.resize(48, 15);
    frame.assert_whole("-> 48x15");
    for cols in [56, 64, 72] {
        frame.resize(cols, 15);
    }
    frame.assert_whole("48x15 -> 72x15 in steps");

    // Both counts in one resize, as a split and its close send them.
    frame.resize(50, 9);
    frame.assert_whole("-> 50x9");
    frame.resize(72, 22);
    frame.assert_whole("-> 72x22");
    frame.resize(44, 12);
    frame.assert_whole("-> 44x12");
    frame.end();
}
