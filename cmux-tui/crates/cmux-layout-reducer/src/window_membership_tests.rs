//! The window membership rules against a direct transliteration of the Swift branches in
//! `WindowManager+Membership.swift`, over every combination of their boolean facts, plus the
//! JSON channel as Swift calls it.

#![allow(clippy::needless_update)] // literals end in `..Default::default()` (check_test_struct_literals)

use super::*;

fn bools(n: usize) -> impl Iterator<Item = Vec<bool>> {
    (0..1u32 << n).map(move |bits| (0..n).map(|i| bits & (1 << i) != 0).collect())
}

const ORIGINS: [ShowOrigin; 2] = [ShowOrigin::ThisWindow, ShowOrigin::Anywhere];

#[test]
fn raises_owner_matches_show_origin() {
    // `self == .anywhere || !ownerWasOpen`
    assert!(ShowOrigin::Anywhere.raises_owner(true));
    assert!(ShowOrigin::Anywhere.raises_owner(false));
    assert!(!ShowOrigin::ThisWindow.raises_owner(true));
    assert!(ShowOrigin::ThisWindow.raises_owner(false));
}

#[test]
fn show_matches_the_swift_branches_for_every_fact() {
    for origin in ORIGINS {
        for b in bools(10) {
            let f = ShowFacts {
                view_change_allowed: b[0],
                fronted: b[1],
                origin,
                guest_here: b[2],
                other_owner: b[3],
                owner_open: b[4],
                owner_live: b[5],
                held_cloud: b[6],
                window_incognito: b[7],
                ephemeral: b[8],
                normal_open: b[9],
                ..Default::default()
            };
            let swift = if !f.view_change_allowed {
                ShowRoute::None
            } else if f.fronted {
                ShowRoute::Fronted
            } else if origin == ShowOrigin::Anywhere
                && !f.guest_here
                && f.other_owner
                && f.owner_open
                && f.owner_live
            {
                ShowRoute::Owner
            } else if origin == ShowOrigin::ThisWindow
                && f.held_cloud
                && f.window_incognito
                && !f.ephemeral
                && f.normal_open
            {
                ShowRoute::Refuse
            } else {
                ShowRoute::Claim
            };
            assert_eq!(show(&f), swift, "{f:?}");
        }
    }
}

#[test]
fn show_after_claim_raises_only_what_the_origin_allows() {
    for origin in ORIGINS {
        for b in bools(3) {
            let f = ShowAfterClaimFacts {
                origin,
                guest_here: b[0],
                other_owner_live: b[1],
                owner_was_open: b[2],
                ..Default::default()
            };
            let plan = show_after_claim(&f);
            assert_eq!(plan.in_owner, !b[0] && b[1]);
            assert_eq!(plan.raises, plan.in_owner && (origin == ShowOrigin::Anywhere || !b[2]));
        }
    }
    // A sidebar pick never raises an open window the claim left it in (cmux#37371).
    let pick = ShowAfterClaimFacts {
        origin: ShowOrigin::ThisWindow,
        guest_here: false,
        other_owner_live: true,
        owner_was_open: true,
        ..Default::default()
    };
    let plan = show_after_claim(&pick);
    assert!(plan.in_owner && !plan.raises);
}

#[test]
fn claim_matches_the_swift_branches_for_every_fact() {
    for b in bools(12) {
        let f = ClaimFacts {
            requested: b[0],
            view_change_allowed: b[1],
            crosses_incognito: b[2],
            held_cloud: b[3],
            ephemeral: b[4],
            window_incognito: b[5],
            pending: b[6],
            unknown: b[7],
            listed: b[8],
            spaces_on: b[9],
            other_room: b[10],
            open_owner: b[11],
            ..Default::default()
        };
        let shows = f.requested && f.view_change_allowed;
        let (route, quiet) = if f.crosses_incognito {
            (ClaimRoute::Refuse, false)
        } else if f.held_cloud && f.ephemeral != f.window_incognito {
            (ClaimRoute::FileHeld, false)
        } else {
            // `protectIfUnknown` makes an unknown one pending before the quiet check.
            let quiet = !shows && (f.pending || f.unknown);
            if f.listed {
                (ClaimRoute::Listed, quiet)
            } else if shows && !f.spaces_on && f.other_room {
                (
                    if f.open_owner { ClaimRoute::OwnerSelects } else { ClaimRoute::OpenInRoom },
                    quiet,
                )
            } else {
                (ClaimRoute::Move, quiet)
            }
        };
        let plan = claim(&f);
        assert_eq!((plan.route, plan.shows, plan.quiet), (route, shows, quiet), "{f:?}");
    }
}

#[test]
fn reveal_prefers_the_owner_then_the_active_window() {
    for b in bools(3) {
        let f = RevealFacts {
            view_change_allowed: b[0],
            owner_open: b[1],
            has_active: b[2],
            ..Default::default()
        };
        let route = if b[1] {
            RevealRoute::Owner
        } else if b[2] {
            RevealRoute::ClaimActive
        } else {
            RevealRoute::NewWindow
        };
        let plan = reveal(&f);
        assert_eq!((plan.route, plan.shows), (route, b[0]));
    }
}

#[test]
fn file_held_matches_the_swift_branches() {
    for b in bools(3) {
        let f = FileHeldFacts {
            placed: b[0],
            ephemeral: b[1],
            normal_window: b[2],
            ..Default::default()
        };
        let swift = if b[0] {
            FileHeldRoute::None
        } else if b[1] {
            FileHeldRoute::IncognitoWindow
        } else if b[2] {
            FileHeldRoute::ClaimNormal
        } else {
            FileHeldRoute::NewWindow
        };
        assert_eq!(file_held(&f), swift);
    }
}

#[test]
fn move_matches_the_swift_branches_for_every_fact() {
    for room in [None, Some("work".to_string())] {
        for b in bools(9) {
            let f = MoveFacts {
                select: b[0],
                view_change_allowed: b[1],
                window_open: b[2],
                empty: b[3],
                crosses_incognito: b[4],
                spaces_on: b[5],
                incognito_space: b[6],
                has_state: b[7],
                keeping_space: b[8],
                first_room: room.clone(),
                ..Default::default()
            };
            let select = f.select && f.view_change_allowed;
            let (route, space) = if !f.window_open || f.empty {
                (MoveRoute::None, MoveSpace::Keep)
            } else if f.crosses_incognito {
                (MoveRoute::Refuse, MoveSpace::Keep)
            } else if !f.spaces_on && !f.incognito_space && f.has_state {
                (MoveRoute::Move, MoveSpace::Pin)
            } else if select
                && !f.keeping_space
                && !f.incognito_space
                && f.has_state
                && room.is_some()
            {
                (MoveRoute::Move, MoveSpace::EnterRoom)
            } else {
                (MoveRoute::Move, MoveSpace::Keep)
            };
            let plan = move_workspaces(&f);
            assert_eq!((plan.route, plan.select, plan.space), (route, select, space), "{f:?}");
        }
    }
}

fn ws(
    id: &str,
    unowned_ephemeral: bool,
    held_cloud: bool,
    ephemeral: bool,
    owner: Option<bool>,
) -> OpenWorkspace {
    let mut w = OpenWorkspace { id: id.into(), ..Default::default() };
    w.unowned_ephemeral = unowned_ephemeral;
    w.held_cloud = held_cloud;
    w.ephemeral = ephemeral;
    w.owner_incognito = owner;
    w
}

#[test]
fn open_window_makes_an_all_unowned_ephemeral_batch_incognito() {
    let plan = open_window(&OpenFacts {
        workspaces: vec![ws("a", true, true, true, None), ws("b", true, true, true, None)],
        view_change_allowed: true,
        ..Default::default()
    });
    assert!(plan.incognito && !plan.behind && !plan.refuse);
    assert_eq!(plan.workspaces, ["a", "b"]);
    assert!(plan.misfits.is_empty());
}

#[test]
fn open_window_sends_held_misfits_to_their_kind() {
    // A normal window asked for a held normal and a held ephemeral Cloud workspace.
    let plan = open_window(&OpenFacts {
        workspaces: vec![ws("n", false, true, false, None), ws("e", true, true, true, None)],
        view_change_allowed: true,
        ..Default::default()
    });
    assert!(!plan.incognito);
    assert_eq!(plan.workspaces, ["n"]);
    assert_eq!(plan.misfits, ["e"]);
    // All misfits: nothing listed, nothing refused.
    let plan = open_window(&OpenFacts {
        workspaces: vec![ws("e", false, true, true, None)],
        view_change_allowed: true,
        ..Default::default()
    });
    assert!(plan.workspaces.is_empty() && !plan.refuse);
    assert_eq!(plan.misfits, ["e"]);
}

#[test]
fn open_window_refuses_a_mix_of_window_kinds() {
    let mixed = open_window(&OpenFacts {
        workspaces: vec![
            ws("a", false, false, false, Some(true)),
            ws("b", false, false, false, Some(false)),
        ],
        view_change_allowed: true,
        ..Default::default()
    });
    assert!(mixed.refuse);
    let into_incognito = open_window(&OpenFacts {
        workspaces: vec![ws("a", false, false, false, Some(false))],
        incognito: true,
        view_change_allowed: true,
        ..Default::default()
    });
    assert!(into_incognito.refuse);
    let same = open_window(&OpenFacts {
        workspaces: vec![
            ws("a", false, false, false, Some(true)),
            ws("c", false, false, false, None),
        ],
        incognito: true,
        view_change_allowed: true,
        ..Default::default()
    });
    assert!(!same.refuse);
}

#[test]
fn open_window_without_view_change_opens_behind() {
    for b in bools(2) {
        let plan = open_window(&OpenFacts {
            workspaces: vec![ws("a", false, false, false, None)],
            behind: b[0],
            view_change_allowed: b[1],
            ..Default::default()
        });
        assert_eq!(plan.behind, b[0] || !b[1]);
    }
}

fn cw(id: &str, opened: bool, opens_machine: bool) -> CloudWorkspace {
    let mut w = CloudWorkspace { id: id.into(), ..Default::default() };
    w.opened = opened;
    w.opens_machine = opens_machine;
    w
}

#[test]
fn unopened_cloud_matches_the_swift_filter() {
    // `Set(machines.filter { !$0.contains { opened($0) && opensMachine($0) } }.joined().filter { !opened($0) })`
    let facts = UnopenedFacts {
        machines: vec![
            vec![cw("a1", false, true), cw("a2", false, true)],
            vec![cw("b1", true, true), cw("b2", false, true)],
            // Only a chat-only workspace opened: the machine stays unopened (cmux#45947).
            vec![cw("c1", true, false), cw("c2", false, true)],
            vec![],
            vec![cw("a1", false, true)],
        ],
    };
    assert_eq!(unopened_cloud(&facts), ["a1", "a2", "c2"]);
}

#[test]
fn dead_matches_is_dead_for_every_case() {
    let seen =
        [SeenMachine::Unseen, SeenMachine::Daemon, SeenMachine::Forgotten, SeenMachine::Cloud];
    for machine in seen {
        for b in bools(5) {
            let m = MemberFacts {
                alive: b[0],
                seen: machine,
                loaded: b[1],
                machine_left: b[2],
                ..Default::default()
            };
            let (local, settled) = (b[3], b[4]);
            let swift = if b[0] {
                false
            } else {
                match machine {
                    SeenMachine::Daemon => b[1],
                    SeenMachine::Forgotten => settled,
                    SeenMachine::Cloud => b[2],
                    SeenMachine::Unseen => local && settled,
                }
            };
            assert_eq!(is_dead(&m, local, settled), swift, "{m:?} {local} {settled}");
        }
    }
    let facts = DeadFacts {
        members: vec![
            MemberFacts {
                id: "x".into(),
                seen: SeenMachine::Daemon,
                loaded: true,
                ..Default::default()
            },
            MemberFacts { id: "y".into(), alive: true, ..Default::default() },
            MemberFacts {
                id: "z".into(),
                seen: SeenMachine::Cloud,
                machine_left: false,
                ..Default::default()
            },
        ],
        local_loaded: true,
        ..Default::default()
    };
    // Cloud not settled: an unseen one stays; the daemon's loaded one is gone either way.
    assert_eq!(dead(&facts), ["x"]);
    let settled = DeadFacts { cloud_settled: true, ..facts };
    assert_eq!(dead(&settled), ["x"]);
}

#[test]
fn the_json_channel_answers_each_op() {
    let ops = [
        (
            "window_membership_show",
            r#"{"viewChangeAllowed":true,"origin":"thisWindow"}"#,
            r#"{"route":"claim"}"#,
        ),
        (
            "window_membership_show_after_claim",
            r#"{"origin":"anywhere","otherOwnerLive":true,"ownerWasOpen":true}"#,
            r#"{"inOwner":true,"raises":true}"#,
        ),
        (
            "window_membership_claim",
            r#"{"requested":true,"viewChangeAllowed":true,"listed":true}"#,
            r#"{"quiet":false,"route":"listed","shows":true}"#,
        ),
        (
            "window_membership_reveal",
            r#"{"hasActive":true}"#,
            r#"{"route":"claimActive","shows":false}"#,
        ),
        ("window_membership_file_held", r#"{"ephemeral":true}"#, r#"{"route":"incognitoWindow"}"#),
        (
            "window_membership_move",
            r#"{"select":true,"viewChangeAllowed":true,"windowOpen":true,"spacesOn":true,"hasState":true,"firstRoom":"r"}"#,
            r#"{"route":"move","select":true,"space":"enterRoom"}"#,
        ),
        (
            "window_membership_open",
            r#"{"workspaces":[{"id":"a"}],"viewChangeAllowed":true}"#,
            r#"{"behind":false,"incognito":false,"misfits":[],"refuse":false,"workspaces":["a"]}"#,
        ),
        (
            "window_membership_unopened_cloud",
            r#"{"machines":[[{"id":"a","opensMachine":true}]]}"#,
            r#"{"ids":["a"]}"#,
        ),
        (
            "window_membership_dead",
            r#"{"members":[{"id":"a","seen":"daemon","loaded":true}]}"#,
            r#"{"ids":["a"]}"#,
        ),
    ];
    for (op, request, reply) in ops {
        assert!(handles(op), "{op}");
        let answer =
            respond(op, request.as_bytes()).unwrap_or_else(|| panic!("{op} gave no answer"));
        let want: Value = serde_json::from_str(reply).unwrap();
        assert_eq!(answer, want, "{op}");
    }
    assert!(!handles("window_membership_nope"));
    assert!(respond("window_membership_show", b"not json").is_none());
}
