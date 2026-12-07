use super::*;

const BUDGET: Budget = Budget { month_usd: 50.0, spent_usd: 10.0, action_usd_per_hour: 2.0 };

fn policy(mode: ChatMode, grants: &[Grant]) -> Policy<'_> {
    Policy {
        mode,
        money: MoneySetting::default(),
        outside: OutsideSetting::default(),
        budget: BUDGET,
        grants,
    }
}

fn ask(id: &str, caller: Caller, cost: Cost) -> Request<'static> {
    Request { action: action(id).unwrap(), caller, chat: "chat-1", target: "dev-box", cost }
}

fn hourly(usd_per_hour: f64) -> Cost {
    Cost { usd_per_hour, hours: None }
}

fn cards(decisions: &[Decision]) -> usize {
    decisions.iter().filter(|d| matches!(d, Decision::Ask(_))).count()
}

#[test]
fn the_table_and_the_classes_do_not_drift() {
    assert_eq!(drift(), Vec::<String>::new());
    let mut ids: Vec<&str> = ACTIONS.iter().map(|a| a.id).collect();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), ACTIONS.len(), "action ids are unique");
}

#[test]
fn free_actions_just_happen_in_every_mode_with_nothing_set() {
    for mode in [ChatMode::AskEverything, ChatMode::Default, ChatMode::Auto] {
        for a in ACTIONS.iter().filter(|a| a.class == Class::Free) {
            let d = decide(&ask(a.id, Caller::Agent, Cost::default()), &policy(mode, &[]));
            assert_eq!(d, Decision::Allow, "{} in {mode:?}", a.id);
        }
    }
    assert_eq!(keep_awake(2.0), "keep-awake");
    assert_eq!(keep_awake(12.0), "keep-awake-long");
}

#[test]
fn money_is_automatic_inside_the_budget_and_asks_only_past_it_or_past_one_actions_size() {
    let p = policy(ChatMode::Default, &[]);
    for id in ["resize", "create-machine", "move-chat", "keep-awake-long"] {
        assert_eq!(decide(&ask(id, Caller::Agent, hourly(0.34)), &p), Decision::Allow, "{id}");
    }
    // 10 used + 6 x 8 h = 58 > 50.
    let Decision::Ask(over) = decide(&ask("resize", Caller::Agent, hourly(6.0)), &p) else {
        panic!("a resize past the budget asks");
    };
    assert_eq!(over.title, "Grow dev-box?");
    assert!(over.why.contains("pass your Cloud budget of $50.00"), "{}", over.why);
    assert!(over.why.contains("$10.00 used"), "{}", over.why);
    assert_eq!(over.cost, "$6.00 per hour while it runs.");
    assert_eq!(over.buttons, [Button::AllowOnce, Button::RaiseBudget, Button::Deny]);
    // Inside the month, past one action's size: 10 + 3 x 1 h = 13.
    let big = Cost { usd_per_hour: 3.0, hours: Some(1.0) };
    let Decision::Ask(sized) = decide(&ask("resize", Caller::Agent, big), &p) else {
        panic!("a size past one action's asks");
    };
    assert!(sized.why.contains("$2.00 per hour"), "{}", sized.why);
    assert_eq!(sized.cost, "$3.00 per hour for 1 h, about $3.00.");
}

#[test]
fn a_chat_that_asks_about_everything_asks_for_money_too_and_never_turns_it_off() {
    let d =
        decide(&ask("resize", Caller::Agent, hourly(0.34)), &policy(ChatMode::AskEverything, &[]));
    assert_eq!(cards(&[d]), 1);
    let mut never = policy(ChatMode::Auto, &[]);
    never.money = MoneySetting::Never;
    let Decision::Refuse(why) = decide(&ask("resize", Caller::Agent, hourly(0.34)), &never) else {
        panic!("Never refuses");
    };
    assert!(why.contains("do not let agents create or resize machines"), "{why}");
    let mut asks = policy(ChatMode::Auto, &[]);
    asks.money = MoneySetting::Ask;
    assert_eq!(cards(&[decide(&ask("resize", Caller::Agent, hourly(0.34)), &asks)]), 1);
}

#[test]
fn outside_asks_the_first_time_and_remembers_what_the_person_chose() {
    for mode in [ChatMode::Default, ChatMode::Auto] {
        let p = policy(mode, &[]);
        let Decision::Ask(card) = decide(&ask("publish-app", Caller::Agent, Cost::default()), &p)
        else {
            panic!("auto mode never skips the outside class");
        };
        assert_eq!(card.title, "Publish the app dev-box?");
        assert_eq!(card.cost, "No added cost.");
        assert_eq!(
            card.buttons,
            [Button::AllowOnce, Button::AlwaysThisChat, Button::AlwaysMe, Button::Deny]
        );
    }
    let grant =
        |scope, chat: &str| Grant { action: "publish-app".into(), scope, chat: chat.into() };
    let here = [grant(Remember::ThisChat, "chat-1")];
    let request = ask("publish-app", Caller::Agent, Cost::default());
    assert_eq!(decide(&request, &policy(ChatMode::Default, &here)), Decision::Allow);
    let elsewhere = [grant(Remember::ThisChat, "chat-2")];
    assert_eq!(cards(&[decide(&request, &policy(ChatMode::Default, &elsewhere))]), 1);
    let me = [grant(Remember::Me, "chat-2")];
    assert_eq!(decide(&request, &policy(ChatMode::Default, &me)), Decision::Allow);
    // One action's yes is not another's.
    let other = ask("message-team-agents", Caller::Agent, Cost::default());
    assert_eq!(cards(&[decide(&other, &policy(ChatMode::Default, &me))]), 1);
}

#[test]
fn mac_control_is_off_until_the_first_yes_and_never_becomes_approve_all() {
    let request = ask("mac-control", Caller::Agent, Cost::default());
    let Decision::Ask(card) = decide(&request, &policy(ChatMode::Auto, &[])) else {
        panic!("Mac control asks first");
    };
    assert!(!card.buttons.contains(&Button::AlwaysMe), "no approve-all for the Mac");
    let me = [Grant { action: "mac-control".into(), scope: Remember::Me, chat: "chat-9".into() }];
    assert_eq!(cards(&[decide(&request, &policy(ChatMode::Auto, &me))]), 1);
    let chat =
        [Grant { action: "mac-control".into(), scope: Remember::ThisChat, chat: "chat-1".into() }];
    assert_eq!(decide(&request, &policy(ChatMode::Auto, &chat)), Decision::Allow);
    let mut off = policy(ChatMode::Default, &chat);
    off.outside = OutsideSetting::Never;
    assert!(matches!(decide(&request, &off), Decision::Refuse(_)));
}

#[test]
fn destroy_always_asks_whatever_is_remembered_or_set() {
    let all: Vec<Grant> = ["delete-machine", "discard-changes"]
        .iter()
        .flat_map(|id| {
            [Remember::ThisChat, Remember::Me].map(|scope| Grant {
                action: (*id).into(),
                scope,
                chat: "chat-1".into(),
            })
        })
        .collect();
    for mode in [ChatMode::AskEverything, ChatMode::Default, ChatMode::Auto] {
        for caller in [Caller::Agent, Caller::AutoCloud] {
            for id in ["delete-machine", "discard-changes"] {
                let Decision::Ask(card) =
                    decide(&ask(id, caller, Cost::default()), &policy(mode, &all))
                else {
                    panic!("{id} asks in {mode:?}");
                };
                assert_eq!(card.buttons, [Button::AllowOnce, Button::Deny]);
                assert_eq!(Button::AllowOnce.label(card.class), "Yes, do it");
                assert_eq!(Button::Deny.label(card.class), "Keep it");
                assert!(card.why.contains("cannot be undone"));
            }
        }
    }
    let delete = ask("delete-machine", Caller::Agent, Cost::default());
    let Decision::Ask(card) = decide(&delete, &policy(ChatMode::Auto, &[])) else { panic!() };
    assert_eq!(card.title, "Delete the machine dev-box?");
}

/// AutoCloud is a caller of the same table: a move inside the budget raises no card, and one
/// that would cross it raises exactly one, which says why it stopped.
#[test]
fn an_autocloud_move_inside_budget_raises_no_card_and_one_over_budget_raises_exactly_one() {
    let p = policy(ChatMode::Auto, &[]);
    let inside: Vec<Decision> = ["create-machine", "resize", "move-chat"]
        .iter()
        .map(|id| decide(&ask(id, Caller::AutoCloud, hourly(0.34)), &p))
        .collect();
    assert_eq!(cards(&inside), 0, "{inside:?}");
    assert!(inside.iter().all(|d| *d == Decision::Allow));

    let over = [decide(&ask("move-chat", Caller::AutoCloud, hourly(6.0)), &p)];
    assert_eq!(cards(&over), 1);
    let Decision::Ask(card) = &over[0] else { panic!() };
    assert_eq!(card.title, "Move this chat to dev-box?");
    assert!(card.why.starts_with("AutoCloud stopped here: this would pass your Cloud budget"));
    // It never reaches outside or destroys without the usual ask.
    for id in ["mac-control", "publish-app", "delete-machine"] {
        assert_eq!(cards(&[decide(&ask(id, Caller::AutoCloud, Cost::default()), &p)]), 1, "{id}");
    }
}
