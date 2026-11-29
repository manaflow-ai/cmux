//! Seeded secrets on the wire (cmux_egress::capture) through [`OAuth::http`]: a Copilot token
//! rides only in the authorization header to api.github.com, and a Grok refresh token only in
//! the revoke form body to auth.x.ai; the access token beside it is never sent. tests/egress_seeded.json
//! names this test for `acpmux::subscriptions::oauth`.

use super::{Endpoints, OAuth};

#[tokio::test]
async fn seeded_tokens_ride_only_to_the_provider_that_issued_them() {
    cmux_egress::capture::install().unwrap();
    let oauth = OAuth::new(Endpoints::default());

    let copilot = "gho_SEEDoauthCopilotToken-4b1e";
    let _ = oauth.copilot_endpoint(copilot).await;
    assert_eq!(
        cmux_egress::capture::leaks(copilot),
        ["api.github.com GET /copilot_internal/user: header authorization"],
    );

    let access = "SEEDoauthGrokAccess-17cd";
    let refresh = "SEEDoauthGrokRefresh-9a2f";
    let record: super::super::Record = serde_json::from_value(serde_json::json!({
        "access_token": access,
        "refresh_token": refresh,
        "expires_at": 0,
    }))
    .unwrap();
    oauth.revoke_grok(&record).await;
    assert_eq!(cmux_egress::capture::leaks(refresh), ["auth.x.ai POST /oauth2/revoke: body"]);
    assert_eq!(cmux_egress::capture::leaks(access), Vec::<String>::new());
}
