//! The avatar menu of a Chief's settings (Choose Picture…, Use Default Picture) as registered actions, so the menu and
//! the palette run one handler (`scripts/cmux-next/check-menu-actions.py`).
use cmux_action_catalog::model::PALETTE;
use cmux_action_catalog::{Decision, find, strings};

#[test]
fn the_picture_rows_are_a_persons_and_name_their_chief() {
    for (id, title) in [
        ("home.chooseChiefPicture", "Choose Chief Picture…"),
        ("home.useDefaultChiefPicture", "Use Default Chief Picture"),
    ] {
        let action = find(id).unwrap_or_else(|| panic!("{id}"));
        assert_eq!(strings::resolve(&action.title, 0), title);
        assert_ne!(action.surfaces & PALETTE, 0, "{id}: the palette finds it");
        assert!(action.is_person_only, "{id}: a file panel and an editor open for a person");
        assert_eq!(action.surface_plan.cli, Some(Decision::Exempt("guiOnly")), "{id}");
        assert_eq!(action.arguments.iter().map(|a| a.name).collect::<Vec<_>>(), ["chief"], "{id}");
        for word in ["chief", "picture", "avatar"] {
            assert!(action.keywords.contains(&word), "{id}: a search for {word:?} finds it");
        }
    }
}
