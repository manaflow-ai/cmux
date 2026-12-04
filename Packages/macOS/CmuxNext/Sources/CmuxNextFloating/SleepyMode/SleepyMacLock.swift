import CmuxNextCompat
import CmuxNextWakeups
import Foundation

/// The real macOS login lock for Sleepy Mode's Lock Mac button: the supported
/// `CGSession -suspend` (back needs the account password or Touch ID), else
/// `pmset displaysleepnow`, which locks when the Mac asks for a password on wake.
public struct SleepyMacLock {
    public static let cgSession = "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession"

    /// The lock's executable check and child spawn run off the main thread (a fork can take hundreds of ms); a person waits for it.
    private let work = BackgroundWork(label: "com.cmuxterm.next.sleepy-lock.work")
    private let launcher = ProcessLauncher(label: "com.cmuxterm.next.sleepy-lock", priority: .userBlocking)

    public init() {}

    public func lock() {
        let cgSession = Self.cgSession
        let launcher = launcher
        work.post(.userBlocking, mayBlock: .system) {
            let process = Process()
            if FileManager.checked.isExecutableFile(atPath: cgSession) {
                process.executableURL = URL(fileURLWithPath: cgSession)
                process.arguments = ["-suspend"]
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
                process.arguments = ["displaysleepnow"]
            }
            launcher.launch(process)
        }
    }
}
