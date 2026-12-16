import AVFoundation
import CmuxNextCompat
import Foundation

/// Thread-safe holder for the live `AVAudioEngine` and wet bus effects mutated under lock.
nonisolated final class AudioEngineBox: Sendable {
    /// Single-region transfer container so Swift 6 `sending` receives the attached graph as one unit.
    struct Graph {
        let engine: AVAudioEngine
        let eq: AVAudioUnitEQ
        let reverb: AVAudioUnitReverb
    }

    /// The engine and wet-bus nodes as the lock holds them. `AVAudioEngine`, `AVAudioUnitEQ`, and
    /// `AVAudioUnitReverb` are not `Sendable`; held this way via a single `sending` graph, no region is merged.
    // crash-allow: the engine and its attached nodes come in through one `sending` graph (no other owner) and are only used under the lock.
    private struct HeldEngine: @unchecked Sendable {
        let engine: AVAudioEngine
        let eq: AVAudioUnitEQ
        let reverb: AVAudioUnitReverb
    }

    private struct Slot {
        var held: HeldEngine?
        var generation: UInt64 = 0
        var latestGeneration: UInt64 = 0
        var accepting = false
        var wetBusActive = false
        var wetGeneration: UInt64 = 0
    }

    private let slot = Mutex(Slot())

    var isEngineRunning: Bool {
        slot.withLock { $0.accepting && ($0.held?.engine.isRunning ?? false) }
    }

    func beginGeneration(_ generation: UInt64) {
        slot.withLock { state in
            state.latestGeneration = max(state.latestGeneration, generation)
        }
    }

    func isCurrentGeneration(_ generation: UInt64) -> Bool {
        slot.withLock { $0.latestGeneration == generation }
    }

    func invalidate(nextGeneration: UInt64) {
        slot.withLock { state in
            state.accepting = false
            state.latestGeneration = max(state.latestGeneration, nextGeneration)
        }
    }

    @discardableResult
    func install(_ next: sending Graph, generation: UInt64) -> Bool {
        let incoming = HeldEngine(engine: next.engine, eq: next.eq, reverb: next.reverb)
        return slot.withLock { state in
            guard generation == state.latestGeneration else {
                incoming.engine.stop()
                return false
            }
            state.held?.engine.stop()
            state.held = incoming
            state.generation = generation
            state.accepting = true
            state.wetBusActive = false
            state.wetGeneration &+= 1
            return true
        }
    }

    var wetGeneration: UInt64 {
        slot.withLock { $0.wetGeneration }
    }

    func activateWetBus() -> UInt64 {
        slot.withLock { state in
            state.wetGeneration &+= 1
            if let held = state.held, !state.wetBusActive {
                state.wetBusActive = true
                held.eq.bypass = false
                held.reverb.bypass = false
            }
            return state.wetGeneration
        }
    }

    func deactivateWetBusIfMatching(_ wetGen: UInt64) {
        slot.withLock { state in
            guard state.wetGeneration == wetGen, let held = state.held, state.wetBusActive else { return }
            state.wetBusActive = false
            held.eq.bypass = true
            held.reverb.bypass = true
        }
    }

    func stopIfMatching(generation: UInt64) {
        slot.withLock { state in
            guard state.generation == generation else { return }
            state.held?.engine.stop()
            state.held = nil
            state.wetBusActive = false
        }
    }

    func stopAndClear(upToGeneration: UInt64) {
        slot.withLock { state in
            guard state.generation < upToGeneration else { return }
            state.held?.engine.mainMixerNode.outputVolume = 0
            state.held?.engine.stop()
            state.held = nil
            state.accepting = false
            state.wetBusActive = false
        }
    }

    func setVolume(_ volume: Float) {
        slot.withLock { state in
            state.held?.engine.mainMixerNode.outputVolume = volume
        }
    }
}
