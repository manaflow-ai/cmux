//! Re-export shim for `acpmux_session::write_journal` plus `acpmux::config::Config` round-trip test.

pub use acpmux_session::write_journal::*;

#[cfg(all(test, acpmux_tests_rest))]
mod config_tests {
    #[test]
    fn the_flag_is_off_by_default_and_round_trips() {
        let config = crate::config::Config::default();
        assert!(!config.write_journal.enabled);
        let mut value = serde_json::to_value(&config).unwrap();
        assert!(value.get("writeJournal").is_none());
        value["writeJournal"] = serde_json::json!({"enabled": true});
        let on: crate::config::Config = serde_json::from_value(value).unwrap();
        assert!(on.write_journal.enabled);
        let mut off = serde_json::to_value(&config).unwrap();
        off["writeJournal"] = serde_json::json!({});
        let off: crate::config::Config = serde_json::from_value(off).unwrap();
        assert!(!off.write_journal.enabled);
    }
}
