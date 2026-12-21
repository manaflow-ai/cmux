#if canImport(UIKit)
import CmuxMobileShare
import Foundation
import Observation
import UIKit

/// One thing the person shared, as the sheet shows it: its thumbnail while it is copied into the
/// share's folder, then ready (or failed with why).
public struct ShareSheetItem: Identifiable, Equatable {
    public enum State: Equatable {
        case loading
        case ready
        case failed(String)
    }

    public var id: String
    public var kind: ShareJob.Item.Kind
    public var name: String
    public var uti: String
    public var byteCount: Int64
    /// A video's length, as Photos writes it (`0:12`).
    public var duration: String?
    public var thumbnail: UIImage?
    /// Its file in the share's folder once copied.
    public var file: String?
    public var state: State

    public init(id: String = UUID().uuidString, kind: ShareJob.Item.Kind, name: String, uti: String = "public.data",
                byteCount: Int64 = 0, duration: String? = nil, thumbnail: UIImage? = nil, file: String? = nil,
                state: State = .loading) {
        self.id = id
        self.kind = kind
        self.name = name
        self.uti = uti
        self.byteCount = byteCount
        self.duration = duration
        self.thumbnail = thumbnail
        self.file = file
        self.state = state
    }

    public static func == (lhs: ShareSheetItem, rhs: ShareSheetItem) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.name == rhs.name && lhs.byteCount == rhs.byteCount
            && lhs.duration == rhs.duration && lhs.file == rhs.file && lhs.state == rhs.state
            && (lhs.thumbnail == nil) == (rhs.thumbnail == nil)
    }

    var jobItem: ShareJob.Item? {
        guard state == .ready, let file else { return nil }
        return ShareJob.Item(id: id, kind: kind, name: name, file: file, uti: uti, byteCount: byteCount)
    }
}

/// What the sheet does with a finished share: the extension writes it into the App Group and opens
/// cmux; a preview in the app pretends to.
@MainActor
public protocol ShareSheetHost: AnyObject {
    /// Writes the share's `job.json`: from now on the app sends it.
    func commit(_ job: ShareJob) async throws
    /// Records `destination` among the recents.
    func remember(_ destination: ShareDestination)
    /// Opens cmux on the share; false when the system did not open it.
    func openApp(for job: ShareJob) async -> Bool
    /// The person closed the sheet without sending.
    func cancel()
    /// The share was handed over; the sheet goes.
    func finish()
    /// Opens cmux on its own (sign in, pair a Mac): the extension then goes.
    func openAppAlone() async -> Bool
    /// The App Group's inbox the share's files go into (nil: this build has none), for the items
    /// added in the sheet with the attach menu.
    func inbox() async -> ShareInbox?
}

/// Something added in the sheet with the attach menu: a photo or video from the Photos picker or a
/// pasted image (an item provider, as a shared item is), or a file from the Files picker.
public enum ShareSheetSource {
    case provider(NSItemProvider)
    case file(URL)
}

/// The attach menu's pickers. No camera: an app extension cannot use it (App Extension
/// Programming Guide, "Some APIs Are Unavailable to App Extensions").
public enum ShareAttachPicker: String, Identifiable, Sendable {
    case photos
    case files
    public var id: String { rawValue }
}

@MainActor @Observable
public final class ShareSheetModel {
    /// Whether the build and the account can send a share at all.
    public enum Availability: Equatable {
        case ready
        /// No account on this phone.
        case signedOut
        /// Signed in, no Mac paired.
        case noMac
        /// The app never wrote a snapshot (this build never ran, or ran before the Share extension).
        case notOpenedYet
        /// The build is signed without the App Group: it cannot hand files to the app.
        case unsupportedBuild
    }

    public enum Phase: Equatable {
        case editing
        /// Writing the share and opening cmux.
        case sending
        /// Handed over; `opened` false when the system did not open cmux.
        case handedOff(opened: Bool)
        case failed(String)
    }

    /// Something to say above Send, in its order of importance.
    public enum Notice: Hashable {
        /// An item could not be read.
        case itemsFailed(count: Int)
        /// The destination's Mac was offline: the share waits for it.
        case macOffline(name: String)
        /// The list is what cmux knew this long ago.
        case stale
    }

    public let jobID: UUID
    public let snapshot: ShareSnapshot
    public let availability: Availability
    public var items: [ShareSheetItem]
    public var text: String
    public var query = ""
    public var selectedID: String?
    public var phase: Phase = .editing
    public private(set) var recents: ShareRecents
    /// The attach menu's picker on screen (Photos or Files), presented by the sheet.
    public var picking: ShareAttachPicker?
    @ObservationIgnored public weak var host: ShareSheetHost?
    /// The reads of items added in the sheet, cancelled with the sheet.
    @ObservationIgnored private var adding: [Task<Void, Never>] = []
    @ObservationIgnored let now: () -> Date

    public init(jobID: UUID = UUID(), snapshot: ShareSnapshot?, availability: Availability? = nil, recents: ShareRecents,
                items: [ShareSheetItem] = [], text: String = "", host: ShareSheetHost? = nil, now: @escaping () -> Date = Date.init) {
        self.jobID = jobID
        let snapshot = snapshot ?? .empty
        self.snapshot = snapshot
        self.availability = availability ?? Self.availability(of: snapshot)
        self.recents = recents
        self.items = items
        self.text = text
        self.host = host
        self.now = now
        // The latest destination is picked already: sharing to the same chat again is one tap.
        selectedID = ShareDirectory(destinations: snapshot.destinations, recents: recents, query: "").all.first?.id
    }

    static func availability(of snapshot: ShareSnapshot) -> Availability {
        if snapshot.writtenAt == .distantPast { return .notOpenedYet }
        switch snapshot.account {
        case .signedOut: return .signedOut
        case .noMac: return snapshot.destinations.contains { $0.kind == .chief } ? .ready : .noMac
        case .ready: return .ready
        }
    }

    public var directory: ShareDirectory {
        ShareDirectory(destinations: snapshot.destinations, recents: recents, query: query)
    }

    public var selected: ShareDestination? {
        snapshot.destinations.first { $0.id == selectedID }
    }

    public func select(_ destination: ShareDestination) {
        selectedID = destination.id
    }

    public func remove(_ item: ShareSheetItem) {
        items.removeAll { $0.id == item.id }
    }

    /// How many more items fit (the shared ones and the added ones share ``ShareLimits/maxItems``).
    public var room: Int { max(0, ShareLimits.maxItems - items.count) }
    public var isFull: Bool { room == 0 }

    /// Adds what was picked in the sheet after the items already there, as many as fit; each shows
    /// at once as a placeholder and is copied into the share's folder as a shared item is.
    @discardableResult public func add(_ sources: [ShareSheetSource]) -> Task<Void, Never>? {
        let taken: [(ShareSheetSource, ShareSheetItem)] = sources.compactMap { source -> (ShareSheetSource, ShareSheetItem)? in
            switch source {
            case .provider(let provider): ShareItemImport.placeholder(for: provider).map { (source, $0) }
            case .file(let url): (source, ShareItemImport.placeholder(forFile: url))
            }
        }
        .prefix(room)
        .map { $0 }
        guard !taken.isEmpty else { return nil }
        items.append(contentsOf: taken.map(\.1))
        let job = jobID
        let task = Task { [weak self] in
            let inbox = await self?.host?.inbox()
            for (source, placeholder) in taken {
                if Task.isCancelled { return }
                guard let inbox else { self?.update(ShareItemImport.failed(placeholder)); continue }
                let item: ShareSheetItem = switch source {
                case .provider(let provider): await ShareItemImport.load(provider, as: placeholder, into: inbox, job: job)
                case .file(let url): await ShareItemImport.load(fileAt: url, as: placeholder, into: inbox, job: job)
                }
                self?.update(item)
            }
        }
        adding.append(task)
        return task
    }

    /// Opens the attach menu's picker.
    public func pick(_ picker: ShareAttachPicker) {
        guard !isFull, phase != .sending else { return }
        picking = picker
    }

    /// The attach menu's Paste Image: the clipboard's images, added.
    public func pasteImages() {
        guard !isFull, phase != .sending else { return }
        add(ShareItemImport.pastedImageProviders().map(ShareSheetSource.provider))
    }

    /// Updates an item as its copy goes (the loader's callback).
    public func update(_ item: ShareSheetItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index] = item
    }

    public var isLoading: Bool { items.contains { $0.state == .loading } }
    var readyItems: [ShareSheetItem] { items.filter { $0.state == .ready } }
    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var notices: [Notice] {
        var out: [Notice] = []
        let failed = items.filter { if case .failed = $0.state { return true } else { return false } }.count
        if failed > 0 { out.append(.itemsFailed(count: failed)) }
        if let selected {
            if !snapshot.isOnline(selected) { out.append(.macOffline(name: selected.macName ?? "Mac")) }
        }
        if availability == .ready, now().timeIntervalSince(snapshot.writtenAt) > 24 * 3600 { out.append(.stale) }
        return out
    }

    public var canSend: Bool {
        guard availability == .ready, phase == .editing || isFailed, selected != nil, !isLoading else { return false }
        return !readyItems.isEmpty || !trimmedText.isEmpty
    }

    var isFailed: Bool { if case .failed = phase { return true } else { return false } }

    /// "3 photos, 1 video · 48 MB".
    public var summary: String {
        let photos = items.filter { $0.kind == .image }.count
        let videos = items.filter { $0.kind == .video }.count
        let files = items.filter { $0.kind == .file }.count
        var parts: [String] = []
        if photos > 0 { parts.append(ShareStrings.photos(photos)) }
        if videos > 0 { parts.append(ShareStrings.videos(videos)) }
        if files > 0 { parts.append(ShareStrings.files(files)) }
        let bytes = items.reduce(Int64(0)) { $0 + $1.byteCount }
        let list = ListFormatter.localizedString(byJoining: parts)
        guard bytes > 0 else { return list }
        return list + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The share as it goes to the app.
    public func job() -> ShareJob? {
        guard let selected else { return nil }
        let job = ShareJob(id: jobID, userID: snapshot.userID, destination: selected, text: trimmedText,
                           items: readyItems.compactMap(\.jobItem), createdAt: now())
        return job.isEmpty ? nil : job
    }

    public func send() async {
        guard canSend, let job = job(), let host else { return }
        phase = .sending
        do {
            try await host.commit(job)
        } catch {
            phase = .failed(ShareStrings.couldNotSave)
            return
        }
        host.remember(job.destination)
        recents.record(job.destination.id)
        let opened = await host.openApp(for: job)
        phase = .handedOff(opened: opened)
        if opened { host.finish() }
    }

    public func cancel() {
        adding.forEach { $0.cancel() }
        host?.cancel()
    }

    public func openCmux() async {
        _ = await host?.openAppAlone()
    }
}
#endif
