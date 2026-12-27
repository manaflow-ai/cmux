/// [`super::usage_limit_reached`] directly over a compact JSON payload without allocating a `Value` tree.
pub fn usage_limit_reached_compact(
    limits: Option<&crate::store::CompactJson>,
    now_secs: i64,
) -> bool {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct LimitWindow {
        used_percent: Option<f64>,
        resets_at: Option<i64>,
    }
    #[derive(serde::Deserialize)]
    struct LimitsPayload {
        #[serde(default)]
        windows: Vec<LimitWindow>,
    }
    let Some(limits) = limits else { return false };
    let Ok(parsed) = serde_json::from_str::<LimitsPayload>(limits.as_str()) else { return false };
    parsed.windows.iter().any(|w| {
        w.used_percent.is_some_and(|u| u >= 100.0) && w.resets_at.is_none_or(|at| at > now_secs)
    })
}
