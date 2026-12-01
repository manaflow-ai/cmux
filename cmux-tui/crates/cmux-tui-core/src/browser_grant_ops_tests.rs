use super::*;
use crate::resource::ResourceOperation;

const NOW: u64 = 1_800_000_000_000;

fn grant(id: &str, site: &str, expires_at: u64, revoked_at: Option<u64>) -> BrowserGrant {
    BrowserGrant {
        id: id.into(),
        profile_id: "default".into(),
        agent_scope: "session",
        holder: format!("session-{id}"),
        site: site.into(),
        tier: "read",
        expires_at,
        revoked_at,
        ..Default::default()
    }
}

#[test]
fn rows_are_the_live_leases_ending_first_on_top() {
    let rows = live_rows(
        vec![
            grant("late", "github.com", NOW + 60_000, None),
            grant("revoked", "github.com", NOW + 60_000, Some(NOW - 5)),
            grant("expired", "github.com", NOW, None),
            grant("soon", "github.com", NOW + 1_000, None),
        ],
        NOW,
    );
    let ids: Vec<&str> = rows.iter().map(|row| row["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["soon", "late"]);
    assert_eq!(rows[0]["expires_in_ms"], "1000");
    assert_eq!(rows[0]["expires_at"], (NOW + 1_000).to_string());
    assert_eq!(rows[1]["holder"], "session-late");
    assert_eq!(rows[1]["tier"], "read");
}

#[test]
fn the_ops_have_their_wire_names_and_owner() {
    assert_eq!(ResourceOperation::BrowserGrantList.wire_name(), "browser.grant.list");
    assert_eq!(ResourceOperation::BrowserGrantRevoke.wire_name(), "browser.grant.revoke");
    assert!(handles(ResourceOperation::BrowserGrantList));
    assert!(handles(ResourceOperation::BrowserGrantRevoke));
    assert!(!handles(ResourceOperation::BrowserProfileList));
    assert_eq!(SITE_DEFAULT, "ask");
}
