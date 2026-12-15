import CmuxNextCompat
import Foundation
import os

/// The intro's cues as plain data, waiting for the one step that hands them to the audio cores.
nonisolated struct SplashCuePlan: Sendable {
    enum Kind: Sendable {
        case wake
        case keystroke(Int)
        case returnKey
        case textBreak
        case swoosh
    }

    struct Item: Sendable {
        let kind: Kind
        let atMs: Double
    }

    let items: [Item]
    /// Wall-clock time of the timeline's zero, ms since 1970.
    let epochMs: Double
}

/// Holds the pending ``SplashCuePlan`` for whichever side submits it first (main actor or audio queue).
nonisolated final class SplashPlanBox: Sendable {
    let plan = Mutex<SplashCuePlan?>(nil)

    /// Hands the pending intro plan to the audio cores, once, when the engine runs and the samples are in
    /// memory. Three callers try, each after it made its own part true: the main actor at the schedule, the
    /// audio queue at the end of the engine's start, and the sample load at its end. So the last part to
    /// become true always finds the plan, and a cue never falls back to a synth voice for a late sample.
    func submit(synth: SynthCore, tactile: TactileCore, engine: AudioEngineBox) {
        guard engine.isEngineRunning, tactile.hasBundledSamples else { return }
        let taken = plan.withLock { pending -> SplashCuePlan? in
            let plan = pending
            pending = nil
            return plan
        }
        guard let plan = taken else { return }
        let elapsedMs = Date().timeIntervalSince1970 * 1000 - plan.epochMs
        var wet: [VoiceSpec] = []
        var skipped = 0
        for item in plan.items {
            let lateMs = elapsedMs - item.atMs
            let delay = max(0, -lateMs) / 1000
            switch item.kind {
            case .wake:
                // A long chord: still worth its bloom when CoreAudio HAL or Bluetooth takes >400ms to wake.
                guard lateMs <= 1200 else { skipped += 1; continue }
                wet.append(contentsOf: OnboardingSoundEngine.angelicWakeVoices.map { $0.delayed(by: delay) })
            case .keystroke(let index):
                guard lateMs <= 90 else { skipped += 1; continue }
                let key = OnboardingSoundEngine.splashKeystroke(index)
                if !tactile.triggerKeystrokeSample(index: index, rate: key.rate, gain: key.gain, pan: key.pan, delay: delay) {
                    tactile.triggerThock(
                        startFreq: 220.0 * key.rate,
                        endFreq: 98.0 * key.rate,
                        bodyAmp: 0.072,
                        clickAmp: 0.020,
                        clickCutoff: 1650.0 * key.rate,
                        decay: 0.020,
                        delay: delay,
                        pan: key.pan
                    )
                }
                wet.append(key.halo.delayed(by: delay))
            case .returnKey:
                guard lateMs <= 120 else { skipped += 1; continue }
                if !tactile.triggerReturnSample(gain: 0.44, pan: 0.08, delay: delay) {
                    tactile.triggerThock(
                        startFreq: 165.0,
                        endFreq: 78.0,
                        bodyAmp: 0.095,
                        clickAmp: 0.024,
                        clickCutoff: 1600.0,
                        decay: 0.030,
                        delay: delay,
                        pan: 0.08
                    )
                }
            case .textBreak:
                guard lateMs <= 450 else { skipped += 1; continue }
                _ = tactile.triggerTextBreakSample(gain: 0.22, delay: delay)
            case .swoosh:
                guard lateMs <= 300 else { skipped += 1; continue }
                tactile.triggerCleanSwoosh(span: 0.46, amp: 0.36, delay: delay)
            }
        }
        if !wet.isEmpty {
            _ = engine.activateWetBus()
            synth.trigger(wet)
        }
        Self.logger.debug("intro cues: \(plan.items.count) planned, \(skipped) too late, \(Int(elapsedMs)) ms after the timeline's zero")
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "onboarding.audio")
}

extension OnboardingSoundEngine {
    /// Whisper-soft cinema focus bloom for Beat 4's `"1 new message"` radial spotlight opening:
    /// slow attacks (75..120ms) swell in sync with the 380ms aperture in the Tour's warm G/Cmaj9 key.
    nonisolated static let spotlightFocusVoices: [VoiceSpec] = [
        VoiceSpec(freq: 392.00, amp: 0.036, attack: 0.090, decay: 1.25, delay: 0.000, overtone: 0.06, pan: 0.00),  // G4 warm velvet anchor
        VoiceSpec(freq: 587.33, amp: 0.042, attack: 0.075, decay: 1.35, delay: 0.025, overtone: 0.16, pan: -0.14), // D5 smooth focus lift
        VoiceSpec(freq: 880.00, amp: 0.032, attack: 0.095, decay: 1.45, delay: 0.075, overtone: 0.20, pan: 0.14),  // A5 luminous 9th gleam
        VoiceSpec(freq: 987.77, amp: 0.018, attack: 0.120, decay: 1.55, delay: 0.130, overtone: 0.14, pan: 0.00),  // B5 hushed glass halo
    ]
}
