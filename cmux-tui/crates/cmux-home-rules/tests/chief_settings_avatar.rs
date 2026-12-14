//! chief_settings.avatarShown: what `HomeChiefFiles.headerAvatar` and `tileAvatar` show for a
//! profile.json's `avatar`, from the cases those functions decided in Swift.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn shown(profile: Value) -> Value {
    call("chief_settings.avatarShown", &json!({ "profile": profile }))
        .unwrap_or_else(|error| panic!("avatarShown: {error:?}"))
}

#[test]
fn no_avatar_shows_nothing() {
    for profile in [
        json!({}),
        json!({ "avatar": "" }),
        json!({ "avatar": 3 }),
        json!({ "avatar": null }),
        json!({ "avatar": ["cat.png"] }),
        json!(null),
        json!("cat.png"),
    ] {
        assert_eq!(shown(profile.clone()), json!({ "kind": "none" }), "{profile}");
    }
}

#[test]
fn a_picture_file_name_shows_the_picture() {
    for avatar in ["cat.png", "Cat.PNG", "me.jpeg", "me.jpg", "loop.gif", "a.webp", "photo.heic"] {
        assert_eq!(
            shown(json!({ "avatar": avatar, "name": "Chief" })),
            json!({ "kind": "picture", "file": avatar }),
            "{avatar}"
        );
    }
}

#[test]
fn anything_else_shows_as_text() {
    // A path is never a picture beside profile.json; other extensions and emoji are text.
    for avatar in ["🐱", "CH", "pics/cat.png", "/tmp/cat.png", "notes.txt", "png"] {
        assert_eq!(
            shown(json!({ "avatar": avatar })),
            json!({ "kind": "text", "text": avatar }),
            "{avatar}"
        );
    }
}

#[test]
fn a_request_without_a_profile_shows_nothing() {
    let reply = call("chief_settings.avatarShown", &json!({})).expect("defaults");
    assert_eq!(reply, json!({ "kind": "none" }));
}
