@testable import CmuxNextSettings
import Testing

/// The Settings page reads in sections (user 2026-10-30: "refactoring the settings page to look a
/// lot better with sections"): the sidebar groups categories under small headers, and no card is a
/// wall of rows a person has to scroll through to find one switch.
struct SettingsPageSectionsTests {
    private static let categories = SettingsPageLayout().categories()

    @Test func noCardHoldsMoreThanTheCap() {
        let long = Self.categories.flatMap { category in
            category.groups.filter { $0.rows.count > SettingsPageLayout.maxRowsPerCard }
                .map { "\(category.spec.id)/\($0.title.text): \($0.rows.count) rows" }
        }
        #expect(long.isEmpty, "split these cards: \(long)")
    }

    @Test func theSidebarSectionsHoldEveryCategoryOnceInOrder() {
        let listed = SettingsPageLayout.sidebarSections.flatMap { $0.categories.map(\.id) }
        #expect(listed == Self.categories.map(\.spec.id))
        #expect(Set(listed).count == listed.count)
        #expect(SettingsPageLayout.sidebarSections.allSatisfy { !$0.categories.isEmpty })
    }

    @Test func onlyTheLeadSectionIsUntitled() {
        let sections = SettingsPageLayout.sidebarSections
        #expect(sections.first?.title == nil)
        #expect(sections.dropFirst().allSatisfy { $0.title?.key != nil })
        // Customize sits right after General so it is found first (Leo 2026-11-22, cmux#49739).
        #expect(sections.first?.categories.map(\.id) == ["general", "customize", "updates"])
    }

    @Test func theExportCarriesTheSidebarSections() throws {
        let page = SettingsSchemaExport().page { text, key in ["text": text, "key": key as Any] }
        let sections = try #require(page["sidebar_sections"] as? [[String: Any]])
        #expect(sections.map { $0["id"] as? String } == SettingsPageLayout.sidebarSections.map(\.id))
        let ids = sections.flatMap { $0["categories"] as? [String] ?? [] }
        let categories = try #require(page["categories"] as? [[String: Any]])
        #expect(ids == categories.compactMap { $0["id"] as? String })
    }

    /// One settings area (David Beyer, 2026-11-20: Settings felt overwhelming): the sidebar's top
    /// level is short, and the rest sits in one last section the page draws closed (More) until a
    /// person opens it. How cmux looks is one page, Appearance: there is no Personalization page.
    @Test func theTopLevelIsShortAndTheRestSitsUnderMore() throws {
        let page = SettingsSchemaExport().page { text, key in ["text": text, "key": key as Any] }
        let sections = try #require(page["sidebar_sections"] as? [[String: Any]])
        let collapsed = sections.filter { $0["collapsed"] as? Bool == true }
        #expect(collapsed.map { $0["id"] as? String } == ["more"], "one collapsed section, More")
        #expect(sections.last?["id"] as? String == "more", "More is the sidebar's last section")
        let shown = sections.filter { $0["collapsed"] as? Bool != true }.flatMap { $0["categories"] as? [String] ?? [] }
        // 21 since Customize (#49739), Cloud under AI (#69330), Accounts (#71556) and Projects & Setup
        // under AI (#74445) joined the top level.
        #expect(shown.count <= 21, "the top level shows \(shown.count) pages: \(shown)")
        let ids = Self.categories.map(\.spec.id)
        #expect(!ids.contains("personalization"))
        let appearance = try #require(Self.categories.first { $0.spec.id == "appearance" })
        // The looks gallery follows Theme Studio (cmux#52638).
        #expect(appearance.spec.lead == [.themeStudio, .looksGallery, .backdrops, .density])
        #expect(appearance.spec.legacyIDs.contains("personalization"))
    }
}
