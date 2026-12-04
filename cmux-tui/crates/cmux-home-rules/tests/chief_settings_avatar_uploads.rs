//! chief_settings.upload*: the cases `ChiefAvatarUploads` decided in Swift (keys, limits, newest, order).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chief_settings.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

#[test]
fn keys_are_one_folder_name() {
    assert_eq!(
        op("uploadKey", json!({"kind": "chief", "id": "agent_mux"})),
        json!("chief-agent%5Fmux")
    );
    assert_eq!(op("uploadKey", json!({"kind": "agent", "id": "sess-1"})), json!("agent-sess%2D1"));
    assert_eq!(
        op("uploadKey", json!({"kind": "chief", "id": "../agent_mux/.."})),
        json!("chief-%2E%2E%2Fagent%5Fmux%2F%2E%2E")
    );
    for key in ["chief-agent%5Fmux", "agent-sess%2D1", "chief-abc123"] {
        assert_eq!(op("uploadIsKey", json!({"key": key})), json!(true), "{key}");
    }
    for bad in
        ["", "chief-", "agent-", "other-x", "chief-../x", "chief-a/b", "chief-a b", "chief-é"]
    {
        assert_eq!(op("uploadIsKey", json!({"key": bad})), json!(false), "{bad}");
    }
}

fn limits(v: Value) -> Value {
    op("uploadLimits", v)
}

#[test]
fn limits_refuse_in_order() {
    let still = json!({"bytes": 1000, "readable": true, "width": 4000, "height": 3000});
    assert_eq!(limits(still), json!({"refusal": null, "stillPixels": 512}));
    assert_eq!(
        limits(json!({"bytes": 1000, "readable": true, "width": 100, "height": 40}))["stillPixels"],
        json!(100)
    );
    assert_eq!(limits(json!({"bytes": 0, "readable": true}))["refusal"], json!("unreadable"));
    assert_eq!(
        limits(json!({"bytes": 20 * 1024 * 1024 + 1, "readable": false}))["refusal"],
        json!("tooLarge")
    );
    assert_eq!(
        limits(json!({"bytes": 20 * 1024 * 1024, "readable": true, "width": 8192, "height": 1}))["refusal"],
        json!(null)
    );
    assert_eq!(limits(json!({"bytes": 5, "readable": false}))["refusal"], json!("unreadable"));
    assert_eq!(
        limits(json!({"bytes": 5, "readable": true, "width": 8193, "height": 1}))["refusal"],
        json!("tooManyPixels")
    );
}

#[test]
fn a_moving_gif_must_be_small() {
    let gif = |bytes: i64, side: i64, canvas: i64, frames: Value| {
        limits(json!({"bytes": bytes, "readable": true, "width": side, "height": side,
                      "animated": true, "canvasSide": canvas, "frameSides": frames}))["refusal"]
            .clone()
    };
    assert_eq!(gif(512 * 1024, 256, 256, json!([256, 100])), json!(null));
    assert_eq!(gif(512 * 1024 + 1, 64, 64, json!([64])), json!("gifTooLarge"));
    assert_eq!(gif(1000, 257, 256, json!([256])), json!("gifTooBig"));
    assert_eq!(gif(1000, 64, 257, json!([64])), json!("gifTooBig"));
    assert_eq!(gif(1000, 64, 64, json!([64, 257])), json!("gifTooBig"));
    assert_eq!(gif(1000, 64, 64, json!([64, null])), json!("gifTooBig"));
}

#[test]
fn the_newest_still_and_its_gif_are_taken() {
    let names = json!([
        "worn",
        "0000000000001-aaaaaaaa-still.png",
        "0000000000002-bbbbbbbb-still.png",
        "0000000000002-bbbbbbbb.gif",
        "0000000000001-aaaaaaaa.gif"
    ]);
    assert_eq!(
        op("uploadNewest", json!({"names": names})),
        json!({"still": "0000000000002-bbbbbbbb-still.png", "stamp": "0000000000002-bbbbbbbb",
               "gif": "0000000000002-bbbbbbbb.gif"})
    );
    assert_eq!(
        op("uploadNewest", json!({"names": ["0000000000001-a-still.png", "0000000000002-b.gif"]}))
            ["gif"],
        json!(null)
    );
    assert_eq!(op("uploadNewest", json!({"names": ["worn"]})), json!(null));
    assert_eq!(op("uploadNewest", json!({})), json!(null));
}

#[test]
fn stamps_sort_by_time() {
    assert_eq!(
        op(
            "uploadStamp",
            json!({"milliseconds": 1_700_000_000_123_i64, "suffix": "ABCDEF12-3456"})
        ),
        json!("1700000000123-abcdef12")
    );
    assert_eq!(
        op("uploadStamp", json!({"milliseconds": 42, "suffix": "ab"})),
        json!("0000000000042-ab")
    );
}

#[test]
fn a_later_intent_wins() {
    let p = |v: Value| op("uploadPublish", v);
    assert_eq!(
        p(json!({"generation": 3, "wornOver": "orb"})),
        json!({"publish": true, "wornOver": "orb"})
    );
    assert_eq!(
        p(json!({"generation": 3, "removedAt": 4, "wornOver": "orb"}))["publish"],
        json!(false)
    );
    assert_eq!(p(json!({"generation": 3, "removedAt": 3}))["publish"], json!(false));
    assert_eq!(p(json!({"generation": 3, "removedAt": 2}))["publish"], json!(true));
    let pick = |generation: i64, mascot: Value| {
        p(json!({"generation": 3, "wornOver": "orb", "pick": {"generation": generation, "mascot": mascot}}))
            ["wornOver"]
            .clone()
    };
    assert_eq!(pick(5, json!("cat")), json!("cat"));
    assert_eq!(pick(5, json!(null)), json!(null));
    assert_eq!(pick(2, json!("cat")), json!("orb"));
}
