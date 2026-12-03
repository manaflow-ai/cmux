import CmuxDesignSystem
import CmuxDomain
import OSLog
import SwiftUI
import UIKit

/// "Version 1.0 (123) · tag", centered, text only, under Sign out.
struct VersionFooter: View {
    let build: BuildInfo

    var body: some View {
        let tag = build.tag.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }.flatMap { $0.isEmpty ? nil : $0 }
        Text(verbatim: "Version \(build.version) (\(build.build))" + (tag.map { " · \($0)" } ?? ""))
            .font(Typeface.legal)
            .foregroundStyle(Palette.label3)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, Sizing.versionFooterTop)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.version")
    }
}

/// About → Copy Logs: this app's own log from the last hour, with what build it is, on the
/// clipboard for a bug report. The row says "Copied" once it is there.
struct CopyLogsRow: View {
    let build: BuildInfo
    @State private var copying = false
    @State private var copied = false

    var body: some View {
        Button {
            copying = true
            let build = build
            Task {
                let text = await Task.detached(priority: .userInitiated) { PhoneLogs.report(build: build) }.value
                UIPasteboard.general.string = text
                copying = false
                copied = true
                Haptics.copy()
            }
        } label: {
            HStack {
                SettingsLabel("Copy Logs", symbol: "doc.on.clipboard", value: copied ? "Copied" : nil)
                if copying {
                    Spacer()
                    Spinner()
                }
            }
        }
        .disabled(copying)
        .accessibilityIdentifier("settings.copyLogs")
    }
}

/// The text Copy Logs puts on the clipboard. Read off the main thread; private values stay
/// redacted by the system.
enum PhoneLogs {
    /// The subsystem every module of the app logs under.
    static let subsystem = "dev.cmux.mobile"

    /// The last hour of this process's entries, oldest first, at most `limit`.
    nonisolated static func report(build: BuildInfo, limit: Int = 800) -> String {
        var first = "cmux \(build.version) (\(build.build)) \(Bundle.main.bundleIdentifier ?? "?")"
        if let tag = build.tag { first += " tag \(tag)" }
        if let commit = build.commit { first += " commit \(commit)" }
        var lines = [first, "iOS \(ProcessInfo.processInfo.operatingSystemVersionString)", ""]
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            // Every entry of this process, filtered here: a store predicate dropped every entry on
            // the iOS 26.5 simulator.
            let since = Date().addingTimeInterval(-3600)
            var kept: [String] = []
            let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            for case let entry as OSLogEntryLog in try store.getEntries(at: store.position(date: since))
            where entry.subsystem == subsystem && entry.date >= since {
                kept.append("\(entry.date.formatted(stamp)) [\(entry.category)] \(entry.composedMessage)")
            }
            kept = Array(kept.suffix(limit))
            lines += kept.isEmpty ? ["No log entries in the last hour."] : kept
        } catch {
            lines.append("The log could not be read: \(error.localizedDescription)")
        }
        return lines.joined(separator: "\n")
    }
}

/// About → Acknowledgements: the third-party software in the app, each with its license and a
/// link to its source.
struct AcknowledgementsScreen: View {
    var body: some View {
        List {
            ForEach(Acknowledgement.groups) { group in
                Section {
                    ForEach(group.items) { item in
                        AcknowledgementRow(item: item)
                    }
                } header: {
                    Text(verbatim: group.title)
                }
            }
        }
        .settingsPage("Acknowledgements")
    }
}

private struct AcknowledgementRow: View {
    let item: Acknowledgement

    var body: some View {
        Link(destination: item.url) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack {
                    Text(verbatim: item.name).font(Typeface.rowTitle).foregroundStyle(Palette.label)
                    Spacer(minLength: Spacing.s)
                    Text(verbatim: item.license).font(Typeface.meta).foregroundStyle(Palette.label2)
                }
                Text(verbatim: item.use).font(Typeface.meta).foregroundStyle(Palette.label2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One piece of third-party software in the app: the terminal, the connection library's crates,
/// sign-in, and the web renderer.
struct Acknowledgement: Identifiable, Sendable {
    let name: String
    let license: String
    let use: String
    let url: URL

    var id: String { name }

    struct Group: Identifiable, Sendable {
        let title: String
        let items: [Acknowledgement]

        var id: String { title }
    }

    private init?(_ name: String, _ license: String, _ use: String, _ url: String) {
        guard let url = URL(string: url) else { return nil }
        self.name = name
        self.license = license
        self.use = use
        self.url = url
    }

    static let groups: [Group] = [
        Group(title: "Terminal", items: [
            Acknowledgement("Ghostty", "MIT", "Terminal emulation and rendering", "https://github.com/ghostty-org/ghostty"),
        ].compactMap(\.self)),
        Group(title: "Connection", items: [
            Acknowledgement("webrtc-rs", "MIT or Apache 2.0", "WebRTC data channels to your Mac", "https://github.com/webrtc-rs/webrtc"),
            Acknowledgement("BoringTun", "BSD 3-Clause", "WireGuard® protocol", "https://github.com/cloudflare/boringtun"),
            Acknowledgement("smoltcp", "0BSD", "TCP/IP inside the WireGuard tunnel", "https://github.com/smoltcp-rs/smoltcp"),
            Acknowledgement("x25519-dalek", "BSD 3-Clause", "Key exchange", "https://github.com/dalek-cryptography/curve25519-dalek"),
            Acknowledgement("rustls", "Apache 2.0, ISC or MIT", "TLS", "https://github.com/rustls/rustls"),
            Acknowledgement("ring", "Apache 2.0 and ISC", "Cryptography", "https://github.com/briansmith/ring"),
            Acknowledgement("Tokio", "MIT", "Asynchronous runtime", "https://github.com/tokio-rs/tokio"),
            Acknowledgement("reqwest", "MIT or Apache 2.0", "HTTP client", "https://github.com/seanmonstar/reqwest"),
            Acknowledgement("tokio-tungstenite", "MIT", "WebSockets", "https://github.com/snapview/tokio-tungstenite"),
            Acknowledgement("ip_network", "BSD 2-Clause", "Tunnel addressing", "https://github.com/JakubOnderka/ip_network"),
            Acknowledgement("Serde", "MIT or Apache 2.0", "Serialization", "https://github.com/serde-rs/serde"),
            Acknowledgement("UniFFI", "MPL 2.0", "Swift bindings for the connection library", "https://github.com/mozilla/uniffi-rs"),
        ].compactMap(\.self)),
        Group(title: "Sign-in", items: [
            Acknowledgement("Stack Auth Swift SDK", "MIT", "Sign-in", "https://github.com/stack-auth/stack-auth"),
            Acknowledgement("swift-crypto", "Apache 2.0", "Cryptography for sign-in", "https://github.com/apple/swift-crypto"),
            Acknowledgement("swift-asn1", "Apache 2.0", "Used by swift-crypto", "https://github.com/apple/swift-asn1"),
        ].compactMap(\.self)),
        Group(title: "Rendering", items: [
            Acknowledgement("marked", "MIT", "Markdown", "https://github.com/markedjs/marked"),
            Acknowledgement("Temml", "MIT", "Math", "https://github.com/ronkok/Temml"),
            Acknowledgement("highlight.js", "BSD 3-Clause", "Code highlighting", "https://github.com/highlightjs/highlight.js"),
            Acknowledgement("Geist", "SIL OFL 1.1", "The welcome screen's wordmark", "https://github.com/vercel/geist-font"),
        ].compactMap(\.self)),
    ]
}
