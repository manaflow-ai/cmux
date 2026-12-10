//! `browser.siteEngines` for tabs the daemon opens: the rule is cmux-config's
//! [`cmux_config::site_engines`], the one the app asks too (CmuxNextSettings
//! `BrowserSiteEngines`, through `site_engines.*`), so a tab an agent opens
//! gets the same engine as one the person opens.

use std::sync::Arc;

use serde_json::{Map, Value};

use crate::Mux;

/// The setting's dotted key.
pub(crate) const SITE_ENGINES_SETTING: &str = cmux_config::site_engines::KEY;

/// Hosts the app learned open in WebKit: a Chromium tab of theirs failed to
/// play protected (DRM) media, so the tab moved to WebKit and the host was
/// added here (CmuxNextBrowserTabs `BrowserDRMFallback`). The person sees and
/// removes them in Settings > Browser.
pub(crate) const LEARNED_WEBKIT_SITES_SETTING: &str = "browser.learnedWebKitSites";

/// The frontend engine tag (`cef`, `webkit`) the person's
/// `browser.siteEngines` and learned WebKit sites give `url`, `None` when no
/// rule matches.
pub(crate) fn site_engine_for(mux: &Arc<Mux>, url: &str) -> Option<&'static str> {
    let read = |key: &str| {
        let target = cmux_config::Target::Key(key.to_string());
        mux.with_settings(|state| state.get(&target).row.and_then(|row| row.value))
    };
    let rules =
        read(SITE_ENGINES_SETTING).and_then(|value| value.as_object().cloned()).unwrap_or_default();
    let learned = read(LEARNED_WEBKIT_SITES_SETTING)
        .and_then(|value| value.as_array().cloned())
        .unwrap_or_default();
    let learned: Vec<&str> = learned.iter().filter_map(Value::as_str).collect();
    site_engine(&with_learned(&rules, &learned), url)
}

/// `rules` plus each learned host on WebKit, the way the app merges them
/// (CmuxNextSettings `BrowserSiteEngines.learning`): a host a rule already
/// names, or one a rule sends to Chromium (the person's choice), is left as
/// the rules say.
pub(crate) fn with_learned(rules: &Map<String, Value>, learned: &[&str]) -> Map<String, Value> {
    let mut merged = cmux_config::site_engines::normalized(rules);
    for host in learned {
        let Some(pattern) = cmux_config::site_engines::normalize(host) else { continue };
        if merged.contains_key(&pattern) || pattern.contains('/') {
            continue;
        }
        if site_engine(&merged, &format!("https://{pattern}/")) == Some("cef") {
            continue;
        }
        merged.insert(pattern, Value::String("webkit".to_owned()));
    }
    merged
}

/// The frontend engine tag the most specific rule of `rules` gives `url`.
pub(crate) fn site_engine(rules: &Map<String, Value>, url: &str) -> Option<&'static str> {
    let parsed = url::Url::parse(url).ok()?;
    let engine = cmux_config::site_engines::engine(
        rules,
        parsed.scheme(),
        parsed.host_str()?,
        parsed.path(),
    )?;
    engine_tag(engine)
}

fn engine_tag(engine: &str) -> Option<&'static str> {
    match engine {
        "chromium" => Some("cef"),
        "webkit" => Some("webkit"),
        _ => None,
    }
}

#[cfg(test)]
#[path = "browser_site_engines_tests.rs"]
mod tests;
