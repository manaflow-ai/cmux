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

    /// Touch ID / Face ID follows the action's typed risk, never its words: every step that asks for it has a
    /// risk, every risky step asks for it, and the glyph comes from the risk.
    @Test func biometricsFollowTheTypedRisk() {
        for widget in widgets {
            for action in widget.actions {
                #expect(action.requiresBiometrics == (action.risk != .none), "\(widget.id): \(action.label)")
                if action.requiresBiometrics {
                    #expect(action.glyph(faceID: false) == "touchid", "\(widget.id): \(action.label)")
                    #expect(action.glyph(faceID: true) == "faceid", "\(widget.id): \(action.label)")
                    // A step behind a proof is the card's one main button, never a quiet one beside it.
                    #expect(action.role != .secondary, "\(widget.id): \(action.label)")
                } else {
                    #expect(action.glyph(faceID: true) == action.symbol, "\(widget.id): \(action.label)")
                }
                // The catalog never hand-draws the biometric glyph: it comes from the risk only.
                #expect(action.symbol != "touchid" && action.symbol != "faceid", "\(widget.id): \(action.label)")
            }
        }
    }

    /// A destructive button always has a destructive risk, even when the card forgot to say so, in code and
    /// in JSON, so a delete can never skip the proof.
    @Test func aDestructiveButtonAlwaysNeedsTheProof() throws {
        let made = ChiefWidgetAction(id: "d", label: "Delete 2 machines", role: .destructive, reply: "delete")
        #expect(made.risk == .destructive && made.requiresBiometrics)
        let json = #"{"id":"d","label":"Delete 2 machines","role":"destructive","reply":"delete"}"#
        let decoded = try JSONDecoder().decode(ChiefWidgetAction.self, from: Data(json.utf8))
        #expect(decoded.risk == .destructive && decoded.requiresBiometrics)
        let quiet = try JSONDecoder().decode(ChiefWidgetAction.self, from: Data(#"{"id":"m","label":"Merge #1","role":"primary","reply":"merge"}"#.utf8))
        #expect(quiet.risk == .none && !quiet.requiresBiometrics)
        for widget in widgets {
            for action in widget.actions where action.role == .destructive {
                #expect(action.risk == .destructive, "\(widget.id): \(action.label)")
            }
        }
    }

    /// The gallery's risky steps, each by its typed risk: money, a delete, a credential. A step that is none
    /// of these (a merge, a production promote with rollback ready) asks for no proof.
    @Test func theGalleryTagsEachRiskyStep() {
        let risks = Dictionary(grouping: widgets.flatMap { w in w.actions.map { (w.id, $0) } }, by: { $0.1.risk })
        let ids = { (risk: ChiefWidgetAction.Risk) in Set(risks[risk, default: []].map(\.0)) }
        #expect(ids(.money).isSuperset(of: ["money-tiles", "money-slider", "cap"]), "\(ids(.money))")
        #expect(ids(.destructive).isSuperset(of: ["approve-card", "approve-compact"]), "\(ids(.destructive))")
        #expect(!ids(.secret).isEmpty)
        let promote = widgets.flatMap(\.actions).first { $0.reply == "promote to production" }
        #expect(promote?.requiresBiometrics == false)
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
