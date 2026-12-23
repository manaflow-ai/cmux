//! The opened-menu rules past the menu bar's, shared by the listing and the press.

use super::{roles, workspace};
use crate::desktop::MenuGuard;

/// The opened-menu rules past the menu bar's: an item under one that cannot
/// be read is blocked while anything is denied; under Services, Quick
/// Actions, Share, Open With or Recent Items (or a title above that cannot
/// be read), while anything is denied, only an item that names an allowed
/// installed app may run ("Services Settings…", "Make Sticky", "Customize…"
/// can open or hand data to any app); and any run of words in its title or
/// in the items above that names a denied or protected app blocks it.
pub(super) fn opened_rules(
    guard: &dyn MenuGuard,
    title: &str,
    path: Option<&[String]>,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    // An item above it cannot be read: while something is denied it is
    // hidden and refused (the listing and the press agree).
    if path.is_none() && guard.denies_any() {
        return true;
    }
    if guard.denies_any() && roles::in_opened_launch_list(path, workspace::launch_submenu_titles())
    {
        let name = roles::menu_app_name(title).0;
        let ids = resolve(name).unwrap_or_default();
        if ids.is_empty() || ids.iter().any(|id| guard.app_blocked(id, name)) {
            return true;
        }
    }
    std::iter::once(title)
        .chain(path.unwrap_or_default().iter().map(String::as_str))
        .any(|t| crate::menus::title_names_blocked_app(guard, t, resolve))
}

/// The rules of [`opened_rules`] that need no app names: a word run of the
/// title or the path above it that the guard blocks by name (a `name:`
/// entry, a protected app's name). A block here is real, loading or not.
pub(super) fn opened_rules_name_free(
    guard: &dyn MenuGuard,
    title: &str,
    path: Option<&[String]>,
) -> bool {
    let no_names = |_: &str| -> Option<Vec<String>> { Some(Vec::new()) };
    std::iter::once(title)
        .chain(path.unwrap_or_default().iter().map(String::as_str))
        .any(|t| crate::menus::title_names_blocked_app(guard, t, &no_names))
}

/// Why an opened-menu item past the menu-bar rule is hidden and refused,
/// and how to say it, in this order: an item above it that cannot be read
/// while something is denied is Unreadable; a name-free block, or a word
/// run that names a blocked app known before the index (`cold`), is
/// Denied; a name the menu-bar rule could not resolve yet (`menu_unknown`)
/// is Loading; the full rules on the index (`indexed`) block as Loading
/// when it left a name unanswered during this check, else as Denied.
/// Whether it blocks at all is exactly what [`opened_rules`] says with the
/// same index, which the listing uses. Pure, for tests.
pub(super) fn opened_reason(
    guard: &dyn MenuGuard,
    title: &str,
    path: Option<&[String]>,
    menu_unknown: bool,
    cold: &dyn Fn(&str) -> Option<Vec<String>>,
    indexed: &dyn Fn(&str) -> Option<Vec<String>>,
) -> Option<crate::menus::BlockReason> {
    use crate::menus::BlockReason;
    if path.is_none() && guard.denies_any() {
        return Some(BlockReason::Unreadable);
    }
    if opened_rules_name_free(guard, title, path) {
        return Some(BlockReason::Denied);
    }
    let cold_hit = std::iter::once(title)
        .chain(path.unwrap_or_default().iter().map(String::as_str))
        .any(|t| crate::menus::title_names_blocked_app(guard, t, cold));
    if cold_hit {
        return Some(BlockReason::Denied);
    }
    if menu_unknown {
        return Some(BlockReason::Loading);
    }
    let unanswered = std::cell::Cell::new(false);
    let tracked = |name: &str| {
        let ids = indexed(name);
        if ids.is_none() {
            unanswered.set(true);
        }
        ids
    };
    opened_rules(guard, title, path, &tracked)
        .then(|| if unanswered.get() { BlockReason::Loading } else { BlockReason::Denied })
}

/// Whether the listing hides an opened-menu item whose title was read: the
/// menu-bar rule or the opened-menu rules, on `resolve`. Pure, for tests.
pub(super) fn listing_blocked(
    guard: &dyn MenuGuard,
    ctx: &roles::MenuItemContext,
    path: Option<&[String]>,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> bool {
    roles::menu_item_blocked(guard, ctx, resolve) || opened_rules(guard, ctx.title, path, resolve)
}

/// Why the press refuses an opened-menu item whose title was read, given
/// the menu-bar rule's check on the same `resolve`: a block is Denied; else
/// [`opened_reason`]. It refuses exactly what [`listing_blocked`] hides for
/// the same context and names. Pure, for tests.
pub(super) fn press_reason(
    guard: &dyn MenuGuard,
    check: roles::ItemCheck,
    title: &str,
    path: Option<&[String]>,
    cold: &dyn Fn(&str) -> Option<Vec<String>>,
    resolve: &dyn Fn(&str) -> Option<Vec<String>>,
) -> Option<crate::menus::BlockReason> {
    use crate::menus::BlockReason;
    match check {
        roles::ItemCheck::Blocked => Some(BlockReason::Denied),
        roles::ItemCheck::Unplaced => Some(BlockReason::Unreadable),
        roles::ItemCheck::Unknown | roles::ItemCheck::Allowed => {
            opened_reason(guard, title, path, check == roles::ItemCheck::Unknown, cold, resolve)
        }
    }
}
