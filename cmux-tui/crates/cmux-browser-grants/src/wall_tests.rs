use super::*;

const NOW: u64 = 1_800_000_000_000;

fn chip(workspace: Option<&str>) -> WallChip {
    WallChip {
        site: "github.com".into(),
        agent: "Claude".into(),
        session: "s-1".into(),
        workspace: workspace.map(str::to_owned),
        profile: "personal".into(),
        ..Default::default()
    }
}

#[test]
fn a_lease_refusal_is_a_wall_for_its_site() {
    let wall = sign_in_wall(WallSignal::LeaseRefused { url: "https://www.github.com/settings" });
    assert_eq!(wall.as_deref(), Some("github.com"));
}

#[test]
fn a_sign_in_page_is_a_wall() {
    for url in [
        "https://github.com/login",
        "https://www.figma.com/login?next=/files",
        "https://app.slack.com/sign-in",
        "https://accounts.google.com/v3/signin/identifier",
        "https://example.com/oauth/authorize?client_id=x",
    ] {
        assert!(
            sign_in_wall(WallSignal::Page { url, password_field: false }).is_some(),
            "{url} should be a wall"
        );
    }
    assert_eq!(
        sign_in_wall(WallSignal::Page {
            url: "https://accounts.google.com/x",
            password_field: false
        })
        .as_deref(),
        Some("google.com")
    );
}

#[test]
fn a_password_field_is_a_wall_anywhere() {
    let wall = sign_in_wall(WallSignal::Page {
        url: "https://news.ycombinator.com/item?id=1",
        password_field: true,
    });
    assert_eq!(wall.as_deref(), Some("ycombinator.com"));
}

#[test]
fn an_ordinary_page_is_no_wall() {
    for url in [
        "https://github.com/manaflow-ai/cmux",
        "https://en.wikipedia.org/wiki/Login",
        "https://docs.rs/auth-crate-name/latest",
        "https://identity.example.com/blog",
    ] {
        assert_eq!(sign_in_wall(WallSignal::Page { url, password_field: false }), None, "{url}");
    }
}

#[test]
fn a_page_that_is_no_site_is_no_wall() {
    for url in ["about:blank", "file:///Users/x/login.html", "not a url", "https://com/login"] {
        assert_eq!(sign_in_wall(WallSignal::LeaseRefused { url }), None, "{url}");
        assert_eq!(sign_in_wall(WallSignal::Page { url, password_field: true }), None, "{url}");
    }
}

#[test]
fn the_chip_says_lend_your_site_sign_in() {
    let chip = chip(Some("w-1"));
    assert_eq!(chip.title(), "Lend your github.com sign-in to Claude");
    assert_eq!(chip.text(), "Lend your github.com sign-in to Claude: Read, Read and act");
}

#[test]
fn the_chip_never_offers_commit() {
    assert!(CHIP_CHOICES.iter().all(|choice| choice.tier != Tier::Commit));
    for remember in [false, true] {
        assert!(chip(Some("w-1")).answer(Tier::Commit, remember, NOW).is_err());
    }
}

#[test]
fn one_click_is_a_session_lease_for_eight_hours() {
    for tier in [Tier::Read, Tier::Act] {
        let grant = chip(Some("w-1")).answer(tier, false, NOW).unwrap();
        assert_eq!(grant.scope, AgentScope::Session);
        assert_eq!(grant.holder, "s-1");
        assert_eq!(grant.site, "github.com");
        assert_eq!(grant.tier, tier);
        assert_eq!(grant.profile, "personal");
        assert_eq!(grant.expires_at_ms, NOW + DEFAULT_LEASE_MS);
        assert_eq!(grant.granted_via, "chip");
        // The 8 h bound D7.2 enforces on a session grant holds.
        assert_eq!(
            crate::expiry(grant.scope, grant.tier, NOW, Some(grant.expires_at_ms)),
            Ok(grant.expires_at_ms)
        );
    }
}

#[test]
fn remember_is_a_workspace_lease_for_read_and_act() {
    let chip = chip(Some("w-1"));
    assert!(chip.offers_remember());
    for tier in [Tier::Read, Tier::Act] {
        let grant = chip.answer(tier, true, NOW).unwrap();
        assert_eq!(grant.scope, AgentScope::Workspace);
        assert_eq!(grant.holder, "w-1");
        assert_eq!(grant.expires_at_ms, NOW + REMEMBER_LEASE_MS);
    }
}

#[test]
fn remember_needs_a_workspace() {
    let chip = chip(None);
    assert!(!chip.offers_remember());
    assert!(chip.answer(Tier::Read, true, NOW).is_err());
    assert!(chip.answer(Tier::Read, false, NOW).is_ok());
}

#[test]
fn a_session_is_asked_once_per_site() {
    let mut asks = WallAsks::default();
    assert!(asks.ask("s-1", "github.com"));
    assert!(!asks.ask("s-1", "github.com"));
    // The same site under another host is the same wall.
    assert!(!asks.ask("s-1", "gist.github.com"));
    assert!(asks.ask("s-1", "figma.com"));
    assert!(asks.ask("s-2", "github.com"));
}

#[test]
fn a_new_session_asks_again() {
    let mut asks = WallAsks::default();
    assert!(asks.ask("s-1", "github.com"));
    asks.end_session("s-1");
    assert!(asks.ask("s-1", "github.com"));
    assert!(!asks.ask("s-1", "github.com"));
}

#[test]
fn a_host_lease_refusal_names_its_page() {
    let none = "browser.click: https://github.com/login is blocked: github.com is not lent to this \
                session (no live browser grant on the person's profile)";
    assert_eq!(lease_refused_url(none), Some("https://github.com/login"));
    let read_only = "browser.type: https://www.figma.com/files is blocked: figma.com is lent to this \
                     session for read only; this needs a act grant";
    assert_eq!(lease_refused_url(read_only), Some("https://www.figma.com/files"));
    // Another refusal is no wall.
    assert_eq!(lease_refused_url("browser.goto: https://x.test is blocked: not a valid URL"), None);
    assert_eq!(
        lease_refused_url(
            "browser.goto: example.com is blocked: example.com is not lent to this session"
        ),
        None
    );
    assert_eq!(lease_refused_url("timed out"), None);
}
