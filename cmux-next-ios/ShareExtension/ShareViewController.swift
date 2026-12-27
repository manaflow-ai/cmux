import CmuxMobileShare
import CmuxMobileShareUI
import Observation
import SwiftUI
import UIKit

/// The Share extension (verify/share-extension.md): "cmux" in the Share sheet of Photos, Files and
/// every other app. It copies what was shared into the App Group, lets the person pick Chief, an
/// agent's chat or a terminal and add a message, then opens cmux, which sends it over its link to
/// the Mac. The extension never talks to a Mac or the network itself.
final class ShareViewController: UIViewController {
    private var model: ShareSheetModel?
    private var host: ExtensionShareHost?
    private var loads: [Task<Void, Never>] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        Task { await start() }
    }

    private func start() async {
        let space = await ShareSpace.resolved()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let host = ExtensionShareHost(controller: self, space: space)
        let snapshot = space?.snapshot.read()
        let model = ShareSheetModel(snapshot: snapshot, availability: space == nil ? .unsupportedBuild : nil,
                                    recents: space?.recents.read() ?? ShareRecents(), host: host)
        host.jobID = model.jobID
        self.host = host
        self.model = model
        embed(ShareSheetView(model: model))
        holdWhileDrafting(model)
        model.text = await ShareItemImport.text(from: providers)
        guard let space, model.availability == .ready else { return }
        let placeholders = ShareItemImport.placeholders(for: providers)
        model.items = placeholders.map(\.1)
        for (provider, placeholder) in placeholders {
            loads.append(Task { @MainActor [weak model] in
                let item = await ShareItemImport.load(provider, as: placeholder, into: space.inbox, job: host.jobID)
                model?.update(item)
            })
        }
    }

    /// A swipe down does not throw away a typed message or a share being handed over: Cancel does.
    private func holdWhileDrafting(_ model: ShareSheetModel) {
        isModalInPresentation = withObservationTracking {
            !model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.phase == .sending
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model else { return }
                self.holdWhileDrafting(model)
            }
        }
    }

    private func embed(_ root: ShareSheetView) {
        let hosting = UIHostingController(rootView: root)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)
    }

    fileprivate func close(cancelled: Bool) {
        loads.forEach { $0.cancel() }
        if cancelled {
            extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        } else {
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// Opens `url` in cmux. A share extension has no `UIApplication.shared`; the app object is on its
    /// responder chain, and its `open(_:options:completionHandler:)` opens the containing app.
    fileprivate func open(_ url: URL) async -> Bool {
        if await extensionContext?.open(url) == true { return true }
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let next = responder {
            if next.isKind(of: NSClassFromString("UIApplication") ?? UIResponder.self), next.responds(to: selector) {
                typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let method = unsafeBitCast(next.method(for: selector), to: Open.self)
                method(next, selector, url as NSURL, NSDictionary(), nil)
                return true
            }
            responder = next.next
        }
        return false
    }
}

/// The extension's side of the sheet: writes the job into the App Group and opens cmux on it.
@MainActor
final class ExtensionShareHost: ShareSheetHost {
    weak var controller: ShareViewController?
    let space: ShareSpace?
    var jobID = UUID()
    private var committed = false

    init(controller: ShareViewController, space: ShareSpace?) {
        self.controller = controller
        self.space = space
    }

    /// The app's URL scheme is its bundle id (ShareURL): this extension's id less `.share`.
    private var scheme: String {
        ShareURL.appBundleID(fromExtension: Bundle.main.bundleIdentifier ?? "com.cmux.app.share")
    }

    func commit(_ job: ShareJob) async throws {
        guard let space else { throw CocoaError(.featureUnsupported) }
        try await Task.detached(priority: .userInitiated) { try space.inbox.commit(job) }.value
        committed = true
    }

    func remember(_ destination: ShareDestination) {
        space?.recents.record(destination.id)
    }

    func openApp(for job: ShareJob) async -> Bool {
        guard let url = ShareURL.make(scheme: scheme, job: job.id) else { return false }
        return await controller?.open(url) ?? false
    }

    func openAppAlone() async -> Bool {
        guard let url = URL(string: "\(scheme)://") else { return false }
        let opened = await controller?.open(url) ?? false
        if opened { cancel() }
        return opened
    }

    func cancel() {
        // A share never committed leaves nothing behind; a committed one waits for the app.
        if !committed { space?.inbox.discard(jobID) }
        controller?.close(cancelled: !committed)
    }

    func finish() {
        controller?.close(cancelled: false)
    }

    func inbox() async -> ShareInbox? { space?.inbox }
}
