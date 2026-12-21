#if canImport(UIKit)
import CmuxMobileChief
import CmuxMobileShare
import CmuxMobileShareUI
import SwiftUI

/// Over every screen of the signed-in shell: the share on its way (ShareDeliveries) in a banner under
/// the status bar. Attaches the deliveries to the shell, which sends what waited.
struct ShareDeliveryHost: ViewModifier {
    let shell: ShellModel

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                ShareDeliveryOverlay()
            }
            .onAppear { ShareDeliveries.shared.attach(shell: shell) }
            #if DEBUG
            .modifier(SharePreviewSheet())
            #endif
    }
}

/// Reads the deliveries alone, so a byte of progress redraws the banner and nothing under it.
private struct ShareDeliveryOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let deliveries = ShareDeliveries.shared
        if let shown = deliveries.shown {
            ShareDeliveryBanner(delivery: shown, more: max(0, deliveries.deliveries.count - 1),
                                retry: { deliveries.retry(shown.id) },
                                dismiss: { withAnimation(reduceMotion ? nil : .snappy) { deliveries.dismiss(shown.id) } },
                                open: { deliveries.open(shown.id) })
                .shareLook(ShareSnapshots.look())
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(reduceMotion ? nil : .snappy, value: shown.phase)
        }
    }
}

#if DEBUG
/// DEBUG and Demo builds: the Share sheet in each state, and the delivery banner in each phase, from a
/// link (`cmux-dev://share-preview?state=multi&scheme=dark`, `cmux-dev://share-delivery?phase=uploading`),
/// for screenshots and UI tests. The sheet is the extension's own view and model over sample data; Send
/// hands the share to the app's real deliveries as the extension does.
@MainActor @Observable
final class SharePreview {
    static let shared = SharePreview()

    struct Shown: Identifiable {
        let id = UUID()
        let model: ShareSheetModel
        let scheme: ColorScheme?
    }

    var shown: Shown?
    @ObservationIgnored private var host: PreviewHost?

    func open(host name: String, query: [String: String]) {
        let scheme: ColorScheme? = switch query["scheme"] { case "dark": .dark; case "light": .light; default: nil }
        if name == "share-delivery" {
            ShareDeliveries.shared.showForPreview(SharePreviewData.delivery(query["phase"] ?? "uploading", to: query["to"]))
            return
        }
        let host = PreviewHost(preview: self)
        self.host = host
        let model = SharePreviewData.model(query["state"] ?? "multi", query: query["query"], host: host)
        shown = Shown(model: model, scheme: scheme)
    }

    func close() { shown = nil }

    @MainActor
    final class PreviewHost: ShareSheetHost {
        weak var preview: SharePreview?

        init(preview: SharePreview) { self.preview = preview }

        func commit(_ job: ShareJob) async throws {
            // As the extension writes it: into the App Group, for the app's deliveries.
            guard let space = await ShareSpace.resolved() else { throw CocoaError(.featureUnsupported) }
            try space.inbox.commit(job)
        }

        func remember(_ destination: ShareDestination) {}
        func openApp(for job: ShareJob) async -> Bool {
            preview?.close()
            ShareDeliveries.shared.drain()
            return true
        }
        func cancel() { preview?.close() }
        func finish() { preview?.close() }
        func openAppAlone() async -> Bool { preview?.close(); return true }
        func inbox() async -> ShareInbox? { await ShareSpace.resolved()?.inbox }
    }
}

struct SharePreviewSheet: ViewModifier {
    @State private var preview = SharePreview.shared

    func body(content: Content) -> some View {
        content.sheet(item: $preview.shown) { shown in
            ShareSheetView(model: shown.model)
                .preferredColorScheme(shown.scheme)
                .presentationDetents([.large])
        }
    }
}

/// The sample shares the preview shows: photos, a video, a PDF, Chief, agents and terminals.
@MainActor
enum SharePreviewData {
    static let now = Date()

    static var destinations: [ShareDestination] {
        [
            .chief(macID: "mac-studio", macName: "Mac Studio", avatar: ChiefSources.shared.primary.avatar),
            ShareDestination(id: "agent:mac-studio:w1:a1", kind: .agent, title: "Fix the login redirect", workspaceTitle: "web",
                             macID: "mac-studio", macName: "Mac Studio", workspaceID: "w1", tabID: "a1", harness: "claude",
                             activityAt: now.addingTimeInterval(-120), workspaceIcon: "globe", workspacePlace: "fix/login-redirect"),
            ShareDestination(id: "agent:mac-studio:w2:a2", kind: .agent, title: "Release notes for 1.3", workspaceTitle: "docs",
                             macID: "mac-studio", macName: "Mac Studio", workspaceID: "w2", tabID: "a2", harness: "codex",
                             activityAt: now.addingTimeInterval(-900), workspaceIcon: "📝", workspacePlace: "main"),
            ShareDestination(id: "agent:mbp:w3:a3", kind: .agent, title: "Onboarding screens", workspaceTitle: "ios",
                             macID: "mbp", macName: "MacBook Pro", workspaceID: "w3", tabID: "a3", harness: "claude",
                             activityAt: now.addingTimeInterval(-3600), workspacePlace: "ios-onboarding"),
            ShareDestination(id: "terminal:mac-studio:w1:t1", kind: .terminal, title: "zsh", workspaceTitle: "web",
                             macID: "mac-studio", macName: "Mac Studio", workspaceID: "w1", tabID: "t1",
                             activityAt: now.addingTimeInterval(-120), workspaceIcon: "globe", workspacePlace: "fix/login-redirect"),
            ShareDestination(id: "terminal:mbp:w3:t2", kind: .terminal, title: "xcodebuild", workspaceTitle: "ios",
                             macID: "mbp", macName: "MacBook Pro", workspaceID: "w3", tabID: "t2",
                             activityAt: now.addingTimeInterval(-3600), workspacePlace: "ios-onboarding"),
        ]
    }

    static func snapshot(account: ShareSnapshot.Account = .ready, offline: Bool = false, age: TimeInterval = 60) -> ShareSnapshot {
        ShareSnapshot(account: account, userID: nil,
                      macs: [.init(id: "mac-studio", name: "Mac Studio", isOnline: !offline), .init(id: "mbp", name: "MacBook Pro", isOnline: false)],
                      destinations: account == .ready ? destinations : [], writtenAt: now.addingTimeInterval(-age),
                      look: ShareSnapshots.look())
    }

    static func photo(_ index: Int, hue: Double) -> UIImage {
        let size = CGSize(width: 228, height: 228)
        return UIGraphicsImageRenderer(size: size).image { context in
            let colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor,
                          UIColor(hue: hue + 0.08, saturation: 0.75, brightness: 0.55, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            let symbol = UIImage(systemName: ["mountain.2.fill", "sun.max.fill", "leaf.fill", "building.2.fill"][index % 4])?
                .withTintColor(.white.withAlphaComponent(0.85), renderingMode: .alwaysOriginal)
            symbol?.draw(in: CGRect(x: 64, y: 64, width: 100, height: 100))
        }
    }

    static func items(_ kinds: [ShareJob.Item.Kind], loading: Bool = false, failed: Bool = false) -> [ShareSheetItem] {
        kinds.enumerated().map { index, kind in
            switch kind {
            case .image:
                ShareSheetItem(kind: .image, name: "IMG_\(4210 + index).HEIC", uti: "public.heic", byteCount: 2_400_000 + Int64(index) * 310_000,
                               thumbnail: photo(index, hue: [0.58, 0.08, 0.32, 0.75][index % 4]), file: "x",
                               state: loading && index == kinds.count - 1 ? .loading : failed && index == 1 ? .failed("Couldn’t read") : .ready)
            case .video:
                ShareSheetItem(kind: .video, name: "IMG_4300.MOV", uti: "com.apple.quicktime-movie", byteCount: 184_000_000,
                               duration: "1:24", thumbnail: photo(index, hue: 0.9), file: "x", state: .ready)
            case .file:
                ShareSheetItem(kind: .file, name: "Crash report.pdf", uti: "com.adobe.pdf", byteCount: 420_000, file: "x", state: .ready)
            }
        }
    }

    static func model(_ state: String, query: String?, host: ShareSheetHost) -> ShareSheetModel {
        var recents = ShareRecents()
        recents.record("terminal:mac-studio:w1:t1", at: now.addingTimeInterval(-50))
        recents.record("agent:mac-studio:w1:a1", at: now)
        let (snapshot, items, text, availability, selected): (ShareSnapshot, [ShareSheetItem], String, ShareSheetModel.Availability?, String?) = switch state {
        case "single": (self.snapshot(), self.items([.image]), "", nil, nil)
        case "multi": (self.snapshot(), self.items([.image, .image, .image, .video]), "", nil, nil)
        case "text": (self.snapshot(), self.items([.image, .image]), "The button overlaps the tab bar on iPhone SE. Can you fix the layout?", nil, nil)
        case "video": (self.snapshot(), self.items([.video]), "Repro of the scroll jump", nil, "agent:mac-studio:w2:a2")
        case "file": (self.snapshot(), self.items([.file]), "", nil, "terminal:mac-studio:w1:t1")
        case "chief": (self.snapshot(), self.items([.image, .image]), "What do you make of this?", nil, ShareDestination.chiefID)
        case "loading": (self.snapshot(), self.items([.image, .image, .image], loading: true), "", nil, nil)
        case "failed-item": (self.snapshot(), self.items([.image, .image, .image], failed: true), "", nil, nil)
        case "offline": (self.snapshot(offline: true), self.items([.image, .video]), "", nil, "agent:mbp:w3:a3")
        case "stale": (self.snapshot(age: 3 * 86400), self.items([.image]), "", nil, nil)
        case "signed-out": (self.snapshot(account: .signedOut), [], "", nil, nil)
        case "no-mac": (self.snapshot(account: .noMac), [], "", nil, nil)
        case "not-opened": (ShareSnapshot.empty, [], "", nil, nil)
        case "unsupported": (self.snapshot(), [], "", .unsupportedBuild, nil)
        default: (self.snapshot(), self.items([.image, .image]), "", nil, nil)
        }
        let model = ShareSheetModel(snapshot: snapshot, availability: availability, recents: recents, items: items, text: text, host: host)
        if let selected { model.selectedID = selected }
        if let query { model.query = query }
        if state == "handed-off" { model.phase = .handedOff(opened: false) }
        if state == "save-failed" { model.phase = .failed(ShareStrings.couldNotSave) }
        return model
    }

    static func delivery(_ phase: String, to: String?) -> ShareDelivery {
        let destination = destinations.first { $0.id == to } ?? destinations[1]
        let job = ShareJob(id: UUID(uuidString: "00000000-0000-0000-0000-00000000a11e")!, userID: nil, destination: destination,
                           text: "Look at these", items: [
                               .init(kind: .image, name: "IMG_4210.HEIC", file: "a", uti: "public.heic", byteCount: 2_400_000),
                               .init(kind: .image, name: "IMG_4211.HEIC", file: "b", uti: "public.heic", byteCount: 2_700_000),
                               .init(kind: .video, name: "IMG_4300.MOV", file: "c", uti: "com.apple.quicktime-movie", byteCount: 184_000_000),
                           ])
        let total = job.byteCount
        let value: ShareDelivery.Phase = switch phase {
        case "queued": .queued
        case "waiting": .waiting(mac: destination.macName ?? "Mac")
        case "preparing": .preparing(0.4)
        case "sending": .sending
        case "sent": .sent
        case "failed": .failed(ShareStrings.failureMac("the upload folder is not writable"))
        case "too-large": .failed(ShareStrings.failureVideoTooLarge)
        default: .uploading(sent: total * 62 / 100, total: total)
        }
        return ShareDelivery(job: job, phase: value)
    }
}
#endif
#endif
