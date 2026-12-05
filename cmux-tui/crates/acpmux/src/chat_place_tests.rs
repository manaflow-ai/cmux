use super::*;

fn askers() -> Vec<Asker> {
    let mut out = vec![Asker::Person, Asker::Unnamed];
    for own_chat in [true, false] {
        for auto_cloud in [true, false] {
            for enabled in [true, false] {
                out.push(Asker::Agent { own_chat, auto_cloud, enabled });
            }
        }
    }
    out
}

/// Every from × to × asker (person; a shell naming no chat; agent × own chat × AutoCloud setting × kill switch).
#[test]
fn chat_move_consent_matrix() {
    let mut cells = 0;
    for from in Place::ALL {
        for to in Place::ALL {
            for asker in askers() {
                cells += 1;
                let c = consent(from, to, asker);
                let cell = format!("{from:?} -> {to:?} by {asker:?}: {c:?}");
                match asker {
                    Asker::Person => {
                        let want = if from == to { Consent::Already } else { Consent::Go };
                        assert_eq!(c, want, "{cell}");
                    }
                    Asker::Agent { own_chat: false, .. } => {
                        assert!(matches!(c, Consent::Refused(_)), "{cell}");
                    }
                    Asker::Unnamed => {
                        // A shell that names no chat never moves one itself: the person is asked.
                        let want = if from == to { Consent::Already } else { c.clone() };
                        assert_eq!(c, want, "{cell}");
                        if from != to {
                            assert!(matches!(c, Consent::NeedsPerson(_)), "{cell}");
                        }
                    }
                    Asker::Agent { own_chat: true, auto_cloud, enabled } => {
                        if from == to {
                            assert_eq!(c, Consent::Already, "{cell}");
                        } else if to == Place::Local {
                            // Cloud→Local and Auto→Local: home, unless the kill switch is on.
                            assert_eq!(c == Consent::Go, enabled, "{cell}");
                        } else {
                            let go = auto_cloud && enabled;
                            assert_eq!(c == Consent::Go, go, "{cell}");
                            if !go {
                                assert!(matches!(c, Consent::NeedsPerson(_)), "{cell}");
                            }
                        }
                    }
                }
                // A Go lands exactly where it was asked to.
                if c == Consent::Go {
                    assert_eq!(Place::of_row(&to.set_params("s")), to, "{cell}");
                }
                // Every move only the person may make is asked of them, never refused bare.
                if let Consent::NeedsPerson(why) = c {
                    let mut asks = MoveAsks::default();
                    let (ask, fresh) = asks.raise("s", from, to, why, "");
                    assert!(fresh, "{cell}");
                    let answer = asked(&ask);
                    assert_eq!(answer["status"], "asked", "{cell}");
                    assert_eq!(
                        answer["message"],
                        format!("asked; approve in cmux (ask {})", ask.id)
                    );
                    assert_eq!(answer["command"], format!("cmux chat move s --on {}", to.as_str()));
                }
            }
        }
    }
    assert_eq!(cells, 3 * 3 * 10);
}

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
fn kill_switch_words() {
    assert!(agent_moves_enabled_by(None));
    assert!(agent_moves_enabled_by(Some("1")));
    assert!(agent_moves_enabled_by(Some("on")));
    for off in ["off", "0", "false", "OFF", " no "] {
        assert!(!agent_moves_enabled_by(Some(off)), "{off}");
    }
}

/// One ask per chat: asking again for the same place answers the same ask (no stacked cards),
/// another place replaces it, and an answered ask closes.
#[test]
fn move_asks_dedupe_replace_and_close() {
    let mut asks = MoveAsks::default();
    let (a, fresh) = asks.raise("s", Place::Local, Place::Cloud, "why", "build");
    assert!(fresh);
    let (again, fresh) = asks.raise("s", Place::Local, Place::Cloud, "why", "build");
    assert!(!fresh);
    assert_eq!(again.id, a.id);
    let (b, fresh) = asks.raise("s", Place::Local, Place::Auto, "why", "");
    assert!(fresh);
    assert_ne!(b.id, a.id);
    assert!(asks.get(&a.id).is_none(), "replaced");
    let (c, _) = asks.raise("t", Place::Local, Place::Cloud, "why", "");
    assert_eq!(asks.list().len(), 2);
    assert_eq!(asks.answer(&b.id).map(|x| x.session), Some("s".to_owned()));
    assert!(asks.answer(&b.id).is_none(), "answered once");
    assert_eq!(asks.close_session("t").map(|x| x.id), Some(c.id));
    assert!(asks.list().is_empty());
    assert_eq!(asked_message("mv-9"), "asked; approve in cmux (ask mv-9)");
}
