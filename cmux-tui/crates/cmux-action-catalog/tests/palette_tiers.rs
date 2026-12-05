//! A palette family's row stands for its members on the empty query, and the app holds every
//! member niche (`PaletteRankCatalogTests.tiersAreDisjointAndMembersAreNiche`). A member in the
//! daily tier passes here until the re-pin, then turns the app's test red: a query that a member
//! should lead ("top" for Move Workspace to Top) takes a palette alias instead.
use cmux_action_catalog::palette;

#[test]
fn no_family_member_is_daily() {
    for family in palette::FAMILIES {
        for member in family.members {
            assert!(
                !palette::DAILY.contains(member),
                "{member} is in the {} family and in palette::DAILY: give its queries an alias (palette::ALIASES)",
                family.id
            );
        }
    }
}
