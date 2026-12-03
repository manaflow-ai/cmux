//! Which server the phone reads its sealed session cache from (RFD 0142 R2): the cmux service
//! (Cloudflare, `mobile-api.cmux.dev`), or one of our own hosts that runs the same cache
//! (cmux-platform `src/session-cache`) nearer the person.
//!
//! Swift times a few unauthenticated pings to each (`GET /v1/relay-cache/ping` on our host,
//! `GET /v1/health` on the service) and asks [`relay_cache_route`] which to use. Our host wins
//! only when it answered at least [`MIN_ANSWERS`] pings and its median round trip beats the
//! service's by [`MARGIN_MS`]; anything else (no answers, a tie, a slower host) keeps the
//! service, so the override can only make a read faster. The app asks only when the override is
//! set (`cmuxMobile.settings.relayCacheServer`, empty by default) and relay catch-up is on.

/// Pings our host must answer before it can be chosen: one lucky answer is not a route.
pub const MIN_ANSWERS: usize = 2;
/// How much faster our host's median must be: within this the two are a tie, and the
/// service (which every Mac publishes to by default) is kept.
pub const MARGIN_MS: f64 = 5.0;

/// Where the cache is read from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RelayCacheRoute {
    /// The cmux service (Cloudflare).
    Service,
    /// The override host.
    Own,
}

fn median(samples: &[f64]) -> Option<f64> {
    let mut answered: Vec<f64> = samples.iter().copied().filter(|ms| ms.is_finite() && *ms >= 0.0).collect();
    if answered.is_empty() {
        return None;
    }
    answered.sort_by(f64::total_cmp);
    let mid = answered.len() / 2;
    Some(if answered.len() % 2 == 0 { (answered[mid - 1] + answered[mid]) / 2.0 } else { answered[mid] })
}

/// The route for these ping round trips (milliseconds; a failed ping is left out or sent as a
/// negative or non-finite value).
#[uniffi::export]
pub fn relay_cache_route(own_ms: Vec<f64>, service_ms: Vec<f64>) -> RelayCacheRoute {
    let answered = own_ms.iter().filter(|ms| ms.is_finite() && **ms >= 0.0).count();
    let Some(own) = median(&own_ms).filter(|_| answered >= MIN_ANSWERS) else {
        return RelayCacheRoute::Service;
    };
    match median(&service_ms) {
        // The service did not answer at all: our host is the only one that did.
        None => RelayCacheRoute::Own,
        Some(service) if own + MARGIN_MS < service => RelayCacheRoute::Own,
        Some(_) => RelayCacheRoute::Service,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_nearer_host_wins_by_its_median() {
        // Leo's Mac, 2026-11-30: ovh-1 about 35 ms, the service 79 ms or more (BOS).
        assert_eq!(relay_cache_route(vec![34.0, 36.0, 120.0], vec![79.0, 90.0, 349.0]), RelayCacheRoute::Own);
    }

    #[test]
    fn a_slower_or_tied_host_keeps_the_service() {
        assert_eq!(
            relay_cache_route(vec![60.0, 61.0, 62.0], vec![30.0, 31.0, 32.0]),
            RelayCacheRoute::Service
        );
        assert_eq!(
            relay_cache_route(vec![30.0, 31.0, 32.0], vec![33.0, 34.0, 35.0]),
            RelayCacheRoute::Service
        );
    }

    #[test]
    fn a_host_that_barely_answered_keeps_the_service() {
        assert_eq!(relay_cache_route(vec![], vec![80.0]), RelayCacheRoute::Service);
        assert_eq!(relay_cache_route(vec![5.0, -1.0, f64::NAN], vec![80.0]), RelayCacheRoute::Service);
    }

    #[test]
    fn a_silent_service_leaves_the_host_that_answered() {
        assert_eq!(relay_cache_route(vec![20.0, 22.0], vec![-1.0, -1.0]), RelayCacheRoute::Own);
    }
}
