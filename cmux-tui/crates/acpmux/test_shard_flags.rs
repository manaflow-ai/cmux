//! Compile-time test selection shared by build.rs and its small unit tests.

pub(crate) const SHARDS: [&str; 5] = ["hub", "server", "cli", "rest", "harness"];

/// Expand caller selections to cfg names. Keep the historical rest selection
/// inclusive; only an explicit rest_core or harness request narrows it.
pub(crate) fn enabled_shards(chosen: Option<&str>) -> Result<Vec<&'static str>, String> {
    let Some(chosen) = chosen.filter(|value| !value.trim().is_empty()) else {
        return Ok(SHARDS.to_vec());
    };
    let mut enabled = Vec::new();
    for name in chosen.split(',').map(str::trim).filter(|name| !name.is_empty()) {
        let flags: &[&str] = match name {
            "none" => &[],
            "hub" => &["hub"],
            "server" => &["server"],
            "cli" => &["cli"],
            "rest" => &["rest", "harness"],
            "rest_core" => &["rest"],
            "harness" => &["harness"],
            other => return Err(format!("unknown selection {other:?}")),
        };
        enabled.extend_from_slice(flags);
    }
    Ok(SHARDS.into_iter().filter(|flag| enabled.contains(flag)).collect())
}

#[cfg(test)]
mod tests {
    use super::{SHARDS, enabled_shards};

    #[test]
    fn default_and_legacy_selections_preserve_coverage() {
        assert_eq!(enabled_shards(None), Ok(SHARDS.to_vec()));
        assert_eq!(enabled_shards(Some("  ")), Ok(SHARDS.to_vec()));
        assert_eq!(enabled_shards(Some("rest")), Ok(vec!["rest", "harness"]));
        assert_eq!(enabled_shards(Some("hub,server,cli,rest")), Ok(SHARDS.to_vec()));
    }

    #[test]
    fn explicit_fine_shards_are_disjoint_and_reconstruct_rest() {
        assert_eq!(enabled_shards(Some("rest_core")), Ok(vec!["rest"]));
        assert_eq!(enabled_shards(Some("harness")), Ok(vec!["harness"]));
        assert_eq!(enabled_shards(Some("rest_core,harness")), enabled_shards(Some("rest")));
    }

    #[test]
    fn duplicate_and_empty_selections_have_stable_flags() {
        assert_eq!(enabled_shards(Some(" none, hub, hub, rest_core, ")), Ok(vec!["hub", "rest"]));
        assert_eq!(enabled_shards(Some("none")), Ok(Vec::new()));
        assert!(enabled_shards(Some("unknown")).is_err());
    }
}
