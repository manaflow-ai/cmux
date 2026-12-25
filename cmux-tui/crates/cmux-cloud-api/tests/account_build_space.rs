//! A dev build's process (`CMUX_BUILD_SPACE=dev:<slug>`): `owner.account` carries the build's
//! `x-cmux-build-space`, as the app's Swift request did (`X-Cmux-Build-Space: dev:cloud-v2-inf16`).
//! Its own test binary: the process's space is set once, before any client reads it.

use cmux_build_space::testing::{Heads, space};
use cmux_cloud_api::{Auth, Request, perform};
use serde_json::json;
use zeroize::Zeroizing;

#[tokio::test]
async fn an_account_call_of_a_dev_build_carries_its_build_space() {
    assert!(cmux_build_space::init_process(Ok(Some(space("cloud-v2-inf16")))));
    let heads = Heads::start().await.unwrap();
    let request = Request {
        call: "owner.account".into(),
        api: heads.base_url.clone(),
        auth: Auth::Owner,
        credential: "access".into(),
        refresh: None,
        team: Some("team_1".into()),
        app_version: Some("cmux-next".into()),
        local_only: false,
        cloud_backend: None,
        args: json!({ "method": "GET", "path": "v1/model-route/inference" })
            .as_object()
            .cloned()
            .unwrap(),
    };
    let answer = perform(&request, Zeroizing::new(Vec::new())).await.unwrap();
    assert_eq!(answer, json!({ "status": 200, "body": "{}" }));
    heads.wait_for(1).await;
    assert_eq!(heads.spaces(), [Some("dev:cloud-v2-inf16".to_owned())], "{:?}", heads.all());
}
