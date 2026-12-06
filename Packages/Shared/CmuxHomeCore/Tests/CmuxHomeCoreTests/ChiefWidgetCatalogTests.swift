import Foundation
import Testing
@testable import CmuxHomeCore

/// The Chief widget gallery's rules (plans/cmux-next/chief-widgets-DESIGN.md; user 2026-12-06: "make buttons
/// more representative like the open dev build, come up with more real world use cases"): every card has at
/// most one main button, every button names what it does, an opening button says what it opens, and the
/// ranking follows the score.
@Suite struct ChiefWidgetCatalogTests {
    let all = ChiefWidgetCatalog.all
    var widgets: [ChiefWidget] { all.flatMap { $0.variants.map(\.widget) } }

    @Test func idsAreUniqueAndRanksFollowTheScore() {
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(all.map(\.rank) == Array(1...all.count))
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.score >= $1.score })
        #expect(all.allSatisfy { !$0.variants.isEmpty })
    }

    @Test func everyCardHasAtMostOneMainButton() {
        for widget in widgets {
            #expect(widget.actions.filter { $0.role != .secondary }.count <= 1, "\(widget.id)")
        }
    }

    /// No bare "OK", "Open" or "Confirm": a button says what it does to what.
    @Test func buttonsNameWhatTheyDo() {
        let bare: Set<String> = ["OK", "Open", "Confirm", "Yes", "No", "Go", "Start", "Apply", "Submit", "Try it", "Done"]
        for widget in widgets {
            for action in widget.actions {
                #expect(!bare.contains(action.label), "\(widget.id): \(action.label)")
            }
        }
    }

    /// A button that opens something carries a glyph, and a big one says what it opens under its label.
    @Test func openingButtonsSayWhatTheyOpen() {
        for widget in widgets {
            for action in widget.actions where action.opens {
                #expect(action.symbol != nil, "\(widget.id): \(action.label)")
                if action.role != .secondary { #expect(action.detail != nil, "\(widget.id): \(action.label)") }
            }
        }
    }

    /// Touch ID only on the steps that spend money, delete or stop something, or hand over a credential.
    @Test func touchIDOnlyGuardsMoneyDeletionOrCredentials() {
        let words = ["$", "delete", "promote", "key", "allow", "fix on this mac", "remove"]
        for widget in widgets {
            for action in widget.actions where action.confirm == .touchID {
                let text = (action.label + " " + action.reply).lowercased()
                #expect(words.contains { text.contains($0) }, "\(widget.id): \(action.label)")
            }
        }
    }

    @Test func thePhoneDrawsTheTopDozen() {
        #expect(ChiefWidgetCatalog.phone.count == ChiefWidgetCatalog.phoneCount)
        #expect(ChiefWidgetCatalog.phone.map(\.rank) == Array(1...ChiefWidgetCatalog.phoneCount))
    }

    /// The schema round-trips, so the same card JSON draws on both apps.
    @Test func widgetsRoundTripThroughJSON() throws {
        let data = try JSONEncoder().encode(widgets)
        #expect(try JSONDecoder().decode([ChiefWidget].self, from: data) == widgets)
    }
}
