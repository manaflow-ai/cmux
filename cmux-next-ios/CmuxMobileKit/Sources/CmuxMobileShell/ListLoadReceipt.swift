#if DEBUG
import CmuxMobileModel
import Foundation

/// The Workspaces list loads (`WorkspaceListLoad`) kept in the app's container as they finish, for a
/// Mac to read without the dashboard: `devicectl device copy from` (a phone) or the simulator's data
/// container. DEBUG and Demo builds only; each finished load (and its "Updating…" clear) rewrites it.
public enum ListLoadReceipt {
    public static let relativePath = "Library/Application Support/cmux-dogfood/listloads.json"

    static var url: URL? {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Application Support/cmux-dogfood/listloads.json")
    }

    /// Starts writing; called once at a DEBUG launch.
    public static func start(_ recorder: WorkspaceListLoadRecorder = .shared) {
        guard let url else { return }
        let queue = DispatchQueue(label: "dev.cmux.mobile.listloads", qos: .utility)
        recorder.addObserver { _ in
            queue.async {
                guard let data = try? JSONEncoder().encode(recorder.loads()) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
#endif
