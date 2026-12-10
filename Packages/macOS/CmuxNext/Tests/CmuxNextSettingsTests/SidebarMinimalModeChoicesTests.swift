import CmuxNextDesign
import CmuxNextSettings
import Testing

/// `sidebar.minimalMode` (Hide Sidebar Parts Until Hover). The user, 2026-12-08: "this UI for hiding sections doesn't
/// make any sense, not very descriptive: what is top and bottom, what is top sections?" Each choice is named after the
/// parts it hides and carries a summary the Settings row shows while it is set; the stored values and the default
/// stay as they were, so a saved cmux.json keeps hiding the same parts.
struct SidebarMinimalModeChoicesTests {
    static func parse(_ value: JSONValue?) -> CmuxConfigSnapshot {
        let root: JSONValue = value.map { .object(["sidebar": .object(["minimalMode": $0])]) } ?? .object([:])
        return CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    @Test func storedValuesKeepHidingTheSameParts() {
        #expect(Self.parse(nil).sidebarSections.minimalMode == .off, "the default changed")
        let expected: [String: (top: Bool, bottom: Bool)] = [
            "off": (false, false), "top": (true, false), "bottom": (false, true), "both": (true, true),
        ]
        for (stored, hides) in expected {
            let snapshot = Self.parse(.string(stored))
            #expect(snapshot.diagnostics.isEmpty, "\(stored): \(snapshot.diagnostics)")
            let mode = snapshot.sidebarSections.minimalMode
            #expect(mode.rawValue == stored)
            #expect(mode.hidesTop == hides.top && mode.hidesBottom == hides.bottom, "\(stored) hides other parts now")
        }
    }

    @Test func everyChoiceNamesWhatItHides() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: ["sidebar", "minimalMode"]))
        guard case let .choice(choices) = descriptor.kind else {
            Issue.record("sidebar.minimalMode is not a choice: \(descriptor.kind)")
            return
        }
        #expect(choices.map(\.value) == ["off", "top", "bottom", "both"], "the menu reads top to bottom")
        #expect(Set(choices.map(\.value)) == Set(SidebarMinimalMode.allCases.map(\.rawValue)))
        #expect(descriptor.defaultValue == .string("off"))
        for choice in choices {
            #expect(choice.summary?.isEmpty == false, "\(choice.value) has no summary")
            #expect(choice.summaryKey == "settings.sidebar.minimalMode.\(choice.value).summary")
        }
        let titles = Dictionary(uniqueKeysWithValues: choices.map { ($0.value, $0.title) })
        // The parts by name: what the top band holds by default, and what the bottom bar holds.
        #expect(titles["top"]?.contains("Chief") == true && titles["top"]?.contains("App Store") == true)
        #expect(titles["bottom"]?.contains("Account") == true && titles["bottom"]?.contains("Search") == true)
        #expect(!(titles.values.contains { $0 == "Top Sections" || $0 == "Top and Bottom" || $0 == "Settings and Account Row" }))
    }

    @Test func theMediaPlayerToggleKeepsItsKey() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: ["sidebar", "nowPlaying", "enabled"]))
        #expect(descriptor.title == "Show Media Player")
        #expect(descriptor.textKeys.title == "settings.sidebar.nowPlaying.enabled")
    }
}
