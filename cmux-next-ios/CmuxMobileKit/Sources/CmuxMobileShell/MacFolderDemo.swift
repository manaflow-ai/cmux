#if DEBUG && os(iOS)
import CmuxMobileModel
import Foundation

/// Browse Folders… on mock data without a tap, for screenshots (`shots`) and the What's New clip,
/// which take no taps: `-cmux-mobile-folders-open` opens it on the mock Mac Studio once the list
/// shows (the alert when its choice is Ask, else the folder browser);
/// `-cmux-mobile-folders-choice ask|allow|deny` sets that Mac's choice first (with
/// `-cmux-mobile-reset-folder-access`); `-cmux-mobile-folders-autoanswer allow|deny` answers the
/// alert after it has been on screen a moment, as a tap would.
@MainActor
enum MacFolderDemo {
    static let macID = "mac-studio"
    static let macName = "Aziz's Mac Studio"

    static func startIfRequested(_ folders: MacFolderBrowsing, arguments: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        if let choice = value("-cmux-mobile-folders-choice").flatMap(MacFolderChoice.init(rawValue:)) {
            folders.access.setChoice(choice, for: macID)
        }
        guard arguments.contains("-cmux-mobile-folders-open") else { return }
        let answer = value("-cmux-mobile-folders-autoanswer")
        // task-owner: one demo per launch; it ends after its answer
        Task { @MainActor in
            // After setup and the list's first frame.
            try? await Task.sleep(for: .seconds(2))
            folders.browse(macID: macID, macName: macName)
            guard let answer, folders.asking != nil else { return }
            try? await Task.sleep(for: .seconds(2.5))
            folders.answer(allow: answer == "allow")
        }
    }
}
#endif
