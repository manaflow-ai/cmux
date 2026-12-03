#if os(iOS) && DEBUG
import CmuxMobileDesign
import Foundation
import Testing

/// `cmux-dev://design-catalog?section=&group=` opens the Design Catalog on a section and group (DEV builds);
/// the direction it draws is the `design.direction` switch.
@Suite struct DesignCatalogLinkTests {
    func link(_ text: String) -> DesignCatalogLink? { URL(string: text).flatMap { DesignCatalogLink(url: $0) } }

    @Test func opensTheIndexASectionOrAGroup() {
        #expect(link("cmux-dev://design-catalog") == DesignCatalogLink())
        #expect(link("cmux-dev://design-catalog?section=buttons") == DesignCatalogLink(section: .buttons))
        #expect(link("cmux-dev://design-catalog?section=rows&group=chief") == DesignCatalogLink(section: .rows, group: "chief"))
    }

    @Test func refusesUnknownSectionsGroupsAndParameters() {
        #expect(link("cmux-dev://design-catalog?section=nope") == nil)
        #expect(link("cmux-dev://design-catalog?section=rows&group=nope") == nil)
        #expect(link("cmux-dev://design-catalog?group=chief") == nil)
        #expect(link("cmux-dev://design-catalog?section=rows&x=1") == nil)
        #expect(link("cmux-dev://switch?name=design.direction&value=b") == nil)
        #expect(link("https://cmux.com/design-catalog?section=rows") == nil)
    }

    @Test func everySectionHasGroupsWithUniqueIDs() {
        for section in DesignCatalogSection.allCases {
            #expect(!section.groups.isEmpty)
            #expect(Set(section.groups).count == section.groups.count, "\(section)")
        }
    }

    @Test func theDirectionIsTheDesignDirectionSwitchWithADefaultOfA() {
        #expect(CatalogDirection.storageKey == "devswitch." + CatalogDirection.switchName)
        #expect(CatalogDirection(stored: "b") == .b)
        #expect(CatalogDirection(stored: "boldInk") == .a)
        #expect(CatalogDirection(stored: nil) == .a)
    }
}
#endif
