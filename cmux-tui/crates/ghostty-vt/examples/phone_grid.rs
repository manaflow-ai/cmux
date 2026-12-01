//! The phone's terminal grid as the Mac's `render-state` shows a grid: the
//! iOS grid parity check (scripts/ci/cmux_next_pair_e2e.py `grid-parity`)
//! compares the two row by row.
//!
//! Input: a GHOSTSNP snapshot of the phone's Ghostty surface
//! (`ghostty_surface_encode_snapshot`, written by the app's DEBUG grid probe)
//! and the theme the phone's surface draws with (its default foreground,
//! background and palette). The snapshot carries the cells, their authored
//! colors and the program's color overrides; the theme is the phone's own
//! local policy, so it is applied here as the surface applies it.
//!
//! Output (stdout, one JSON object): `size {cols, rows}`, `default_fg`,
//! `default_bg` and `rows` of protocol-v7 runs with resolved RGB, the shape of
//! cmux-tui's `render-state` (spec/render.md).
//!
//! Usage: phone_grid SNAPSHOT [--fg RRGGBB] [--bg RRGGBB] [--palette I=RRGGBB,...]

use ghostty_vt::{Callbacks, RenderState, Rgb, StyledRun, Terminal, UnderlineStyle};

fn hex(value: &str) -> Option<Rgb> {
    let value = value.trim_start_matches('#');
    if value.len() != 6 {
        return None;
    }
    let n = u32::from_str_radix(value, 16).ok()?;
    Some(Rgb { r: (n >> 16) as u8, g: (n >> 8) as u8, b: n as u8 })
}

fn color(rgb: Option<Rgb>) -> String {
    rgb.map_or_else(|| "null".to_owned(), |c| format!("\"#{:02x}{:02x}{:02x}\"", c.r, c.g, c.b))
}

fn quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn run_json(run: &StyledRun) -> String {
    let mut out = format!(
        "{{\"text\":{},\"fg\":{},\"bg\":{},\"attrs\":{}",
        quote(&run.text),
        color(run.fg),
        color(run.bg),
        run.attrs
    );
    if let Some(style) = run.underline {
        let name = match style {
            UnderlineStyle::Single => "single",
            UnderlineStyle::Double => "double",
            UnderlineStyle::Curly => "curly",
            UnderlineStyle::Dotted => "dotted",
            UnderlineStyle::Dashed => "dashed",
        };
        out.push_str(&format!(",\"underline\":\"{name}\""));
    }
    if let Some(width) = run.width_hint {
        out.push_str(&format!(",\"width_hint\":{width}"));
    }
    out.push('}');
    out
}

fn main() {
    let mut args = std::env::args().skip(1);
    let Some(path) = args.next() else {
        eprintln!(
            "usage: phone_grid SNAPSHOT [--fg RRGGBB] [--bg RRGGBB] [--palette I=RRGGBB,...]"
        );
        std::process::exit(2);
    };
    let (mut fg, mut bg) = (None, None);
    let mut palette: [Option<Rgb>; 256] = [None; 256];
    while let Some(flag) = args.next() {
        let value = args.next().unwrap_or_default();
        match flag.as_str() {
            "--fg" => fg = hex(&value),
            "--bg" => bg = hex(&value),
            "--palette" => {
                for entry in value.split(',').filter(|e| !e.is_empty()) {
                    if let Some((index, rgb)) = entry.split_once('=')
                        && let (Ok(index), Some(rgb)) = (index.parse::<u8>(), hex(rgb))
                    {
                        palette[usize::from(index)] = Some(rgb);
                    }
                }
            }
            other => {
                eprintln!("phone_grid: unknown flag {other}");
                std::process::exit(2);
            }
        }
    }
    let snapshot = std::fs::read(&path).unwrap_or_else(|error| {
        eprintln!("phone_grid: cannot read {path}: {error}");
        std::process::exit(1);
    });
    let mut terminal = Terminal::restore_snapshot_ready(&snapshot, 1 << 20, Callbacks::default())
        .unwrap_or_else(|error| {
            eprintln!("phone_grid: not a GHOSTSNP READY snapshot ({error:?})");
            std::process::exit(1);
        });
    if palette.iter().any(Option::is_some) {
        terminal.set_default_palette(&palette);
    }
    terminal.set_default_colors(fg, bg, None);
    let mut state = RenderState::new().expect("render state");
    state.update(&mut terminal).expect("render state update");
    let frame = state.build_frame().expect("frame");
    let (cols, rows) = state.size();
    let (default_bg, default_fg) = state.default_colors();
    let body: Vec<String> = frame
        .runs()
        .iter()
        .enumerate()
        .map(|(row, runs)| {
            let runs: Vec<String> = runs.iter().map(run_json).collect();
            format!("{{\"row\":{row},\"runs\":[{}]}}", runs.join(","))
        })
        .collect();
    println!(
        "{{\"size\":{{\"cols\":{cols},\"rows\":{rows}}},\"default_fg\":{},\"default_bg\":{},\"rows\":[{}]}}",
        color(Some(default_fg)),
        color(Some(default_bg)),
        body.join(",")
    );
}
