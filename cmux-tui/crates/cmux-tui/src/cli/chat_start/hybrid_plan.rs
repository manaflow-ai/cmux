//! The plan a hybrid start decides by and `cmux billing status` shows: `cloud.plan.get` for the team
//! this Mac's Cloud machines are in, and its cache.

use std::path::PathBuf;
use std::time::Duration;

use cmux_cloud_start_core::hybrid;
use serde_json::{Value, json};

use super::super::super::auth_token::machines_app_token;
use super::super::super::{GlobalArgs, Platform};

/// The plan's read on the start path (`billing.status`, a network call in the app).
// timeout: a start waits no longer than this for its plan; past it it goes on as a Cloud one.
const PLAN_TIMEOUT: Duration = Duration::from_secs(5);
/// How old a cached plan that grants the hybrid start may be and still decide it. The driver reads
/// the plan again after each start, so this bounds only a plan that changed with no start since.
const PLAN_CACHE_AGE: Duration = Duration::from_secs(7 * 24 * 60 * 60);

/// The plan id in a `cloud.plan.get` answer (`/v1/read` answers `{value}`; the plan is its
/// `plan_id`): `plan_id`, `planId` or `id`, at the top, under `value` or under `plan`, or `plan`
/// itself as text.
pub(in crate::cli) fn plan_of(answer: &Value) -> Option<String> {
    let answer = answer.get("value").filter(|value| value.is_object()).unwrap_or(answer);
    let inner = answer.get("plan");
    [answer, inner.unwrap_or(&Value::Null)]
        .iter()
        .flat_map(|value| [value.get("plan_id"), value.get("planId"), value.get("id")])
        .flatten()
        .chain(inner.filter(|plan| plan.is_string()))
        .find_map(Value::as_str)
        .map(str::to_owned)
}

/// The plan a Cloud start here runs on: `cloud.plan.get` (from its billing owner), read for the
/// team this Mac's Cloud machines are in. None when either read fails: the start stays the Cloud
/// one.
pub(super) fn read_plan(global: &GlobalArgs) -> Option<String> {
    plan_of(&read_plan_answer(global)?)
}

/// The raw `cloud.plan.get` answer for the team this Mac's Cloud machines are in (also what
/// `cmux billing status` shows as the Cloud plan). Never the app's current team: with a team of
/// no plan picked, a person who pays read as having none (#79444, #78496). None when the token or
/// the read fails.
pub(in crate::cli) fn read_plan_answer(global: &GlobalArgs) -> Option<Value> {
    let token = machines_app_token(global).ok()?;
    let platform = Platform::new(token.api_origin, token.token.to_string(), PLAN_TIMEOUT)
        .ok()?
        .with_team(Some(token.team));
    platform.post("/v1/read", json!({"op": "cloud.plan.get", "params": {}})).ok()
}

/// The plan cache: the last plan `cloud.plan.get` answered and when (`{plan, read_at_ms}`, Unix
/// milliseconds), so a start decides with no network read in front of the chat.
fn plan_cache() -> Result<PathBuf, String> {
    Ok(super::root()?.join("plan.json"))
}

pub(super) fn unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
}

/// The cached plan when it grants the hybrid start and is fresh at `now_ms`. A cached plan that
/// does not grant it decides nothing: the start reads the plan again (a plan just bought counts).
pub(super) fn cached_plan(cache: &Value, now_ms: u64) -> Option<String> {
    let read_at = cache.get("read_at_ms").and_then(Value::as_u64)?;
    let fresh = now_ms.saturating_sub(read_at) <= PLAN_CACHE_AGE.as_millis() as u64;
    let plan = cache.get("plan").and_then(Value::as_str)?;
    (fresh && read_at <= now_ms && hybrid::PLANS.contains(&plan)).then(|| plan.to_owned())
}

pub(super) fn read_cached_plan() -> Option<String> {
    let text = std::fs::read_to_string(plan_cache().ok()?).ok()?;
    cached_plan(&serde_json::from_str(&text).ok()?, unix_ms())
}

/// Reads the plan and keeps it in the cache (written whole, then renamed). None: unread.
pub(super) fn refresh_plan(global: &GlobalArgs) -> Option<String> {
    let plan = read_plan(global)?;
    if let Ok(path) = plan_cache() {
        let line = json!({"plan": plan, "read_at_ms": unix_ms()}).to_string();
        let staged = path.with_extension(format!("json.{}", std::process::id()));
        let wrote = path.parent().is_some_and(|parent| std::fs::create_dir_all(parent).is_ok())
            && std::fs::write(&staged, line).is_ok();
        if !wrote || std::fs::rename(&staged, &path).is_err() {
            let _ = std::fs::remove_file(&staged);
        }
    }
    Some(plan)
}
