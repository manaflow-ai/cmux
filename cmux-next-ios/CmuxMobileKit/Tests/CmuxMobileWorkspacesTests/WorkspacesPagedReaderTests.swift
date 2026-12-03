#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces page on PagedList, built as the shell builds it, with the Mac changing the list
/// while the person reads below the top (SH-11, WS-7, WS-15, #72460): a new workspace at the top of
/// Recent, a row from below the screen into a new Needs You section above the reader, and rows
/// removed above the reader leave the row being read where it is on screen. At the default text
/// size and the largest (rows far from the list's estimated height).
@MainActor
@Suite(.serialized) struct WorkspacesPagedReaderTests {
    struct Page: View {
        let store: AppStore
        let creator: WorkspaceCreator

        var body: some View {
            NavigationStack {
                WorkspacesList(store: store, creator: creator, open: { _ in })
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    struct Host {
        let window: UIWindow
        let list: UICollectionView
        let store: AppStore
        let macID: String
    }

    enum Change: String, CustomStringConvertible, CaseIterable {
        case newWorkspace, needsYou, removedAbove
        var description: String { rawValue }
    }

    enum TextSize: String, CustomStringConvertible, CaseIterable {
        case standard, largest
        var description: String { rawValue }
        var category: UIContentSizeCategory {
            switch self {
            case .standard: .large
            case .largest: .accessibilityExtraExtraExtraLarge
            }
        }
    }

    private func settle(_ seconds: TimeInterval = 0.6) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    static func workspace(_ index: Int, macID: String, needs: Bool = false, at time: Double? = nil) -> Workspace {
        var ws = Workspace(id: "reader-w\(index)", macID: macID, title: "agent \(index)", directory: "~/p\(index)",
                           branch: "main", tabs: [], lastActivityAt: Date(timeIntervalSince1970: time ?? (1_000_000 - Double(index))))
        ws.needsAttention = needs
        return ws
    }

    private func host(_ size: TextSize) throws -> Host {
        let store = AppStore.mock()
        let template = try #require(store.activeWorkspaces.first)
        let macID = template.macID
        store.replaceWorkspaces(macID: macID, with: (0..<200).map { Self.workspace($0, macID: macID) })
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let controller = UIHostingController(rootView: Page(store: store, creator: creator))
        controller.traitOverrides.preferredContentSizeCategory = size.category
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        settle()
        let list = try #require(Self.find(in: window) { ($0 as? UICollectionView)?.accessibilityIdentifier == "workspaces.list" } as? UICollectionView,
                                "no Workspaces list in the page")
        return Host(window: window, list: list, store: store, macID: macID)
    }

    private static func find(in view: UIView, _ match: (UIView) -> Bool) -> UIView? {
        if match(view) { return view }
        for sub in view.subviews { if let found = find(in: sub, match) { return found } }
        return nil
    }

    private static func all(in view: UIView, _ match: (UIView) -> Bool, into found: inout [UIView]) {
        if match(view) { found.append(view) }
        for sub in view.subviews { all(in: sub, match, into: &found) }
    }

    /// Each row on screen's top in window coordinates, by workspace id (each row carries a probe).
    private func tops(_ host: Host) -> [String: CGFloat] {
        host.list.layoutIfNeeded()
        var probes: [UIView] = []
        Self.all(in: host.list, { $0 is FrameProbe.Probe }, into: &probes)
        var tops: [String: CGFloat] = [:]
        let visible = host.window.bounds
        for case let probe as FrameProbe.Probe in probes where probe.window != nil && probe.id.hasPrefix("reader-w") {
            let frame = probe.convert(probe.bounds, to: host.window)
            guard frame.maxY > visible.minY, frame.minY < visible.maxY else { continue }
            tops[probe.id] = frame.minY
        }
        return tops
    }

    private func scrollBelowTheTop(_ host: Host) {
        host.list.contentOffset.y = 1200 - host.list.adjustedContentInset.top
        settle(0.3)
    }

    @Test(arguments: Change.allCases, TextSize.allCases)
    func aChangeAboveTheRowBeingReadLeavesItInPlace(change: Change, size: TextSize) throws {
        let host = try host(size)
        defer { host.window.isHidden = true }
        scrollBelowTheTop(host)
        let before = tops(host)
        let barBottom = host.list.adjustedContentInset.top
        let reader = try #require(before.filter { $0.value >= barBottom + 40 }.min { $0.value < $1.value }?.key,
                                  "no row on screen: \(before)")
        let top = try #require(before[reader])
        let readerIndex = try #require(Int(reader.dropFirst("reader-w".count)))
        var rows = (0..<200).map { Self.workspace($0, macID: host.macID) }
        switch change {
        case .newWorkspace:
            rows.append(Self.workspace(900, macID: host.macID, at: 2_000_000))
        case .needsYou:
            // A row from far below the screen starts needing you: Needs You opens above the reader.
            rows[199] = Self.workspace(199, macID: host.macID, needs: true)
        case .removedAbove:
            rows.removeAll { $0.id == "reader-w1" || $0.id == "reader-w2" || $0.id == "reader-w\(max(3, readerIndex - 2))" }
        }
        host.store.replaceWorkspaces(macID: host.macID, with: rows)
        settle()
        let after = tops(host)[reader]
        #expect(after.map { abs($0 - top) <= 0.5 } == true,
                "\(change) at \(size): the row being read moved from \(top) to \(after.map { "\($0)" } ?? "off screen") pt")
    }
}
#endif
