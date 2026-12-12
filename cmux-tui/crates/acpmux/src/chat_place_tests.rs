use super::*;

#[test]
fn place_round_trips_through_rows_and_words() {
    for p in Place::ALL {
        assert_eq!(Place::parse(p.as_str()), Some(p));
        assert_eq!(Place::of_row(&p.set_params("x")), p);
    }
    assert_eq!(Place::parse("AutoCloud"), Some(Place::Auto));
    assert_eq!(Place::parse("here"), Some(Place::Local));
    assert_eq!(Place::parse("mars"), None);
    assert_eq!(Place::of_row(&serde_json::json!({})), Place::Local);
    assert_eq!(Place::of_row(&serde_json::json!({"auto": true})), Place::Auto);
}

#[test]
fn move_words_support_autocloud() {
    assert_eq!(
        move_words("chat-1", Place::Auto),
        ["move", "chat-1", "--to", "auto", "--json"].map(str::to_owned)
    );
}

/// Every move lands where it was asked to, and a move to where the chat is says `already`.
#[test]
fn every_move_lands_where_asked() {
    for from in Place::ALL {
        for to in Place::ALL {
            assert_eq!(Place::of_row(&to.set_params("s")), to, "{from:?} -> {to:?}");
            assert_eq!(already(from, to)["status"], "already");
        }
    }
}
