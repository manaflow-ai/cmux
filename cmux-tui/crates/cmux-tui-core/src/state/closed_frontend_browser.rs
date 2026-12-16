use serde_json::Value;

/// The frontend browser record a closed browser tab carries when the app
/// renders the page instead of the daemon.
pub(super) fn frontend_browser_record(
    tab: &Value,
) -> Option<crate::workspace_registry::FrontendBrowserRecord> {
    Some(crate::workspace_registry::FrontendBrowserRecord {
        engine: tab["engine"].as_str()?.to_string(),
        url: tab["url"].as_str().unwrap_or("about:blank").to_string(),
        title: None,
        favicon_url: None,
        profile_id: tab["browser_profile_id"].as_str().map(str::to_string),
        // The app that shows the reopened tab claims it.
        owner: None,
        machine: tab["machine"].as_str().map(str::to_string),
    })
}
