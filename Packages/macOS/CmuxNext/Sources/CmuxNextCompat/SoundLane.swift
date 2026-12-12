#if canImport(AppKit)
public import AppKit

/// Where cmux loads and plays its `NSSound`s: one serial lane, never the main thread. `NSSound.play()`
/// opens the audio device on its first play and `NSSound(contentsOfFile:)` reads the file; together they
/// held the main thread for 491 ms in Leo's NIGHTLY (https://github.com/manaflow-ai/cmux/issues/79960).
///
/// Each sound is kept under a key, so a burst loads its file once and a replay restarts it instead of
/// stacking. The calls return at once; they run on the lane in the order they were made, so a stop, a
/// volume and a play made one after another happen in that order. The lane's lock is taken only on the
/// lane: the main thread never waits for it. Each player owns its lane (the notification sound player, a
/// chat's finish sound, the terminal runtime's bell).
public final class SoundLane: Sendable {
    private let lane = DispatchQueue(label: "com.cmuxterm.app.next.sound", qos: .userInitiated)
    /// key -> its sound; read and changed only on ``lane``.
    private let sounds = Mutex<[String: NSSound]>([:])

    public init() {}

    /// Plays the sound kept under `key` at `volume` from its start, loaded with `load` (on the lane) the
    /// first time, or every time when `fresh`. A `load` that gives nil plays nothing.
    public func play(_ key: String, volume: Float, fresh: Bool = false, load: @escaping @Sendable () -> NSSound?) {
        lane.async { [self] in
            sounds.withLock { sounds in
                if fresh { sounds[key] = nil }
                guard let sound = sounds[key] ?? load() else { return }
                sounds[key] = sound
                if sound.isPlaying { sound.stop() }
                sound.volume = volume
                sound.play()
            }
        }
    }

    /// Stops the sound kept under `key`, when it plays.
    public func stop(_ key: String) {
        lane.async { [self] in sounds.withLock { _ = $0[key]?.stop() } }
    }

    /// Sets the volume of the sound kept under `key`, playing or not.
    public func setVolume(_ key: String, _ volume: Float) {
        lane.async { [self] in sounds.withLock { $0[key]?.volume = volume } }
    }

    /// Drops the sound kept under `key` (it ends if it still plays); its next play loads it again.
    public func forget(_ key: String) {
        lane.async { [self] in sounds.withLock { $0[key] = nil } }
    }

    /// Returns once every call made before it ran (tests).
    public func drained() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in lane.async { done.resume() } }
    }
}
#endif
