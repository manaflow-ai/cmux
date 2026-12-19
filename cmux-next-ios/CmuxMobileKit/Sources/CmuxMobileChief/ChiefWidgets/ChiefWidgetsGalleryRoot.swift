#if DEBUG && os(iOS)
import CmuxHomeCore
import CmuxMobileModel
import SwiftUI

/// DEBUG ONLY: the Chief widget mocks on the iPhone (plans/cmux-next/chief-widgets-DESIGN.md). The
/// top twelve use cases of ``ChiefWidgetCatalog``, each variant in a Chief chat: Chief's line, then the
/// glass card, the composer below. Buttons are live: a tap shows the reply the card would send.
///
/// Open it with `-cmux-mobile-chief-widgets [ID]` (no id: the index) plus
/// `-cmux-mobile-chief-widgets-variant N` (1 to 3) and `-cmux-mobile-gallery-appearance light|dark`,
/// or turn on the `chief.widgets` developer switch and relaunch. `ChiefWidgetsGalleryUITests`
/// captures every one, light and dark.
public struct ChiefWidgetsGalleryRoot: View {
    public static let argument = "-cmux-mobile-chief-widgets"
    public static let switchKey = DevSwitches.key("chief.widgets")

    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument) || UserDefaults.standard.string(forKey: switchKey) == "on"
    }

    let initial: String?
    let variant: Int
    let scheme: ColorScheme?

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        initial = value(after: Self.argument).flatMap { $0.hasPrefix("-") ? nil : $0 }
        variant = value(after: "-cmux-mobile-chief-widgets-variant").flatMap(Int.init) ?? 1
        let look = value(after: "-cmux-mobile-gallery-appearance")
        scheme = look == "dark" ? .dark : look == "light" ? .light : nil
    }

    public var body: some View {
        Group {
            if let initial, let useCase = ChiefWidgetCatalog.useCase(initial) {
                ChiefWidgetChatMock(useCase: useCase, variant: variant - 1)
            } else {
                NavigationStack {
                    List {
                        // visible-only: twelve fixed rows.
                        ForEach(ChiefWidgetCatalog.phone, id: \.id) { useCase in
                            Section {
                                ForEach(Array(useCase.variants.enumerated()), id: \.offset) { index, variant in
                                    NavigationLink {
                                        ChiefWidgetChatMock(useCase: useCase, variant: index)
                                    } label: {
                                        Text(verbatim: variant.name)
                                    }
                                }
                            } header: {
                                Text(verbatim: "\(useCase.rank). \(useCase.title)")
                            } footer: {
                                Text(verbatim: useCase.purpose)
                            }
                        }
                    }
                    .navigationTitle(Text(verbatim: "Chief Widgets"))
                }
            }
        }
        .preferredColorScheme(scheme)
    }
}

/// One variant in a Chief chat: wallpaper, Chief's line, the card, the reply a tap sent, the composer.
struct ChiefWidgetChatMock: View {
    let useCase: ChiefWidgetUseCase
    let variant: Int
    @State private var sent: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let current = useCase.variants[max(0, min(variant, useCase.variants.count - 1))]
        ZStack(alignment: .bottom) {
            ChiefWidgetWallpaper(dark: colorScheme == .dark).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Label { Text(verbatim: "Chief") } icon: { Image(systemName: "sparkle") }
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    ChiefWidgetLead(text: current.lead)
                    ChiefWidgetCard(widget: current.widget) { sent = $0 }
                    if let sent {
                        HStack {
                            Spacer()
                            Text(verbatim: sent).font(.body).foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 9)
                                .background(Color.accentColor, in: .rect(cornerRadius: 20, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 90)
            }
            composer
        }
        .safeAreaInset(edge: .top) { header }
        .overlay(alignment: .topLeading) {
            // The UI test waits for this before its screenshot.
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: "Ready"))
                .accessibilityIdentifier("chiefWidgets.ready.\(useCase.id).\(variant + 1)")
        }
    }

    private var header: some View {
        HStack {
            Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 40, height: 40)
                .glassEffect(.regular.interactive(), in: .circle)
            Spacer()
            Text(verbatim: "Chief").font(.headline).padding(.horizontal, 16).padding(.vertical, 9)
                .glassEffect(.regular, in: .rect(cornerRadius: 12, style: .continuous))
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.horizontal, 14)
    }

    private var composer: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus").font(.body.weight(.semibold)).frame(width: 40, height: 40)
                .glassEffect(.regular.interactive(), in: .circle)
            Text(verbatim: "Message Chief").foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).frame(height: 40)
                .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }
}

/// A chat wallpaper: soft fields of color, so the glass has something to bend.
struct ChiefWidgetWallpaper: View {
    let dark: Bool

    var body: some View {
        ZStack {
            (dark ? Color(red: 0.07, green: 0.08, blue: 0.11) : Color(red: 0.95, green: 0.95, blue: 0.97))
            RadialGradient(colors: [Color(red: 0.35, green: 0.55, blue: 1).opacity(dark ? 0.45 : 0.4), .clear],
                           center: UnitPoint(x: 0.1, y: 0.2), startRadius: 0, endRadius: 420)
            RadialGradient(colors: [Color(red: 1, green: 0.55, blue: 0.35).opacity(dark ? 0.42 : 0.38), .clear],
                           center: UnitPoint(x: 0.95, y: 0.5), startRadius: 0, endRadius: 380)
            RadialGradient(colors: [Color(red: 0.6, green: 0.4, blue: 0.95).opacity(dark ? 0.42 : 0.36), .clear],
                           center: UnitPoint(x: 0.4, y: 0.95), startRadius: 0, endRadius: 400)
        }
    }
}
#endif
