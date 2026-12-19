import AppKit
package import CmuxNextBrowserImport
import CmuxNextDesign
package import Foundation

/// The column sheet (cx-d0d.65): a password CSV whose header names no website
/// or password column that cmux knows. The person matches the website,
/// username and password columns by the header's names; the sheet shows those
/// names and the row count only, never a value (``PasswordCSVHeader`` refuses
/// a first row that looks like a sign-in).
@MainActor
package struct PasswordCSVColumnSheet {
    package init() {}
    private static let url = "url", username = "username", password = "password", none = "none"

    /// The person's match, or nil when they cancelled.
    package static func choose(_ header: PasswordCSVHeader, fileName: String, bundle: Bundle) async -> PasswordCSVColumns? {
        let strings = PasswordCSVColumnStrings(bundle: bundle)
        let guide = PasswordCSVGuideStrings(bundle: bundle)
        let options = header.names.enumerated().map { index, name in
            CmuxDialogOption(label: name.isEmpty ? strings.unnamed(index + 1) : name, value: String(index))
        }
        let guess = guess(header.names)
        let spec = CmuxDialogSpec(usesTransientMaterial: true,
            title: strings.title,
            lines: [strings.message(fileName, rows: header.rows)],
            fields: [
                .choice(id: url, label: strings.website, options: options, selected: String(guess.url)),
                .choice(id: username, label: strings.username,
                        options: [CmuxDialogOption(label: strings.none, value: none)] + options,
                        selected: guess.username.map(String.init) ?? none),
                .choice(id: password, label: strings.password, options: options, selected: String(guess.password)),
            ],
            buttons: [CmuxDialogButton(id: "cancel", title: guide.cancel, role: .cancel),
                      CmuxDialogButton(id: "import", title: strings.importTitle, role: .default)],
            identifier: "cmux.dialog.passwordCSV.columns")
        let scope: CmuxDialogScope = (NSApp.mainWindow ?? NSApp.keyWindow).map { .window($0) } ?? .app
        let answer = await CmuxDialogCenter.shared.present(spec, in: scope)
        guard answer.button == "import", !answer.isDismissal,
              let urlColumn = answer.text(url).flatMap(Int.init), let passwordColumn = answer.text(password).flatMap(Int.init)
        else { return nil }
        return PasswordCSVColumns(url: urlColumn, username: answer.text(username).flatMap(Int.init), password: passwordColumn)
    }

    /// A first choice by name (a column named like "Site", "Login", "Secret"), else the first columns in order.
    static func guess(_ names: [String]) -> PasswordCSVColumns {
        let lower = names.map { $0.lowercased() }
        func first(_ words: [String], not taken: [Int?] = []) -> Int? {
            lower.indices.first { index in !taken.contains(index) && words.contains { lower[index].contains($0) } }
        }
        let password = first(["pass", "secret", "pwd", "key"]) ?? min(2, names.count - 1)
        let url = first(["url", "site", "web", "link", "address", "domain", "host", "uri"], not: [password])
            ?? names.indices.first { $0 != password } ?? 0
        let username = first(["user", "login", "mail", "account", "name"], not: [password, url])
        return PasswordCSVColumns(url: url, username: username, password: password)
    }
}

/// Strings of the column sheet (table Passwords).
nonisolated private struct PasswordCSVColumnStrings {
    let bundle: Bundle

    private func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "Passwords", bundle: bundle)
    }

    var title: String { t("passwords.csv.columns.title", "Match the Columns") }
    func message(_ file: String, rows: Int) -> String {
        String(format: t("passwords.csv.columns.message",
                         "cmux doesn’t know the columns of “%1$@” (rows: %2$lld). Choose the column that holds each part."),
               file, rows)
    }
    var website: String { t("passwords.csv.columns.website", "Website:") }
    var username: String { t("passwords.csv.columns.username", "Username:") }
    var password: String { t("passwords.csv.columns.password", "Password:") }
    var none: String { t("passwords.csv.columns.none", "None") }
    var importTitle: String { t("passwords.csv.columns.import", "Import") }
    func unnamed(_ number: Int) -> String {
        String(format: t("passwords.csv.columns.unnamed", "Column %lld"), number)
    }
}
