use super::{
    HOME_CONFIRM_MS, HOME_STALE_MS, Home, hint, home_from_lookup, is_region, next_home,
    slot_object_name,
};

#[test]
fn a_slot_object_from_before_homes_keeps_its_slot_in_place_during_a_rollout() {
    // Mixed rollout: the router runs the new build, the slot's object still the old one, which
    // answers a plain POST 426. The slot keeps its old object; nothing is turned away.
    let home = home_from_lookup(426, "Upgrade required");
    assert_eq!(home, Some(None));
    assert_eq!(slot_object_name("slot", home.flatten()), "slot");
    // A new object says its home, or that it has none yet.
    assert_eq!(home_from_lookup(200, "weur\n"), Some(Some("weur")));
    assert_eq!(home_from_lookup(200, ""), Some(None));
    // A failure that says nothing of the home stays one.
    assert_eq!(home_from_lookup(500, ""), None);
    assert_eq!(home_from_lookup(404, ""), None);
}

#[test]
fn each_continent_gets_its_region() {
    assert_eq!(hint(Some("NA"), Some("US"), Some(-122.4)), Some("wnam"));
    assert_eq!(hint(Some("NA"), Some("US"), Some(-74.0)), Some("enam"));
    assert_eq!(hint(Some("NA"), Some("US"), None), Some("enam"));
    assert_eq!(hint(Some("SA"), Some("BR"), Some(-46.6)), Some("sam"));
    assert_eq!(hint(Some("EU"), Some("DE"), Some(8.7)), Some("weur"));
    assert_eq!(hint(Some("EU"), Some("PL"), Some(21.0)), Some("eeur"));
    assert_eq!(hint(Some("AS"), Some("JP"), Some(139.7)), Some("apac"));
    assert_eq!(hint(Some("OC"), Some("AU"), Some(151.2)), Some("oc"));
    assert_eq!(hint(Some("AF"), Some("ZA"), Some(28.0)), Some("afr"));
}

#[test]
fn the_middle_east_wins_over_its_continent() {
    assert_eq!(hint(Some("AS"), Some("AE"), Some(55.3)), Some("me"));
    assert_eq!(hint(Some("AF"), Some("EG"), Some(31.2)), Some("me"));
    assert_eq!(hint(None, Some("IL"), None), Some("me"));
}

#[test]
fn no_continent_leaves_placement_to_cloudflare() {
    assert_eq!(hint(None, None, None), None);
    assert_eq!(hint(Some("AN"), None, Some(0.0)), None);
}

#[test]
fn every_hint_this_maps_to_is_one_the_relay_accepts() {
    for continent in ["NA", "SA", "EU", "AF", "OC", "AS"] {
        for lon in [-150.0, -50.0, 5.0, 40.0, 120.0] {
            for country in ["US", "AE", "JP"] {
                let region = hint(Some(continent), Some(country), Some(lon)).unwrap();
                assert!(is_region(region));
            }
        }
    }
    assert_eq!(hint(Some("NA"), Some("US"), Some(f32::NAN)), Some("enam"));
    assert!(!is_region("weur\nextra"));
    assert!(!is_region(""));
}

const NOW: u64 = 1_800_000_000_000;

/// The 12-14 case: a viewer's Connect reached the slot before its daemon did, so the slot's first
/// object sits near the viewer. That object records the daemon's region, and every socket of the
/// slot, the viewer's included, goes to the object placed there.
#[test]
fn a_slot_lives_near_its_daemon_whoever_reached_it_first() {
    assert_eq!(next_home(None, None, NOW), (None, None), "a viewer homes nothing");
    let (home, stored) = next_home(None, Some("wnam"), NOW + 1);
    assert_eq!(home, Some("wnam"));
    let stored = stored.expect("the daemon records its region");
    assert_eq!(next_home(Some(&stored), None, NOW + 2), (Some("wnam"), None), "the viewer follows");
    assert_eq!(slot_object_name("slot-a", home), "slot-a@wnam");
}

#[test]
fn an_unhomed_slot_keeps_its_first_object() {
    assert_eq!(slot_object_name("slot-a", None), "slot-a");
    assert_eq!(slot_object_name("slot-a", Some("mars")), "slot-a");
    let foreign = Home { region: "mars".into(), confirmed_ms: NOW };
    assert_eq!(next_home(Some(&foreign), None, NOW), (None, None));
}

/// A daemon whose sockets reach edges in two regions keeps the slot in the first: its
/// registration and its standbys stay in one object.
#[test]
fn a_daemon_flapping_between_regions_does_not_split_its_slot() {
    let home = Home { region: "wnam".into(), confirmed_ms: NOW };
    assert_eq!(next_home(Some(&home), Some("enam"), NOW + HOME_STALE_MS - 1), (Some("wnam"), None));
}

#[test]
fn a_daemon_that_moved_rehomes_its_slot_once_the_old_home_is_stale() {
    let home = Home { region: "wnam".into(), confirmed_ms: NOW };
    let later = NOW + HOME_STALE_MS;
    let moved = Home { region: "weur".into(), confirmed_ms: later };
    assert_eq!(next_home(Some(&home), Some("weur"), later), (Some("weur"), Some(moved)));
}

#[test]
fn a_home_is_confirmed_at_most_once_a_minute() {
    let home = Home { region: "wnam".into(), confirmed_ms: NOW };
    assert_eq!(
        next_home(Some(&home), Some("wnam"), NOW + HOME_CONFIRM_MS - 1),
        (Some("wnam"), None)
    );
    let confirmed = Home { region: "wnam".into(), confirmed_ms: NOW + HOME_CONFIRM_MS };
    assert_eq!(
        next_home(Some(&home), Some("wnam"), NOW + HOME_CONFIRM_MS),
        (Some("wnam"), Some(confirmed))
    );
}
