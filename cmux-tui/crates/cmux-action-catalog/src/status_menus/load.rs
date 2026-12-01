//! The compact load beside the menu bar icon (`app.menuBarLoad`, off by default): this Mac's
//! processor and memory use as two whole percents, `42% CPU · 71% Mem`, read from numbers the app
//! already samples (no process is started for them).
//!
//! A sample as the app sends it (op `menu_bar_load_title`): `{"load1", "cores",
//! "availableRAM"?}`: the 1-minute load average, the cores it is judged against, and the share of
//! memory available (0 to 1). The reply: `{"title": "42% CPU · 71% Mem"}`, or `{}` when the sample
//! says nothing.

use serde_json::{Value, json};

use super::Strings;

/// The processor's use: the 1-minute load against the cores, a percent (it passes 100 when work
/// waits for a core), at most 999 so the item keeps its width.
pub fn cpu_percent(load1: f64, cores: f64) -> Option<u32> {
    (load1.is_finite() && cores.is_finite() && cores > 0.0 && load1 >= 0.0)
        .then(|| (load1 / cores * 100.0).round().min(999.0) as u32)
}

/// The memory in use, a percent, from the share available.
pub fn memory_percent(available: f64) -> Option<u32> {
    (available.is_finite() && (0.0..=1.0).contains(&available))
        .then(|| ((1.0 - available) * 100.0).round() as u32)
}

/// The item's text for `sample`, None when it holds neither number.
pub fn load_title(sample: &Value, strings: &Strings) -> Option<String> {
    let number = |key: &str| sample.get(key).and_then(Value::as_f64);
    let cpu =
        number("load1").zip(number("cores")).and_then(|(load, cores)| cpu_percent(load, cores));
    let memory = number("availableRAM").and_then(memory_percent);
    let parts: Vec<String> = [
        cpu.map(|cpu| strings.filled("menu.menuBar.load.cpu", "%@ CPU", &[&format!("{cpu}%")])),
        memory.map(|memory| {
            strings.filled("menu.menuBar.load.memory", "%@ Mem", &[&format!("{memory}%")])
        }),
    ]
    .into_iter()
    .flatten()
    .collect();
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// The reply to op `menu_bar_load_title` (`sample`, `locale`).
pub fn load_reply(request: &Value) -> Value {
    let strings = Strings::new(request.get("locale").and_then(Value::as_str).unwrap_or(""));
    match load_title(request.get("sample").unwrap_or(&Value::Null), &strings) {
        Some(title) => json!({ "title": title }),
        None => json!({}),
    }
}
