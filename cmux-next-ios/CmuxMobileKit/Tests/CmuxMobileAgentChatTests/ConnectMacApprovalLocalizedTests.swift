#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileDesign

/// Connect your Mac's approval row ("Allow this iPhone on Studio", "Can't reach Studio", "Make sure cmux is open on
/// your Mac") drew a LocalizedStringKey with `Text(key)` and no bundle: the key was looked up in the app's bundle,
/// which has no catalog, so setup read English on a German phone even for keys the Design catalog had. The row now
/// draws from the Design catalog, which has every state's key; the agent chip and the team icon editor likewise.
@MainActor @Suite struct ConnectMacApprovalLocalizedTests {
    static let designKeys = [
        "Connecting to %@…", "Allow this %@ on %@", "%@ didn't allow this %@", "Can't reach %@", "Sign in again to reach %@",
        "Couldn't connect to %@", "%@ is ready", "Look for cmux on your Mac", "Ask again, then click Allow on the Mac",
        "Make sure cmux is open on your Mac", "This %@'s session ended: sign out, then sign in",
        // The row's button, drawn with `Button(action.title)` (app bundle) before 2026-12-17; RetryButton's title too.
        "Try Again", "Ask Again",
    ]

    @Test func everyApprovalStateIsTranslated() throws {
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(PullDownSearchText.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in Self.designKeys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
    }

    @Test func germanPutsTheNamesInPlace() throws {
        let german = try #require(PullDownSearchText.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let allow = german.localizedString(forKey: "Allow this %@ on %@", value: "-", table: nil)
        #expect(String(format: allow, "iPhone", "Studio") == "Erlaube dieses iPhone auf Studio")
        let refused = german.localizedString(forKey: "%@ didn't allow this %@", value: "-", table: nil)
        #expect(String(format: refused, "Studio", "iPhone") == "Studio hat dieses iPhone nicht erlaubt")
    }

    /// RetryButton("Try Again") drew `Text(key)` with no bundle, so every Try Again (agent chats list, slash
    /// commands, paged lists, Connect your Mac) read English; its key now resolves in the Design catalog.
    @Test func tryAgainIsTranslated() throws {
        let german = try #require(PullDownSearchText.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(german.localizedString(forKey: "Try Again", value: "-", table: nil) == "Erneut versuchen")
        #expect(german.localizedString(forKey: "Ask Again", value: "-", table: nil) == "Erneut fragen")
    }

    @Test func theAgentChipIsTranslated() throws {
        let german = try #require(ChatSpokenCounts.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(german.localizedString(forKey: "unverified", value: "-", table: nil) == "nicht verifiziert")
    }
}
#endif
