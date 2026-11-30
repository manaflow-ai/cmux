//! A side-framed work fills its window with the painting alone when no
//! `appearance.backgroundPlacement` places it (Leo's NIGHTLY read-back: van Gogh's
//! Sunflowers filled only the right half of the window). The app lays this out on each
//! resize with a mirror of `cmux_config::backdrop_work_fill` (Swift `BackdropWorkFill`);
//! `fixtures/backdrop-work-fill-cases.json` is the table it checks, written from the Rust
//! math here.

use cmux_config::backdrop_placement::{Rect, Size};
use cmux_config::backdrop_work_fill::{WHOLE, drawn_rect, layer_contents_rect, shown};
use serde_json::{Value, json};

const FIXTURE: &str = "tests/fixtures/backdrop-work-fill-cases.json";

fn round(v: f64) -> f64 {
    (v * 1e6).round() / 1e6
}

fn rect(r: Rect) -> Value {
    json!([round(r.x), round(r.y), round(r.width), round(r.height)])
}

/// The shared cases: the work (unit, top-left), the picture size, the view size.
fn cases() -> Vec<(Rect, Size, Size)> {
    let size = |width, height| Size { width, height };
    let unit = |x, y, width, height| Rect { x, y, width, height };
    let mut out = Vec::new();
    for work in
        [WHOLE, unit(0.55, 0.0, 0.45, 1.0), unit(0.344, 0.0, 0.656, 1.0), unit(0.2, 0.1, 0.6, 0.5)]
    {
        for image in [size(1600.0, 1000.0), size(800.0, 1200.0)] {
            for view in
                [size(1600.0, 1000.0), size(2400.0, 800.0), size(600.0, 1200.0), size(400.0, 400.0)]
            {
                out.push((work, image, view));
            }
        }
    }
    // No area: the work shows as itself and nothing is drawn.
    out.push((unit(0.5, 0.0, 0.0, 1.0), size(1600.0, 1000.0), size(400.0, 400.0)));
    out.push((unit(0.5, 0.0, 0.5, 1.0), size(1600.0, 1000.0), size(400.0, 0.0)));
    out.push((unit(0.5, 0.0, 0.5, 1.0), size(0.0, 1000.0), size(400.0, 400.0)));
    out
}

fn table() -> Value {
    let rows: Vec<Value> = cases()
        .into_iter()
        .map(|(work, image, view)| {
            json!({
                "work": rect(work),
                "image": [image.width, image.height],
                "view": [view.width, view.height],
                "contentsRect": rect(layer_contents_rect(work)),
                "shown": rect(shown(work, image, view)),
                "drawn": drawn_rect(work, image, view).map(rect),
            })
        })
        .collect();
    json!({
        "about": "Written by cmux-config tests/background_work_fill.rs (CMUX_UPDATE_FIXTURES=1); Swift BackdropWorkFillTests checks its mirror against it. work, shown: unit rects of the picture, top-left origin; contentsRect: the art layer's contentsRect (bottom-left unit space); drawn: where the whole picture is drawn in the view, points, top-left origin (null: nothing drawn).",
        "cases": rows,
    })
}

#[test]
fn the_shared_work_fill_table_is_the_rust_math() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(FIXTURE);
    let want = serde_json::to_string_pretty(&table()).expect("table serializes") + "\n";
    if std::env::var_os("CMUX_UPDATE_FIXTURES").is_some() {
        std::fs::create_dir_all(path.parent().expect("fixture dir")).expect("fixture dir");
        std::fs::write(&path, &want).expect("fixture written");
    }
    let have = std::fs::read_to_string(&path).unwrap_or_default();
    assert_eq!(
        have, want,
        "run CMUX_UPDATE_FIXTURES=1 cargo test -p cmux-config --test background_work_fill"
    );
}
