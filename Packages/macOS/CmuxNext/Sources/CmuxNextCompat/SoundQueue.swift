public import AppKit

/// Loads, plays and stops sounds on a serial background queue, never the main thread (#79699).
///
/// The first `NSSound.play()` of a process starts Core Audio output, and a sound read from a file
/// reads it: 491 ms on the main thread of cmux NEXT Nightly (2026-12-10, a chat's finish sound).
/// `NSSound` is not main-thread-bound; each sound here is touched only on ``queue`` after it is
/// handed over, so no two threads use one sound at once. Each sound's owner (a chat's finish sound,
/// the notification player, the terminal bell) keeps one.
public nonisolated final class SoundQueue: @unchecked Sendable { // crash-allow: `named` and every handed sound are touched on `queue` only
    /// The queue this owner's sounds are loaded, started and stopped on.
    let queue = DispatchQueue(label: "com.cmuxterm.app.next.sound", qos: .userInitiated)
    /// Named system sounds loaded once, by name; read and written on ``queue`` only.
    private var named: [String: NSSound] = [:]

    /// A sound handed to ``queue``: only ever touched there.
    final class Handed: @unchecked Sendable { // crash-allow: an NSSound used only on SoundQueue.queue
        let sound: NSSound
        init(_ sound: NSSound) { self.sound = sound }
    }

    public init() {}

    /// Plays the named system sound (`/System/Library/Sounds`, `NSSound(named:)`) from its start at
    /// `volume`, loading it once on the queue: a copy of the shared sound, so its volume stays ours.
    /// `allowed` is asked on the queue first (a preferences read, such as the system's sound switch).
    public func play(named name: String, volume: Float, if allowed: @escaping @Sendable () -> Bool = { true }) {
        queue.async { [self] in
            guard allowed() else { return }
            guard let sound = named[name] ?? (NSSound(named: NSSound.Name(name))?.copy() as? NSSound) else { return }
            named[name] = sound
            Self.restart(sound, volume: volume)
        }
    }

    /// Reads the sound file at `path` and plays it at `volume`, on the queue (a bell's `bell-audio-path`).
    public func play(contentsOfFile path: String, volume: Float) {
        queue.async {
            guard let sound = NSSound(contentsOfFile: path, byReference: false) else { return }
            Self.restart(sound, volume: volume)
        }
    }

    /// Plays `sound` from its start at `volume`; `sound` belongs to the queue from now on.
    public func play(_ sound: NSSound, volume: Float) {
        let handed = Handed(sound)
        queue.async { Self.restart(handed.sound, volume: volume) }
    }

    /// Stops `sound` on the queue.
    public func stop(_ sound: NSSound) {
        let handed = Handed(sound)
        queue.async { handed.sound.stop() }
    }

    /// Sets `sound`'s volume on the queue (a sound still playing follows it at once).
    public func setVolume(_ sound: NSSound, _ volume: Float) {
        let handed = Handed(sound)
        queue.async { handed.sound.volume = volume }
    }

    /// Waits until every sound call made so far ran (tests).
    public func drain() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
    }

    private static func restart(_ sound: NSSound, volume: Float) {
        sound.volume = volume
        if sound.isPlaying { sound.stop() }
        sound.play()
    }
}
