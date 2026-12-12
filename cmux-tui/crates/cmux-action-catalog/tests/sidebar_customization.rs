//! The native sidebar and palette share one discoverable customization action.
use cmux_action_catalog::{Decision, PALETTE, find, strings};

#[test]
fn sidebar_customization_is_discoverable_and_localized() {
    let action = find("sidebar.customize").expect("sidebar customization action");
    assert_ne!(action.surfaces & PALETTE, 0);
    assert_eq!(action.surface_plan.palette, Decision::Offered);
    // The sidebar background menu and every section header's menu offer it once each, flat in
    // their View group: the header's layout rows left for it in the Menu Redesign (Wave 0, Cut 4).
    // Customize… (`customize.open`) opens an agent chat, not Settings > Sidebar, and is off
    // right-click menus, so it is no second way to this screen.
    let contexts: Vec<&str> = action.surface_plan.context_menus.iter().map(|p| p.context).collect();
    assert_eq!(contexts, ["sidebarBackground", "sidebarSection"]);
    assert!(
        action.surface_plan.context_menus.iter().all(|p| p.group == "view" && p.folder.is_none())
    );
    assert_eq!(action.surface_plan.context_menu(), Some(Decision::Offered));
    assert_eq!(action.title.en, "Customize Sidebar…");
    for (index, locale) in strings::LOCALES.iter().enumerate() {
        let title = strings::lookup(action.title.table, action.title.key, index)
            .unwrap_or_else(|| panic!("missing sidebar customization title for {locale}"));
        assert!(!title.is_empty());
        if *locale != "en" {
            assert_ne!(title, action.title.en, "untranslated title for {locale}");
        }
    }
}

#[test]
fn custom_sidebar_starter_has_no_action_command_or_title() {
    assert!(find("sidebar.custom.toggle").is_none());
    assert!(cmux_action_catalog::actions().all(|a| a.cli_name != "sidebar toggle-custom"));
    assert!(strings::entries().all(|(_, key, _)| key != "action.sidebar.custom.toggle"));
}
