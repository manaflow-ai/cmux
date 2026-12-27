#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationUI
import CmuxMobileAgentChat
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileShare
import CmuxMobileShareUI
import CmuxMobileTransport
import Foundation
import Observation
import os
import UIKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "share")

/// Sends what the Share extension handed over (verify/share-extension.md). The extension writes a
/// job into the App Group and opens the app; this claims it into the app's own container
/// (``ShareJobStore``) and sends it the way the app's own composers do:
///
/// - Chief: one message with the photos, videos (Chief's 720p rule) and files, through
///   ``ChiefSession/send(_:asksForAlerts:)``, whose outbox waits for the Mac and resends.
/// - An agent's chat: its files uploaded to the Mac first (the bar shows their bytes), then one
///   prompt with the photos inline and the files by their paths on the Mac.
/// - A terminal: every item uploaded to the tab's folder, then the message and their quoted paths
///   as one bracketed paste, always followed by Return: an agent CLI there takes it as a prompt, a
///   shell runs it.
///
/// One share is sent at a time, in the order they came. A share whose Mac is offline waits
/// (``ShareDelivery/Phase/waiting(mac:)``) and goes when its Mac comes back; a failed one stays
/// until Retry or dismissed, also across launches. Nothing is sent while the app is locked
/// (Require Face ID) or not in front.
@MainActor @Observable
public final class ShareDeliveries {
    public static let shared = ShareDeliveries()

    public private(set) var deliveries: [ShareDelivery] = []
    /// The share shown in the banner: the one running, else the newest that waits or finished.
    public var shown: ShareDelivery? {
        deliveries.first { $0.id == running } ?? deliveries.last { !$0.isFinished } ?? deliveries.last
    }

    @ObservationIgnored weak var shell: ShellModel?
    @ObservationIgnored private var running: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var dismissals: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let jobs: ShareJobStore? = ShareJobStore.app

    /// How long a sent share's banner stays.
    static let sentBannerTime: Duration = .seconds(5)

    init() {}

    /// The signed-in shell is up: send what waited (also shares left from an earlier launch).
    func attach(shell: ShellModel) {
        guard self.shell !== shell else { drain(); return }
        self.shell = shell
        epoch &+= 1
        if let jobs {
            let kept = jobs.all()
            for job in kept where !deliveries.contains(where: { $0.id == job.id }) {
                deliveries.append(ShareDelivery(job: job))
            }
        }
        drain()
    }

    /// The extension's inbox, and anything waiting: on launch, when a share link opens the app, and
    /// on each return to the foreground.
    public func drain() {
        guard let jobs, shell?.auth.isSignedIn == true, !draining else { pump(); return }
        draining = true
        let epoch = epoch
        Task {
            let claimed: [ShareJob] = await {
                guard let space = await ShareSpace.resolved() else { return [] }
                return await Task.detached(priority: .userInitiated) { space.inbox.claimAll(into: jobs) }.value
            }()
            draining = false
            guard epoch == self.epoch else { return }
            for job in claimed where !deliveries.contains(where: { $0.id == job.id }) {
                log.info("share \(job.id, privacy: .public): \(job.items.count, privacy: .public) item(s) to a \(job.destination.kind.rawValue, privacy: .public)")
                deliveries.append(ShareDelivery(job: job))
            }
            pump()
        }
    }

    /// The app became active or unlocked.
    func appStateChanged() { pump() }

    public func retry(_ id: UUID) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }), deliveries[index].isFinished else { return }
        dismissals.removeValue(forKey: id)?.cancel()
        deliveries[index].phase = .queued
        pump()
    }

    /// Dismissed from the banner: a failed or waiting share is dropped with its files.
    public func dismiss(_ id: UUID) {
        if running == id {
            task?.cancel()
            running = nil
        }
        dismissals.removeValue(forKey: id)?.cancel()
        deliveries.removeAll { $0.id == id }
        jobs?.remove(id)
        pump()
    }

    /// Opens the share's chat, Chief or terminal.
    public func open(_ id: UUID) {
        guard let delivery = deliveries.first(where: { $0.id == id }), let shell else { return }
        let destination = delivery.job.destination
        switch destination.kind {
        case .chief:
            shell.open(target: .chief(conversationID: nil))
        case .agent:
            guard let workspaceID = destination.workspaceID, let tabID = destination.tabID else { return }
            shell.open(target: .chat(AgentChatDestination(workspaceID: workspaceID, tabID: tabID)))
        case .terminal:
            guard let workspaceID = destination.workspaceID else { return }
            shell.open(target: .workspace(id: workspaceID, tabID: destination.tabID))
        }
        if delivery.phase == .sent { deliveries.removeAll { $0.id == id } }
    }

    /// Sign-out: no share of this account is sent later, and its files go.
    func signedOut() {
        epoch &+= 1
        task?.cancel()
        task = nil
        running = nil
        deliveries.removeAll()
        dismissals.values.forEach { $0.cancel() }
        dismissals.removeAll()
        shell = nil
        let jobs = jobs
        Task.detached(priority: .utility) {
            jobs?.removeAll()
            guard let space = await ShareSpace.resolved(timeout: .seconds(60)) else { return }
            space.removeAll()
            // The sheet then asks to sign in instead of listing the last account's chats.
            try? space.snapshot.write(ShareSnapshot(account: .signedOut, userID: nil, macs: [], destinations: []))
        }
    }

    // MARK: Sending

    private func pump() {
        guard running == nil, let shell, shell.auth.isSignedIn,
              UIApplication.shared.applicationState == .active, !NotificationRouter.shared.appLocked,
              let index = deliveries.firstIndex(where: { $0.phase == .queued || isWaiting($0.phase) }) else { return }
        let delivery = deliveries[index]
        if let mac = offlineMac(for: delivery.job.destination, shell: shell) {
            set(delivery.id, .waiting(mac: mac))
            // Goes when the Mac's state changes (it comes online, or the link comes up).
            watchMacs(shell)
            if let next = deliveries.firstIndex(where: { $0.phase == .queued }) , next != index { start(deliveries[next], shell: shell) }
            return
        }
        start(delivery, shell: shell)
    }

    private func start(_ delivery: ShareDelivery, shell: ShellModel) {
        running = delivery.id
        let epoch = epoch
        task = Task {
            let outcome = await self.send(delivery.job, shell: shell)
            guard epoch == self.epoch, self.running == delivery.id else { return }
            self.running = nil
            self.task = nil
            switch outcome {
            case .sent:
                log.info("share \(delivery.id, privacy: .public): sent")
                self.set(delivery.id, .sent)
                self.jobs?.remove(delivery.id)
                self.dismissals[delivery.id] = Task {
                    try? await Task.sleep(for: Self.sentBannerTime)
                    guard !Task.isCancelled else { return }
                    self.deliveries.removeAll { $0.id == delivery.id && $0.phase == .sent }
                }
            case .waiting(let mac):
                log.info("share \(delivery.id, privacy: .public): waiting for its Mac")
                self.set(delivery.id, .waiting(mac: mac))
                self.watchMacs(shell)
            case .failed(let message):
                log.error("share \(delivery.id, privacy: .public): not sent")
                self.set(delivery.id, .failed(message))
            }
            self.pump()
        }
    }

    enum Outcome: Equatable {
        case sent
        case waiting(String)
        case failed(String)
    }

    private func isWaiting(_ phase: ShareDelivery.Phase) -> Bool {
        if case .waiting = phase { return true } else { return false }
    }

    private func set(_ id: UUID, _ phase: ShareDelivery.Phase) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        deliveries[index].phase = phase
    }

    /// The destination's Mac by name when the account lists it offline (Chief: its outbox waits).
    private func offlineMac(for destination: ShareDestination, shell: ShellModel) -> String? {
        guard destination.kind != .chief, let macID = destination.macID, shell.live != nil else { return nil }
        guard let mac = shell.store.teams.flatMap(\.macs).first(where: { $0.id == macID }) else { return nil }
        if mac.isOnline || shell.live?.isLinked(macID: macID) == true { return nil }
        return mac.name
    }

    /// Re-checks waiting shares when the account's Macs change (one comes online).
    private func watchMacs(_ shell: ShellModel) {
        withObservationTracking {
            _ = shell.store.teams
            _ = shell.store.macConnection
        } onChange: {
            Task { @MainActor [weak self] in self?.pump() }
        }
    }

    private func send(_ job: ShareJob, shell: ShellModel) async -> Outcome {
        if let owner = job.userID, let user = shell.auth.user?.id, owner != user {
            jobs?.remove(job.id)
            return .failed(ShareStrings.failureOtherAccount)
        }
        #if DEBUG
        if shell.auth.isMock { return await mockSend(job) }
        #endif
        switch job.destination.kind {
        case .chief: return await sendToChief(job)
        case .agent: return await sendToAgent(job, shell: shell)
        case .terminal: return await sendToTerminal(job, shell: shell)
        }
    }

    private func files(_ job: ShareJob) -> [(ShareJob.Item, URL)] {
        job.items.compactMap { item in jobs?.file(of: item, in: job).map { (item, $0) } }
    }

    private func sendToChief(_ job: ShareJob) async -> Outcome {
        set(job.id, .sending)
        var images: [ConversationComposeImage] = []
        var pending: [ConversationPendingFile] = []
        for (item, url) in files(job) {
            switch item.kind {
            case .image:
                guard let image = await ShareMedia.composeImage(at: url) else { return .failed(ShareStrings.failureUnreadable) }
                images.append(image)
            case .video:
                set(job.id, .preparing(0))
                let id = job.id
                do {
                    pending.append(try await ConversationVideoPreparation.prepare(fileURL: url, name: item.name) { value in
                        Task { @MainActor [weak self] in self?.set(id, .preparing(value)) }
                    })
                } catch ConversationVideoPreparation.Failure.tooLarge {
                    return .failed(ShareStrings.failureVideoTooLarge)
                } catch {
                    return .failed(ShareStrings.failureUnreadable)
                }
                set(job.id, .sending)
            case .file:
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .failed(ShareStrings.failureUnreadable) }
                pending.append(ConversationPendingFile(data: data, name: item.name))
            }
        }
        let message = ConversationComposeMessage(text: job.text, images: images, audio: nil, files: pending)
        let chief = ChiefSources.shared.primary
        if let refusal = chief.sendRefusal(for: message) { return .failed(refusal.chiefText) }
        return chief.send(message) ? .sent : .failed(ShareStrings.failureChief)
    }

    private func sendToAgent(_ job: ShareJob, shell: ShellModel) async -> Outcome {
        guard let workspaceID = job.destination.workspaceID, let tabID = job.destination.tabID,
              let workspace = shell.store.workspace(id: workspaceID),
              let tab = workspace.tabs.first(where: { $0.id == tabID }) else { return .failed(ShareStrings.failureGone) }
        let macName = shell.store.teams.flatMap(\.macs).first { $0.id == workspace.macID }?.name ?? job.destination.macName ?? "Mac"
        let chat = AgentSessionDirectory.shared.store(workspace: workspace, tab: tab, macName: macName)
        var attachments: [AgentAttachment] = []
        let uploads = files(job).filter { $0.0.kind != .image }
        let total = uploads.reduce(Int64(0)) { $0 + $1.0.byteCount }
        var done: Int64 = 0
        for (item, url) in files(job) {
            if item.kind == .image, let image = await ShareMedia.agentImage(at: url, name: item.name) {
                attachments.append(image)
                continue
            }
            guard let uploader = chat.uploads.uploader else {
                // No link to upload through yet: the prompt streams the file itself as it sends.
                attachments.append(AgentAttachment(kind: .file, name: item.name, fileURL: url, byteCount: Int(item.byteCount)))
                continue
            }
            set(job.id, .uploading(sent: done, total: total))
            let base = done
            let id = job.id
            do {
                let path = try await uploader(.file(url), item.name) { sent, _ in
                    Task { @MainActor [weak self] in self?.set(id, .uploading(sent: base + Int64(sent), total: total)) }
                }
                attachments.append(AgentAttachment(kind: .file, name: item.name, byteCount: Int(item.byteCount), macPath: path))
            } catch {
                return outcome(of: error, macName: macName)
            }
            done += item.byteCount
        }
        set(job.id, .sending)
        return chat.send(prompt: job.text, attachments: attachments) != nil ? .sent : .failed(ShareStrings.failureChief)
    }

    private func sendToTerminal(_ job: ShareJob, shell: ShellModel) async -> Outcome {
        guard let live = shell.live, let tabID = job.destination.tabID else { return .waiting(job.destination.macName ?? "Mac") }
        let macID = job.destination.macID
        let macName = job.destination.macName ?? "Mac"
        let uploader = live.terminalUploader(tabID: tabID, macID: macID)
        let total = job.byteCount
        var done: Int64 = 0
        var paths: [String] = []
        for (item, url) in files(job) {
            set(job.id, .uploading(sent: done, total: total))
            let base = done
            let id = job.id
            do {
                paths.append(try await uploader(.file(url), item.name) { sent, _ in
                    Task { @MainActor [weak self] in self?.set(id, .uploading(sent: base + Int64(sent), total: total)) }
                })
            } catch {
                return outcome(of: error, macName: macName)
            }
            done += item.byteCount
        }
        set(job.id, .sending)
        let send = ShareMedia.terminalSend(paths: paths, text: job.text)
        do {
            try await live.pasteIntoTerminal(tabID: tabID, macID: macID, text: send.line, submit: send.submit)
            return .sent
        } catch let failure as LiveCoordinator.TerminalPasteFailure {
            switch failure.reason {
            case .offline: return .waiting(macName)
            case .gone: return .failed(ShareStrings.failureGone)
            case .refused(let message): return .failed(ShareStrings.failureMac(message))
            }
        } catch {
            return .failed(ShareStrings.failureMac(error.localizedDescription))
        }
    }

    private func outcome(of error: Error, macName: String) -> Outcome {
        if let failure = error as? LinkUpload.Failure {
            if failure.code == "offline" || failure.code == "no-link" { return .waiting(macName) }
            if failure.code == "unreadable" { return .failed(ShareStrings.failureUnreadable) }
            return .failed(ShareStrings.failureMac(failure.message))
        }
        if error is CancellationError { return .failed(ShareStrings.failureMac(error.localizedDescription)) }
        return .failed(ShareStrings.failureMac(error.localizedDescription))
    }

    #if DEBUG
    /// Mock mode (no Mac): the bar fills as an upload's would, so the flow can be seen and recorded.
    private func mockSend(_ job: ShareJob) async -> Outcome {
        let total = max(job.byteCount, 1)
        for step in 1...10 {
            set(job.id, .uploading(sent: total * Int64(step) / 10, total: total))
            try? await Task.sleep(for: .milliseconds(180))
        }
        set(job.id, .sending)
        try? await Task.sleep(for: .milliseconds(300))
        if job.text.lowercased().contains("#fail") { return .failed(ShareStrings.failureMac("the upload folder is not writable")) }
        return .sent
    }

    /// DEBUG `cmux-dev://share-delivery?phase=…`: a banner in one state, for screenshots.
    func showForPreview(_ delivery: ShareDelivery) {
        deliveries.removeAll { $0.id == delivery.id }
        deliveries.append(delivery)
    }
    #endif
}
#endif
