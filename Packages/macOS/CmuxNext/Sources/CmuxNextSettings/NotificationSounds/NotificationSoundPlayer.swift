import AppKit
import CmuxNextCompat
public import CmuxNextWakeups
public import Foundation

/// ``NotificationSoundPlaying`` with `NSSound`: one instance per sound, kept, so a burst never
/// loads a file twice and a sound still playing restarts instead of stacking. A sound longer than
/// `notifications.sounds.maxSeconds` stops at it (a ``DemandTimer`` per sound, so a replay
/// pushes its own stop back and never cuts another sound short).
@MainActor
public final class NotificationSoundPlayer: NotificationSoundPlaying {
    /// Loads a sound by name, or from `file` when the library keeps it (``NotificationSoundLibrary/customFiles()``).
    public typealias Loader = @MainActor (_ name: String, _ file: URL?) -> (any NotificationSoundOutput)?

    private var sounds: [String: any NotificationSoundOutput] = [:]
    private var stops: [String: DemandTimer] = [:]
    private var files: [String: URL] = [:]
    private var maxSeconds: Double = 0
    private let clock: any Clock<Duration>
    private let load: Loader
    private let alertSound: @MainActor () -> String?

    /// - Parameters:
    ///   - clock: The stop deadlines' clock; tests pass their own.
    ///   - load: Makes a sound; `NSSound` by default.
    ///   - alertSound: The file of the person's alert sound, which `"default"` plays when no banner
    ///     carries it; nil falls back to `NSSound.beep()`.
    public init(clock: any Clock<Duration> = ContinuousClock(),
                load: @escaping Loader = NotificationSoundPlayer.nsSound,
                alertSound: @escaping @MainActor () -> String? = NotificationSoundPlayer.systemAlertSound) {
        self.clock = clock
        self.alertSound = alertSound
        self.load = load
    }

    public func play(_ name: String, volume: Double, banner: Bool) {
        guard name != "none", !name.isEmpty else { return }
        guard name == "default" else { return start(name, volume: volume) }
        // A banner carries its own sound; without one the person's alert sound plays here, at
        // `notifications.sounds.volume` like every other sound (#66101), or the beep stands in.
        guard !banner else { return }
        guard let alert = alertSound() else { return NSSound.beep() }
        start(alert, volume: volume)
    }

    private func start(_ name: String, volume: Double) {
        guard let sound = sound(named: name) else { return }
        sound.stop()
        sound.volume = Float(min(max(volume, 0), 1))
        sound.play()
        guard maxSeconds > 0 else {
            stops[name]?.cancel()
            return
        }
        let timer = stops[name] ?? DemandTimer(owner: "notification-sound-length", clock: clock)
        stops[name] = timer
        timer.schedule(after: .milliseconds(Int((maxSeconds * 1_000).rounded()))) { @MainActor [weak self] in
            self?.sounds[name]?.stop()
        }
    }

    /// A sound still playing (or kept for its next play) follows the new master volume at once, keeping
    /// its own share of it (https://github.com/manaflow-ai/cmux/issues/66101).
    public func retune(from old: Double, to new: Double) {
        for sound in sounds.values {
            let share = old > 0 ? Double(sound.volume) / old : 1
            sound.volume = Float(min(max(share * new, 0), 1))
        }
    }

    public func use(files: [String: URL], maxSeconds: Double) {
        if files != self.files {
            // A file replaced under the same name loads again.
            for name in Set(self.files.keys).union(files.keys) where self.files[name] != files[name] { sounds[name] = nil }
            self.files = files
        }
        self.maxSeconds = max(maxSeconds, 0)
    }

    private func sound(named name: String) -> (any NotificationSoundOutput)? {
        if let sound = sounds[name] { return sound }
        let sound = load(name, files[name])
        if let sound { sounds[name] = sound }
        return sound
    }

    /// The person's alert sound file (System Settings > Sound > Alert sound), nil when they never
    /// picked one.
    public static func systemAlertSound() -> String? {
        UserDefaults.standard.string(forKey: "com.apple.sound.beep.sound").flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The app's loader: a kept file or a path by reference (NSSound reads the file when it plays);
    /// a name is the system's cached lookup, copied so this instance's volume never changes another
    /// player's.
    /// The sound plays, stops and changes volume on ``SoundQueue`` (``QueuedSound``): its first `play()`
    /// starts Core Audio and reads the file, which stalled the main thread (#79699).
    public static func nsSound(_ name: String, _ file: URL?) -> (any NotificationSoundOutput)? {
        nsSound(name, file, on: SoundQueue())
    }

    /// ``nsSound(_:_:)`` played on `queue`.
    static func nsSound(_ name: String, _ file: URL?, on queue: SoundQueue) -> (any NotificationSoundOutput)? {
        let sound: NSSound?
        if let file { sound = NSSound(contentsOf: file, byReference: true) }
        else {
            let path = (name as NSString).expandingTildeInPath
            sound = path.hasPrefix("/") ? NSSound(contentsOfFile: path, byReference: true) : NSSound(named: NSSound.Name(name))?.copy() as? NSSound
        }
        return sound.map { QueuedSound($0, on: queue) }
    }
}

/// What ``NotificationSoundPlayer`` drives (on the main actor): `NSSound` in the app, a recorder in tests.
public protocol NotificationSoundOutput: AnyObject {
    var volume: Float { get set }
    @discardableResult func play() -> Bool
    @discardableResult func stop() -> Bool
}

extension NSSound: NotificationSoundOutput {}

/// An `NSSound` driven on ``SoundQueue``: `play()`, `stop()` and the volume return at once on the
/// main thread and happen on the queue, in order (#79699). The volume is kept here too, so a read
/// never waits for the queue.
final class QueuedSound: NotificationSoundOutput {
    private let sound: NSSound
    private let queue: SoundQueue
    var volume: Float {
        didSet { queue.setVolume(sound, volume) }
    }

    /// Takes `sound` over: from now on it is touched only on ``SoundQueue``.
    init(_ sound: NSSound, on queue: SoundQueue) {
        self.sound = sound
        self.queue = queue
        volume = sound.volume
    }

    @discardableResult func play() -> Bool {
        queue.play(sound, volume: volume)
        return true
    }

    @discardableResult func stop() -> Bool {
        queue.stop(sound)
        return true
    }
}
