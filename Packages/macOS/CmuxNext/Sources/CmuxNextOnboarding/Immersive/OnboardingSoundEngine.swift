import AVFoundation
import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import os

/// Procedural stereo angelic sound engine for cmux's immersive onboarding.
///
/// Generates a warm, evolving Apple-inspired ambient harmonic pad and tuned crystalline chimes
/// in real time on CoreAudio's render thread via `AVAudioEngine` + `AVAudioSourceNode`, routed
/// through a lush concert-hall reverb and warm low-pass EQ. Every sound effect shares the same
/// Cmaj9 / Lydian pitch space as the ambient pad so clicks, hovers, and transitions always feel
/// musical and cohesive.
///
/// Zero cost at rest: the audio graph is only started while onboarding is open and is torn down
/// cleanly on `stop()`. Audio synthesis never blocks the main thread.
@MainActor
public final class OnboardingSoundEngine {
    public enum Cue: String, CaseIterable, Sendable {
        case angelicWake
        case cursorBlink
        case splashKeystroke
        case splashReturn
        case arrival
        case typingSplash
        case keystroke
        case keyReturn
        case mouseClick
        case terminalPrint
        case textBreak
        case bezelDrop
        case logoSwoosh
        case splashReveal
        case hover
        case stepForward
        case stepBack
        case tourBeat1
        case tourBeat2
        case tourBeat3
        case tourBeat4
        case notification
        case interact
        case granted
        case nudge
        case cardShimmer
        case finale

        public var label: String {
            switch self {
            case .angelicWake: "Angelic Wake"
            case .cursorBlink: "Cursor Blink"
            case .splashKeystroke: "Splash Key"
            case .splashReturn: "Splash Return"
            case .arrival: "Arrival"
            case .typingSplash: "Splash Typing"
            case .keystroke: "Keystroke"
            case .keyReturn: "Key Return"
            case .mouseClick: "Mouse Click"
            case .terminalPrint: "Terminal Print"
            case .textBreak: "Text Break"
            case .bezelDrop: "Bezel Drop"
            case .logoSwoosh: "Logo Swoosh"
            case .splashReveal: "App Reveal"
            case .hover: "Hover"
            case .stepForward: "Next"
            case .stepBack: "Back"
            case .tourBeat1: "Tour 1"
            case .tourBeat2: "Tour 2"
            case .tourBeat3: "Tour 3"
            case .tourBeat4: "Tour 4"
            case .notification: "Done Chime"
            case .interact: "Interact"
            case .granted: "Granted"
            case .nudge: "Nudge"
            case .cardShimmer: "Card Shimmer"
            case .finale: "Finale"
            }
        }
    }

    nonisolated static let volume: Float = 0.3 // unmuted mixer level from the first launch: ~9 dB under the old 0.85 (⌘M mutes)
    public private(set) var isMuted = false
    public private(set) var isRunning = false
    /// Invoked on `@MainActor` whenever `isReadyForSplash` changes so Splash can start `t = 0`
    /// with CoreAudio + decoded WAVs already hot (zero startup lag on `typing-splash.wav`).
    public var onSplashReadyChange: ((Bool) -> Void)?

    /// True once CoreAudio has finished booting (or reported unavailable/muted) AND bundled
    /// Splash WAV samples are resident in memory.
    public var isReadyForSplash: Bool {
        if isMuted { return true }
        guard didFinishAudioBoot else { return false }
        return !isRunning || hasLoadedSamples
    }

    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "onboarding.audio")
    private let synth = SynthCore()
    private let tactile = TactileCore()
    private let audioQueue = DispatchQueue(label: "com.cmux.onboarding.audio", qos: .userInitiated)
    private let engineBox = AudioEngineBox()
    private var startGeneration: UInt64 = 0
    private var isStarting = false
    private var didFinishAudioBoot = false
    private var hasLoadedSamples = false
    private var lastReportedSplashReady = false
    private var lastShimmerTime: TimeInterval = 0
    private var lastHoverTime: TimeInterval = 0
    private var lastKeystrokeTime: TimeInterval = 0
    private var keystrokeCounter: Int = 0
    private var splashKeystrokeCounter: Int = 0
    private var cursorBlinkCounter: Int = 0
    private var hasStartedSampleLoad = false
    private var ringOutTask: Task<Void, Never>?

    public init() {
        preloadTypingSamplesIfNeeded()
    }

    private func notifySplashReadyIfNeeded() {
        let ready = isReadyForSplash
        guard ready != lastReportedSplashReady else { return }
        lastReportedSplashReady = ready
        onSplashReadyChange?(ready)
    }

    private func preloadTypingSamplesIfNeeded() {
        guard !hasStartedSampleLoad else { return }
        hasStartedSampleLoad = true
        let tactileCore = tactile
        // task-owner: one-shot background read of bundled SFX WAV files into memory; exits once loaded.
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = Self.loadBundledSFXSamples()
            tactileCore.setBundledSamples(loaded)
            MainDelivery().run { [weak self] in
                guard let self else { return }
                self.hasLoadedSamples = true
                self.notifySplashReadyIfNeeded()
            }
        }
    }

    private nonisolated static func loadBundledSFXSamples() -> LoadedSFXBank {
        func readMono(named name: String) -> MonoSample? {
            let url = Bundle.module.url(forResource: name, withExtension: "wav", subdirectory: "SFX")
                ?? Bundle.module.url(forResource: name, withExtension: "wav")
            guard let url, let file = try? AVAudioFile(forReading: url) else { return nil }
            let frames = Int(file.length)
            let rate = file.processingFormat.sampleRate
            guard frames > 0, rate > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)) else {
                return nil
            }
            do {
                try file.read(into: buffer)
            } catch {
                return nil
            }
            guard let channelData = buffer.floatChannelData else { return nil }
            let count = Int(buffer.frameLength)
            guard count > 0 else { return nil }
            return MonoSample(
                samples: Array(UnsafeBufferPointer(start: channelData[0], count: count)),
                rateScale: rate / 48_000.0
            )
        }

        func readStereo(named name: String) -> StereoSample? {
            let url = Bundle.module.url(forResource: name, withExtension: "wav", subdirectory: "SFX")
                ?? Bundle.module.url(forResource: name, withExtension: "wav")
            guard let url, let file = try? AVAudioFile(forReading: url) else { return nil }
            let frames = Int(file.length)
            let rate = file.processingFormat.sampleRate
            guard frames > 0, rate > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)) else {
                return nil
            }
            do {
                try file.read(into: buffer)
            } catch {
                return nil
            }
            guard let channelData = buffer.floatChannelData else { return nil }
            let count = Int(buffer.frameLength)
            guard count > 0 else { return nil }
            let left = Array(UnsafeBufferPointer(start: channelData[0], count: count))
            let right = file.processingFormat.channelCount >= 2
                ? Array(UnsafeBufferPointer(start: channelData[1], count: count))
                : left
            return StereoSample(left: left, right: right, rateScale: rate / 48_000.0)
        }

        var keys: [MonoSample] = []
        for idx in 1...8 {
            if let pcm = readMono(named: String(format: "keystroke-%02d", idx)) {
                keys.append(pcm)
            }
        }
        return LoadedSFXBank(
            keystrokes: keys,
            returnKey: readMono(named: "key-return"),
            mouseClick: readMono(named: "mouse-click"),
            splash: readStereo(named: "typing-splash"),
            textBreak: readStereo(named: "text-break")
        )
    }

    public func start() {
        ringOutTask?.cancel()
        ringOutTask = nil
        preloadTypingSamplesIfNeeded()
        guard !isRunning, !isStarting else {
            notifySplashReadyIfNeeded()
            return
        }
        isStarting = true
        didFinishAudioBoot = false
        startGeneration &+= 1
        let gen = startGeneration
        let muted = isMuted
        let synthCore = synth
        let tactileCore = tactile
        let box = engineBox
        let log = logger

        // Build, prepare, and start CoreAudio strictly off `@MainActor` so HAL bring-up and
        // `AVAudioUnitReverb` instantiation never stall initial Splash animation frames.
        audioQueue.async { [weak self] in
            let engine = AVAudioEngine()
            // Guard against 0-channel / 0-Hz hardware formats (headless Mac, virtual drivers,
            // mid-switch Bluetooth) which otherwise raise an uncatchable Obj-C NSException.
            let hwFormat = engine.outputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0,
                  hwFormat.channelCount > 0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
                MainDelivery().run { [weak self] in
                    guard let self, self.startGeneration == gen else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.didFinishAudioBoot = true
                    self.notifySplashReadyIfNeeded()
                }
                return
            }

            synthCore.resetStartupRamp()
            tactileCore.resetStartupRamp()
            synthCore.setAmbientTarget(0)

            let sourceNode = synthCore.makeSourceNode(format: format)
            let tactileNode = tactileCore.makeSourceNode(format: format)

            let eq = AVAudioUnitEQ(numberOfBands: 2)
            // Warm low-pass rolloff for silky Apple-like glass timbre (removes harsh digital aliasing).
            let lowPass = eq.bands[0]
            lowPass.filterType = .lowPass
            lowPass.frequency = 4200
            lowPass.bandwidth = 0.8
            lowPass.bypass = false

            // Subtle airy shelf lift around 2.2 kHz for crystalline shimmer.
            let air = eq.bands[1]
            air.filterType = .parametric
            air.frequency = 2200
            air.bandwidth = 1.2
            air.gain = 2.0
            air.bypass = false

            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(.largeHall2)
            reverb.wetDryMix = 44

            engine.attach(sourceNode)
            engine.attach(tactileNode)
            engine.attach(eq)
            engine.attach(reverb)

            // Wet glass bus (chimes & chords)
            engine.connect(sourceNode, to: eq, format: format)
            engine.connect(eq, to: reverb, format: format)
            engine.connect(reverb, to: engine.mainMixerNode, format: format)
            // Dry intimate tactile bus (keystrokes, terminal return/print, bezel drop, clean swoosh air)
            engine.connect(tactileNode, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = muted ? 0 : Self.volume
            engine.prepare()

            do {
                try engine.start()
            } catch {
                log.debug("Onboarding audio unavailable: \(error.localizedDescription, privacy: .public)")
                MainDelivery().run { [weak self] in
                    guard let self, self.startGeneration == gen else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.didFinishAudioBoot = true
                    self.notifySplashReadyIfNeeded()
                }
                return
            }

            box.install(engine, generation: gen)

            MainDelivery().run { [weak self] in
                guard let self else {
                    box.stopIfMatching(generation: gen)
                    return
                }
                guard self.startGeneration == gen else {
                    self.audioQueue.async {
                        box.stopIfMatching(generation: gen)
                    }
                    return
                }
                self.isStarting = false
                self.isRunning = true
                self.didFinishAudioBoot = true
                let vol: Float = self.isMuted ? 0 : Self.volume
                self.audioQueue.async { box.setVolume(vol) }
                self.notifySplashReadyIfNeeded()
            }
        }
    }

    public func stop() {
        startGeneration &+= 1
        ringOutTask?.cancel()
        ringOutTask = nil
        synth.setAmbientTarget(0)
        synth.clearVoices()
        tactile.clear()
        isStarting = false
        isRunning = false
        didFinishAudioBoot = false
        notifySplashReadyIfNeeded()
        let box = engineBox
        audioQueue.async {
            box.stopAndClear()
        }
    }

    /// Lets the final chord + concert-hall reverb ring out completely even after the onboarding
    /// controller has been released, then fades the mixer output smoothly to zero before stopping.
    public func finishAndStopAfterRingOut(delay: Double = 5.4, fadeDuration: Double = 0.8) {
        guard isRunning, !isMuted else {
            stop()
            return
        }
        ringOutTask?.cancel()
        let gen = startGeneration
        ringOutTask = Task {
            // Strong capture of `self` keeps `AVAudioEngine` alive strictly until the tail finishes.
            let holdNs = UInt64(max(0, delay) * 1_000_000_000)
            await OnboardingClock.pause(milliseconds: max(1, Int(holdNs / 1_000_000)))
            guard !Task.isCancelled, self.startGeneration == gen else { return }

            let steps = max(1, Int(round(max(0.05, fadeDuration) * 60)))
            let stepNs = UInt64((max(0.05, fadeDuration) / Double(steps)) * 1_000_000_000)
            let startVolume: Float = self.isMuted ? 0 : Self.volume
            let box = self.engineBox
            for i in 1...steps {
                guard !Task.isCancelled, self.startGeneration == gen else { return }
                let progress = Float(i) / Float(steps)
                let smooth = 1 - progress * progress
                let vol = startVolume * max(0, smooth)
                self.audioQueue.async {
                    box.setVolume(vol)
                }
                await OnboardingClock.pause(milliseconds: max(1, Int(stepNs / 1_000_000)))
            }
            guard !Task.isCancelled, self.startGeneration == gen else { return }
            self.stop()
        }
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        synth.setAmbientTarget(0)
        notifySplashReadyIfNeeded()
        let vol: Float = muted ? 0 : Self.volume
        let box = engineBox
        audioQueue.async {
            box.setVolume(vol)
        }
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    public func play(_ cue: Cue) {
        guard !isMuted else { return }
        if isRunning, !engineBox.isEngineRunning {
            // Hardware route switch stopped the graph (e.g. Bluetooth / HDMI); rebuild lazily.
            stop()
            start()
            return
        }
        if !isRunning {
            if !isStarting {
                start()
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        switch cue {
        case .angelicWake:
            // Reset per-sequence counters on every fresh Splash wake so keystrokes pan cleanly.
            cursorBlinkCounter = 0
            splashKeystrokeCounter = 0
            // Exact `v88` (`snapshot/splash-real-handoff-v88`) ethereal rising Cmaj9 glass chord
            // bloom: warm crystalline entrance with zero sawtooth swell or air-swoosh riser.
            synth.trigger([
                VoiceSpec(freq: 261.63, amp: 0.11, attack: 0.09, decay: 2.6, delay: 0.00, overtone: 0.18, pan: -0.25), // C4
                VoiceSpec(freq: 392.00, amp: 0.10, attack: 0.11, decay: 2.5, delay: 0.06, overtone: 0.22, pan: 0.20),  // G4
                VoiceSpec(freq: 493.88, amp: 0.08, attack: 0.12, decay: 2.4, delay: 0.13, overtone: 0.25, pan: -0.15), // B4
                VoiceSpec(freq: 587.33, amp: 0.07, attack: 0.10, decay: 2.2, delay: 0.21, overtone: 0.30, pan: 0.30),  // D5
                VoiceSpec(freq: 659.25, amp: 0.07, attack: 0.08, decay: 2.6, delay: 0.30, overtone: 0.20, pan: 0.0),   // E5
            ])

        case .cursorBlink:
            // Intentionally silent on cursor blink so the felt wake breathes cleanly into typing.
            cursorBlinkCounter &+= 1

        case .splashKeystroke:
            // Frame-locked cinema foley keystrokes: real bundled mechanical keys pitched gently warmer
            // (`0.87..0.93` for deeper thock) sweeping left-to-right with subtle warm mid-room air.
            let idx = splashKeystrokeCounter
            splashKeystrokeCounter &+= 1
            let rates: [Double] = [0.89, 0.915, 0.885, 0.925, 0.865, 0.91, 0.92, 0.88, 0.912, 0.895, 0.922, 0.89]
            let gains: [Double] = [0.36, 0.34, 0.33, 0.37, 0.30, 0.38, 0.34, 0.35, 0.33, 0.36, 0.34, 0.38]
            let haloFreqs: [Double] = [261.63, 293.66, 329.63, 392.00] // C4, D4, E4, G4 (in key with v88 Cmaj9 entrance)
            let r = rates[idx % rates.count]
            let g = gains[idx % gains.count]
            let pan = -0.16 + Double(idx % 12) * 0.028
            if !tactile.triggerKeystrokeSample(index: idx, rate: r, gain: g, pan: pan) {
                tactile.triggerThock(
                    startFreq: 220.0 * r,
                    endFreq: 98.0 * r,
                    bodyAmp: 0.072,
                    clickAmp: 0.020,
                    clickCutoff: 1650.0 * r,
                    decay: 0.020,
                    delay: 0,
                    pan: pan
                )
            }
            synth.trigger([
                VoiceSpec(
                    freq: haloFreqs[idx % haloFreqs.count],
                    amp: 0.008,
                    attack: 0.006,
                    decay: 0.16,
                    delay: 0,
                    overtone: 0.05,
                    pan: pan
                ),
            ])

        case .splashReturn:
            // Pure crisp Return keystrike with zero synth bloom so `"cmux welcome"` renders silently.
            if !tactile.triggerReturnSample(gain: 0.44, pan: 0.08) {
                tactile.triggerThock(
                    startFreq: 165.0,
                    endFreq: 78.0,
                    bodyAmp: 0.095,
                    clickAmp: 0.024,
                    clickCutoff: 1600.0,
                    decay: 0.030,
                    delay: 0,
                    pan: 0.08
                )
            }

        case .hover:
            guard now - lastHoverTime > 0.065 else { return }
            lastHoverTime = now
            synth.trigger([
                VoiceSpec(freq: 1318.51, amp: 0.032, attack: 0.004, decay: 0.09, delay: 0, overtone: 0.12, pan: 0.0), // E6
            ])

        case .arrival:
            // Ethereal rising Cmaj9 glass chord bloom (exact base).
            synth.trigger([
                VoiceSpec(freq: 261.63, amp: 0.11, attack: 0.09, decay: 2.6, delay: 0.00, overtone: 0.18, pan: -0.25), // C4
                VoiceSpec(freq: 392.00, amp: 0.10, attack: 0.11, decay: 2.5, delay: 0.06, overtone: 0.22, pan: 0.20),  // G4
                VoiceSpec(freq: 493.88, amp: 0.08, attack: 0.12, decay: 2.4, delay: 0.13, overtone: 0.25, pan: -0.15), // B4
                VoiceSpec(freq: 587.33, amp: 0.07, attack: 0.10, decay: 2.2, delay: 0.21, overtone: 0.30, pan: 0.30),  // D5
                VoiceSpec(freq: 659.25, amp: 0.07, attack: 0.08, decay: 2.6, delay: 0.30, overtone: 0.20, pan: 0.0),   // E5
            ])

        case .typingSplash:
            // Continuous stereo typing recording (`typing-splash.wav`, trimmed to start right on first keystroke)
            _ = tactile.triggerSplashTyping(gain: 0.62)

        case .keystroke:
            // Rate-limited, whisper-soft isolated keystrokes so fast composer typing never stacks
            // into overlapping clicks or clipping (~13 keys/sec ceiling, matched to `typing-splash.wav` RMS).
            guard now - lastKeystrokeTime >= 0.072 else { return }
            lastKeystrokeTime = now
            keystrokeCounter &+= 1
            let rates: [Double] = [0.985, 1.015, 0.994, 1.022, 0.988, 1.008, 1.018, 0.978]
            let gains: [Double] = [0.14, 0.16, 0.13, 0.15, 0.15, 0.14, 0.16, 0.13]
            let pans: [Double] = [-0.14, 0.09, -0.04, 0.12, -0.10, 0.05, -0.08, 0.11]
            let idx = keystrokeCounter % rates.count
            if !tactile.triggerKeystrokeSample(index: keystrokeCounter, rate: rates[idx], gain: gains[idx], pan: pans[idx]) {
                let pitchScale = rates[idx]
                tactile.triggerThock(
                    startFreq: 255.0 * pitchScale,
                    endFreq: 112.0 * pitchScale,
                    bodyAmp: 0.045,
                    clickAmp: 0.016,
                    clickCutoff: 2100.0 * pitchScale,
                    decay: 0.018,
                    delay: 0,
                    pan: pans[idx]
                )
            }

        case .keyReturn:
            // Clean isolated Return key strike balanced with soft composer keystrokes (exact base).
            if !tactile.triggerReturnSample(gain: 0.34, pan: 0.10) {
                tactile.triggerThock(
                    startFreq: 185.0,
                    endFreq: 86.0,
                    bodyAmp: 0.08,
                    clickAmp: 0.026,
                    clickCutoff: 1950.0,
                    decay: 0.028,
                    delay: 0,
                    pan: 0.15
                )
            }

        case .mouseClick:
            // Bundled real mouse click recording (`mouse-click.wav`), with subtle pitch micro-variation
            keystrokeCounter &+= 1
            let rates: [Double] = [0.985, 1.012, 0.994, 1.018, 0.988, 1.006]
            let scale = rates[keystrokeCounter % rates.count]
            let pan = 0.14 + Double((keystrokeCounter % 3) - 1) * 0.04
            if !tactile.triggerMouseClickSample(rate: scale, gain: 0.52, pan: pan) {
                tactile.triggerThock(
                    startFreq: 1620.0 * scale,
                    endFreq: 540.0 * scale,
                    bodyAmp: 0.088,
                    clickAmp: 0.095,
                    clickCutoff: 4200.0 * scale,
                    decay: 0.0065,
                    delay: 0.0,
                    pan: pan
                )
            }

        case .terminalPrint:
            // Intentionally silent: `"cmux welcome"` renders with no sound effect.
            break

        case .textBreak:
            // Pure recorded stereo domino cascade (`text-break.wav`, 952 ms), lowered -8 dB to sit softly under typing.
            _ = tactile.triggerTextBreakSample(gain: 0.22)

        case .bezelDrop:
            // Handled naturally by `text-break.wav`.
            break

        case .logoSwoosh:
            // Cinema Whip swoosh on the logo icon slice: reverse air pull accelerating into a
            // crisp stereo whip pass (160 -> 2600 -> 340 Hz) + chest sub-thump apex.
            tactile.triggerCleanSwoosh(span: 0.46, amp: 0.36)

        case .splashReveal:
            // Higher-register crystalline Glass Lift in Cmaj9 (lifting cleanly a full octave above
            // the v88 Cmaj9 opening so the real app arrives bright and cohesive with the rest of onboarding).
            synth.trigger([
                VoiceSpec(freq: 261.63, amp: 0.095, attack: 0.014, decay: 2.2, delay: 0.000, overtone: 0.08, pan: 0.00),  // C4 warm anchor
                VoiceSpec(freq: 392.00, amp: 0.100, attack: 0.014, decay: 2.3, delay: 0.000, overtone: 0.26, pan: -0.34), // G4
                VoiceSpec(freq: 493.88, amp: 0.092, attack: 0.014, decay: 2.3, delay: 0.036, overtone: 0.28, pan: -0.20), // B4
                VoiceSpec(freq: 587.33, amp: 0.084, attack: 0.014, decay: 2.3, delay: 0.072, overtone: 0.28, pan: -0.07), // D5
                VoiceSpec(freq: 659.25, amp: 0.078, attack: 0.014, decay: 2.3, delay: 0.108, overtone: 0.28, pan: 0.07),  // E5
                VoiceSpec(freq: 783.99, amp: 0.070, attack: 0.014, decay: 2.3, delay: 0.144, overtone: 0.28, pan: 0.20),  // G5
                VoiceSpec(freq: 1046.50, amp: 0.058, attack: 0.014, decay: 2.3, delay: 0.180, overtone: 0.26, pan: 0.34), // C6 upper glass air
            ])

        case .stepForward:
            // Silky ascending fifth + ninth glass swell (exact base).
            synth.trigger([
                VoiceSpec(freq: 392.00, amp: 0.085, attack: 0.015, decay: 0.65, delay: 0.00, overtone: 0.22, pan: -0.18), // G4
                VoiceSpec(freq: 587.33, amp: 0.090, attack: 0.018, decay: 0.85, delay: 0.055, overtone: 0.28, pan: 0.14), // D5
                VoiceSpec(freq: 659.25, amp: 0.065, attack: 0.025, decay: 1.05, delay: 0.11, overtone: 0.18, pan: 0.24),  // E5
            ])

        case .stepBack:
            // Soft descending warm interval (exact base).
            synth.trigger([
                VoiceSpec(freq: 587.33, amp: 0.075, attack: 0.014, decay: 0.50, delay: 0.00, overtone: 0.18, pan: 0.15),  // D5
                VoiceSpec(freq: 440.00, amp: 0.080, attack: 0.018, decay: 0.70, delay: 0.06, overtone: 0.16, pan: -0.15), // A4
            ])

        case .tourBeat1:
            synth.trigger([
                VoiceSpec(freq: 261.63, amp: 0.068, attack: 0.008, decay: 0.72, delay: 0.000, overtone: 0.14, pan: -0.18), VoiceSpec(freq: 329.63, amp: 0.074, attack: 0.007, decay: 0.65, delay: 0.000, overtone: 0.22, pan: -0.12), // C4+E4 warm upbeat attack
                VoiceSpec(freq: 392.00, amp: 0.084, attack: 0.007, decay: 0.78, delay: 0.042, overtone: 0.26, pan: 0.04), VoiceSpec(freq: 523.25, amp: 0.092, attack: 0.008, decay: 0.96, delay: 0.084, overtone: 0.30, pan: 0.16), // G4 -> C5 lively lift
                VoiceSpec(freq: 587.33, amp: 0.060, attack: 0.011, decay: 1.15, delay: 0.126, overtone: 0.22, pan: 0.24), VoiceSpec(freq: 659.25, amp: 0.058, attack: 0.013, decay: 1.25, delay: 0.132, overtone: 0.20, pan: 0.28), // D5+E5 sunny bloom
            ])

        case .tourBeat2:
            synth.trigger([
                VoiceSpec(freq: 587.33, amp: 0.085, attack: 0.010, decay: 0.90, delay: 0.00, overtone: 0.28, pan: -0.20), // D5
                VoiceSpec(freq: 739.99, amp: 0.070, attack: 0.012, decay: 1.00, delay: 0.07, overtone: 0.24, pan: 0.10),  // F#5 (Lydian sparkle)
                VoiceSpec(freq: 880.00, amp: 0.068, attack: 0.015, decay: 1.15, delay: 0.14, overtone: 0.22, pan: 0.25),  // A5
            ])

        case .tourBeat3:
            synth.trigger([
                VoiceSpec(freq: 659.25, amp: 0.082, attack: 0.010, decay: 0.95, delay: 0.00, overtone: 0.26, pan: -0.22), // E5
                VoiceSpec(freq: 783.99, amp: 0.075, attack: 0.012, decay: 1.05, delay: 0.07, overtone: 0.26, pan: 0.08),  // G5
                VoiceSpec(freq: 987.77, amp: 0.068, attack: 0.015, decay: 1.25, delay: 0.14, overtone: 0.22, pan: 0.26),  // B5
            ])

        case .tourBeat4:
            synth.trigger([
                VoiceSpec(freq: 783.99, amp: 0.085, attack: 0.010, decay: 1.00, delay: 0.00, overtone: 0.28, pan: -0.20), // G5
                VoiceSpec(freq: 987.77, amp: 0.075, attack: 0.012, decay: 1.15, delay: 0.07, overtone: 0.24, pan: 0.10),  // B5
                VoiceSpec(freq: 1174.66, amp: 0.065, attack: 0.015, decay: 1.35, delay: 0.14, overtone: 0.20, pan: 0.28), // D6
            ])

        case .notification:
            // Signature cmux angelic completion bell (exact base).
            synth.trigger([
                VoiceSpec(freq: 783.99, amp: 0.10, attack: 0.006, decay: 1.10, delay: 0.00, overtone: 0.34, pan: -0.14),  // G5
                VoiceSpec(freq: 1174.66, amp: 0.095, attack: 0.006, decay: 1.50, delay: 0.095, overtone: 0.30, pan: 0.18), // D6
                VoiceSpec(freq: 1567.98, amp: 0.045, attack: 0.010, decay: 1.70, delay: 0.16, overtone: 0.18, pan: 0.0),   // G6
            ])

        case .interact:
            // Warm tactile glass droplet (exact base).
            synth.trigger([
                VoiceSpec(freq: 880.00, amp: 0.075, attack: 0.005, decay: 0.38, delay: 0.00, overtone: 0.26, pan: -0.08), // A5
                VoiceSpec(freq: 1318.51, amp: 0.045, attack: 0.007, decay: 0.50, delay: 0.03, overtone: 0.18, pan: 0.10), // E6
            ])

        case .granted:
            // Radiant ascending major-9 triumph bloom (exact base).
            synth.trigger([
                VoiceSpec(freq: 523.25, amp: 0.090, attack: 0.012, decay: 1.30, delay: 0.00, overtone: 0.26, pan: -0.25), // C5
                VoiceSpec(freq: 659.25, amp: 0.085, attack: 0.012, decay: 1.40, delay: 0.065, overtone: 0.26, pan: -0.08), // E5
                VoiceSpec(freq: 783.99, amp: 0.085, attack: 0.012, decay: 1.50, delay: 0.13, overtone: 0.28, pan: 0.10),  // G5
                VoiceSpec(freq: 987.77, amp: 0.075, attack: 0.015, decay: 1.65, delay: 0.195, overtone: 0.24, pan: 0.24), // B5
                VoiceSpec(freq: 1174.66, amp: 0.065, attack: 0.020, decay: 1.90, delay: 0.26, overtone: 0.20, pan: 0.0),  // D6
            ])

        case .nudge:
            // Soft muted double-tap glass knock when a gated step is still required (exact base).
            synth.trigger([
                VoiceSpec(freq: 329.63, amp: 0.085, attack: 0.004, decay: 0.14, delay: 0.00, overtone: 0.10, pan: -0.08),
                VoiceSpec(freq: 293.66, amp: 0.075, attack: 0.004, decay: 0.18, delay: 0.075, overtone: 0.08, pan: 0.08),
            ])

        case .cardShimmer:
            guard now - lastShimmerTime > 0.24 else { return }
            lastShimmerTime = now
            let pool: [Double] = [987.77, 1174.66, 1318.51, 1567.98, 1975.53] // B5, D6, E6, G6, B6
            let index = Int((now * 13.7).truncatingRemainder(dividingBy: Double(pool.count)))
            let freq = pool[max(0, min(pool.count - 1, index))]
            synth.trigger([
                VoiceSpec(freq: freq, amp: 0.028, attack: 0.018, decay: 0.55, delay: 0, overtone: 0.22, pan: Double.random(in: -0.35...0.35)),
            ])

        case .finale:
            // Majestic Apple-like resolving Cmaj9 chord bloom (exact base).
            synth.trigger([
                VoiceSpec(freq: 130.81, amp: 0.11, attack: 0.08, decay: 3.2, delay: 0.00, overtone: 0.10, pan: 0.0),   // C3
                VoiceSpec(freq: 196.00, amp: 0.09, attack: 0.09, decay: 3.0, delay: 0.04, overtone: 0.14, pan: -0.22), // G3
                VoiceSpec(freq: 261.63, amp: 0.09, attack: 0.09, decay: 3.0, delay: 0.07, overtone: 0.16, pan: 0.22),  // C4
                VoiceSpec(freq: 329.63, amp: 0.08, attack: 0.10, decay: 2.9, delay: 0.11, overtone: 0.20, pan: -0.15), // E4
                VoiceSpec(freq: 392.00, amp: 0.08, attack: 0.10, decay: 2.8, delay: 0.15, overtone: 0.22, pan: 0.15),  // G4
                VoiceSpec(freq: 493.88, amp: 0.07, attack: 0.11, decay: 2.7, delay: 0.20, overtone: 0.25, pan: -0.28), // B4
                VoiceSpec(freq: 587.33, amp: 0.065, attack: 0.11, decay: 2.7, delay: 0.25, overtone: 0.25, pan: 0.28), // D5
                VoiceSpec(freq: 783.99, amp: 0.060, attack: 0.12, decay: 3.0, delay: 0.31, overtone: 0.22, pan: 0.0),  // G5
            ])
        }
    }

    private func triggerFeltChord(
        _ notes: [(freq: Double, amp: Double, attack: Double, decay: Double, delay: Double, pan: Double, bright: Double)]
    ) {
        let specs = notes.map { note in
            VoiceSpec(
                freq: note.freq,
                amp: note.amp,
                attack: note.attack,
                decay: note.decay,
                delay: note.delay,
                overtone: 0.0,
                pan: note.pan,
                timbre: .felt,
                bright: note.bright
            )
        }
        synth.trigger(specs)
        for note in notes {
            tactile.triggerThock(
                startFreq: min(340.0, note.freq * 0.75 + 90.0),
                endFreq: 75.0,
                bodyAmp: note.amp * 0.24,
                clickAmp: 0.0,
                clickCutoff: 900.0,
                decay: 0.018,
                delay: note.delay,
                pan: note.pan
            )
        }
    }
}

/// Thread-safe holder for the live `AVAudioEngine` mutated exclusively on `audioQueue`.
private nonisolated final class AudioEngineBox: Sendable {
    /// The engine as the lock holds it. `AVAudioEngine` is not `Sendable`, so a bare one stored into the lock's
    /// `inout sending` state joins the caller's region, which the fleet's strict region check refuses ("'inout
    /// sending' parameter 'state' cannot be task-isolated at end of function"); held this way, no region is merged.
    /// The box takes the engine from `install`'s `sending` parameter, so no other owner keeps it.
    // crash-allow: the engine comes in through `sending` (no other owner) and is only used under the lock.
    private struct HeldEngine: @unchecked Sendable {
        let engine: AVAudioEngine
    }

    private struct Slot {
        var held: HeldEngine?
        var generation: UInt64 = 0
    }

    private let slot = Mutex(Slot())

    var isEngineRunning: Bool {
        slot.withLock { $0.held?.engine.isRunning ?? false }
    }

    func install(_ next: sending AVAudioEngine, generation: UInt64) {
        let incoming = HeldEngine(engine: next)
        slot.withLock { state in
            state.held?.engine.stop()
            state.held = incoming
            state.generation = generation
        }
    }

    func stopIfMatching(generation: UInt64) {
        slot.withLock { state in
            guard state.generation == generation else { return }
            state.held?.engine.stop()
            state.held = nil
        }
    }

    func stopAndClear() {
        slot.withLock { state in
            state.held?.engine.mainMixerNode.outputVolume = 0
            state.held?.engine.stop()
            state.held = nil
        }
    }

    func setVolume(_ volume: Float) {
        slot.withLock { state in
            state.held?.engine.mainMixerNode.outputVolume = volume
        }
    }
}

private nonisolated struct MonoSample: Sendable {
    let samples: [Float]
    let rateScale: Double
}

private nonisolated struct StereoSample: Sendable {
    let left: [Float]
    let right: [Float]
    let rateScale: Double
}

/// Immutable decoded WAV sample bank swapped atomically into `TactileCore` once background I/O completes.
private nonisolated struct LoadedSFXBank: Sendable {
    let keystrokes: [MonoSample]
    let returnKey: MonoSample?
    let mouseClick: MonoSample?
    let splash: StereoSample?
    let textBreak: StereoSample?
}

private nonisolated enum VoiceTimbre: Sendable {
    case chime
    case felt
}

private nonisolated struct VoiceSpec: Sendable {
    let freq: Double
    let amp: Double
    let attack: Double
    let decay: Double
    let delay: Double
    let overtone: Double
    let pan: Double
    let timbre: VoiceTimbre
    let bright: Double

    init(
        freq: Double,
        amp: Double,
        attack: Double,
        decay: Double,
        delay: Double,
        overtone: Double,
        pan: Double,
        timbre: VoiceTimbre = .chime,
        bright: Double = 2.4
    ) {
        self.freq = freq
        self.amp = amp
        self.attack = attack
        self.decay = decay
        self.delay = delay
        self.overtone = overtone
        self.pan = pan
        self.timbre = timbre
        self.bright = bright
    }
}

/// Lock-protected real-time polyphonic chime + evolving ambient pad renderer.
/// Marked `nonisolated` because `CmuxNextOnboarding` builds with default MainActor isolation
/// and `AVAudioSourceNode` invokes the render callback on CoreAudio's real-time IO thread.
private nonisolated final class SynthCore: Sendable {
    private struct ActiveVoice {
        var freq: Double = 0
        var amp: Double = 0
        var attack: Double = 0.01
        var decay: Double = 1.0
        var delayRemaining: Double = 0
        var age: Double = 0
        var phase1: Double = 0
        var phase2: Double = 0
        var phase3: Double = 0
        var overtone: Double = 0.2
        var panL: Double = 0.707
        var panR: Double = 0.707
        var timbre: VoiceTimbre = .chime
        var bright: Double = 2.4
        var lp1: Double = 0
        var lp2: Double = 0
        var active: Bool = false
    }

    private struct CinemaSwell {
        var active: Bool = false
        var age: Double = 0
        var buildDur: Double = 0.95
        var totalDur: Double = 3.35
        var filterStart: Double = 115
        var filterPeak: Double = 2250
        var noteCount: Int = 6
        var freqs: [Double] = [92.50, 138.59, 185.00, 233.08, 277.18, 369.99]
        var phaseA: [Double] = Array(repeating: 0, count: 6)
        var phaseB: [Double] = Array(repeating: 0, count: 6)
        var lpL: Double = 0
        var bpL: Double = 0
        var lpR: Double = 0
        var bpR: Double = 0
        var airLp: Double = 0
        var airBp: Double = 0
        var rng: UInt64 = 0x9E37_79B9_7F4A_7C15

        mutating func nextNoise() -> Double {
            var x = rng
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            rng = x
            return (Double(x & 0xFFFF_FFFF) / Double(UInt32.max)) * 2.0 - 1.0
        }
    }

    private struct State {
        var voices: [ActiveVoice] = Array(repeating: ActiveVoice(), count: 32)
        var nextVoiceIndex = 0
        var swell = CinemaSwell()
        var padPhaseL: [Double] = Array(repeating: 0, count: 6)
        var padPhaseR: [Double] = Array(repeating: 0, count: 6)
        var padFreqCurrent: [Double] = SynthCore.chords[0]
        var padClock: Double = 0
        var ambientGain: Double = 0
        var ambientTarget: Double = 0
        var startupRamp: Double = 0
    }

    // 4-chord luminous ambient progression: Cmaj9 -> Fmaj9(#11) -> Am9 -> G6/9
    private static let chords: [[Double]] = [
        [130.81, 196.00, 246.94, 293.66, 329.63, 392.00], // Cmaj9
        [174.61, 220.00, 261.63, 329.63, 369.99, 392.00], // Fmaj9#11
        [110.00, 164.81, 246.94, 261.63, 329.63, 392.00], // Am9
        [196.00, 246.94, 293.66, 329.63, 440.00, 493.88], // G6/9
    ]

    private let state = Mutex(State())

    func resetStartupRamp() {
        state.withLock { $0.startupRamp = 0 }
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let core = self
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            core.render(frameCount: Int(frameCount), sampleRate: 48_000, bufferList: audioBufferList)
            return noErr
        }
    }

    func setAmbientTarget(_ target: Double) {
        state.withLock { $0.ambientTarget = target }
    }

    func clearVoices() {
        state.withLock { s in
            for i in s.voices.indices {
                s.voices[i].active = false
            }
            s.swell.active = false
            s.ambientGain = 0
        }
    }

    func triggerMonolithSwell(notes: [Double], buildDur: Double, filterStart: Double, filterPeak: Double) {
        state.withLock { s in
            let count = min(6, notes.count)
            var freqs = Array(repeating: 0.0, count: 6)
            for i in 0..<count { freqs[i] = notes[i] }
            s.swell = CinemaSwell(
                active: true,
                age: 0,
                buildDur: max(0.2, buildDur),
                totalDur: max(0.2, buildDur) + 2.4,
                filterStart: filterStart,
                filterPeak: filterPeak,
                noteCount: count,
                freqs: freqs
            )
        }
    }

    func trigger(_ specs: [VoiceSpec]) {
        state.withLock { s in
            for spec in specs {
                let idx = s.nextVoiceIndex
                s.nextVoiceIndex = (s.nextVoiceIndex + 1) % s.voices.count
                let angle = (spec.pan + 1.0) * 0.25 * Double.pi
                s.voices[idx] = ActiveVoice(
                    freq: spec.freq,
                    amp: spec.amp,
                    attack: max(0.002, spec.attack),
                    decay: max(0.03, spec.decay),
                    delayRemaining: max(0, spec.delay),
                    age: 0,
                    phase1: 0,
                    phase2: 0,
                    phase3: 0,
                    overtone: spec.overtone,
                    panL: cos(angle),
                    panR: sin(angle),
                    timbre: spec.timbre,
                    bright: spec.bright,
                    lp1: 0,
                    lp2: 0,
                    active: true
                )
            }
        }
    }

    func render(frameCount: Int, sampleRate: Double, bufferList: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard abl.count >= 2,
              let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let right = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
            return
        }
        let maxL = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.stride
        let maxR = Int(abl[1].mDataByteSize) / MemoryLayout<Float>.stride
        let safeFrames = min(frameCount, min(maxL, maxR))
        guard safeFrames > 0 else { return }

        // NEVER block CoreAudio's real-time IO thread; output clean silence on a rare lock collision.
        let rendered: Void? = state.withLockIfAvailable { s in
            var anyActive = s.ambientGain > 0.0005 || s.ambientTarget > 0.0005 || s.swell.active
            if !anyActive {
                for i in 0..<s.voices.count where s.voices[i].active {
                    anyActive = true
                    break
                }
            }
            let dt = 1.0 / sampleRate
            if !anyActive {
                if s.startupRamp < 1.0 {
                    s.startupRamp = min(1.0, s.startupRamp + Double(safeFrames) * dt / 0.025)
                }
                memset(left, 0, safeFrames * MemoryLayout<Float>.stride)
                memset(right, 0, safeFrames * MemoryLayout<Float>.stride)
                return
            }

            let twoPi = 2.0 * Double.pi

            for frame in 0..<safeFrames {
                if s.startupRamp < 1.0 {
                    s.startupRamp = min(1.0, s.startupRamp + dt / 0.025)
                }
                let rate = s.ambientTarget > s.ambientGain ? 0.65 : 1.5
                s.ambientGain += (s.ambientTarget - s.ambientGain) * min(1.0, dt * rate)

                var outL = 0.0
                var outR = 0.0

                if s.ambientGain > 0.0005 {
                    s.padClock += dt
                    let chordDuration = 7.5
                    let chordIndex = Int(s.padClock / chordDuration) % Self.chords.count
                    let targetChord = Self.chords[chordIndex]
                    let breath = 0.78 + 0.22 * sin(s.padClock * 0.42)
                    let padScale = s.ambientGain * 0.030 * breath

                    for i in 0..<6 {
                        s.padFreqCurrent[i] += (targetChord[i] - s.padFreqCurrent[i]) * (dt * 0.85)
                        let f = s.padFreqCurrent[i]
                        let detune = 0.35 + Double(i) * 0.08
                        s.padPhaseL[i] += twoPi * (f - detune) * dt
                        s.padPhaseR[i] += twoPi * (f + detune) * dt
                        if s.padPhaseL[i] > twoPi { s.padPhaseL[i] -= twoPi }
                        if s.padPhaseR[i] > twoPi { s.padPhaseR[i] -= twoPi }

                        let sL = sin(s.padPhaseL[i]) + 0.14 * sin(s.padPhaseL[i] * 2.0) + 0.04 * sin(s.padPhaseL[i] * 3.0)
                        let sR = sin(s.padPhaseR[i]) + 0.14 * sin(s.padPhaseR[i] * 2.0) + 0.04 * sin(s.padPhaseR[i] * 3.0)
                        let weight = (i == 0 ? 1.15 : (i >= 4 ? 0.65 : 0.90))
                        outL += sL * padScale * weight
                        outR += sR * padScale * weight
                    }
                }

                for i in 0..<s.voices.count where s.voices[i].active {
                    if s.voices[i].delayRemaining > 0 {
                        s.voices[i].delayRemaining -= dt
                        continue
                    }
                    let age = s.voices[i].age
                    s.voices[i].age = age + dt

                    let env: Double
                    if age < s.voices[i].attack {
                        let t = age / s.voices[i].attack
                        env = 0.5 - 0.5 * cos(t * Double.pi)
                    } else {
                        let decayAge = age - s.voices[i].attack
                        env = exp(-decayAge * (4.8 / s.voices[i].decay))
                        if env < 0.0002 {
                            s.voices[i].active = false
                            continue
                        }
                    }

                    let f = s.voices[i].freq
                    let sample: Double
                    switch s.voices[i].timbre {
                    case .chime:
                        s.voices[i].phase1 += twoPi * f * dt
                        s.voices[i].phase2 += twoPi * (f * 2.0) * dt
                        s.voices[i].phase3 += twoPi * (f * 2.998) * dt
                        if s.voices[i].phase1 > twoPi { s.voices[i].phase1 -= twoPi }
                        if s.voices[i].phase2 > twoPi { s.voices[i].phase2 -= twoPi }
                        if s.voices[i].phase3 > twoPi { s.voices[i].phase3 -= twoPi }

                        let overtoneDecay = exp(-age * 4.2)
                        sample = (
                            sin(s.voices[i].phase1)
                            + s.voices[i].overtone * overtoneDecay * sin(s.voices[i].phase2)
                            + (s.voices[i].overtone * 0.35) * overtoneDecay * sin(s.voices[i].phase3)
                        ) * s.voices[i].amp * env

                    case .felt:
                        // Acoustic unison detuned triangle + sine pair through a dynamic warm 2-pole lowpass.
                        s.voices[i].phase1 += twoPi * max(20.0, f - 0.28) * dt
                        s.voices[i].phase2 += twoPi * (f + 0.28) * dt
                        if s.voices[i].phase1 > twoPi { s.voices[i].phase1 -= twoPi }
                        if s.voices[i].phase2 > twoPi { s.voices[i].phase2 -= twoPi }

                        let tri = 1.0 - 2.0 * abs(s.voices[i].phase1 / Double.pi - 1.0)
                        let raw = (0.46 * tri + 0.62 * sin(s.voices[i].phase2)) * s.voices[i].amp * env

                        let startFc = min(2600.0, f * s.voices[i].bright)
                        let endFc = max(260.0, f * 1.4)
                        let sweepSpan = max(0.05, min(s.voices[i].decay, 0.65))
                        let u = min(1.0, age / sweepSpan)
                        let fc = startFc * pow(endFc / max(1.0, startFc), u)
                        let alpha = 1.0 - exp(-twoPi * fc * dt)
                        s.voices[i].lp1 += (raw - s.voices[i].lp1) * alpha
                        s.voices[i].lp2 += (s.voices[i].lp1 - s.voices[i].lp2) * alpha
                        sample = s.voices[i].lp2
                    }

                    outL += sample * s.voices[i].panL
                    outR += sample * s.voices[i].panR
                }

                if s.swell.active {
                    let age = s.swell.age
                    s.swell.age = age + dt
                    if age >= s.swell.totalDur {
                        s.swell.active = false
                    } else {
                        let build = s.swell.buildDur
                        // Exponential cinema crescendo build-up peaking at `build`, then smooth hall decay
                        let env: Double
                        if age < build * 0.45 {
                            let u = age / (build * 0.45)
                            env = 0.001 * pow(0.08 / 0.001, u)
                        } else if age < build {
                            let u = (age - build * 0.45) / (build * 0.55)
                            env = 0.08 * pow(0.42 / 0.08, u)
                        } else {
                            let rel = max(0, age - build - 0.04)
                            env = 0.42 * exp(-rel / 0.72)
                        }

                        // Sweeping resonant lowpass (`filterStart -> filterPeak -> 340 Hz`)
                        let fc: Double
                        if age < build {
                            let u = age / build
                            fc = s.swell.filterStart * pow(s.swell.filterPeak / s.swell.filterStart, u)
                        } else {
                            let u = min(1.0, (age - build) / 1.8)
                            fc = s.swell.filterPeak * pow(340.0 / s.swell.filterPeak, u)
                        }

                        var rawL = 0.0
                        var rawR = 0.0
                        let nCount = s.swell.noteCount
                        for idx in 0..<nCount {
                            let baseFreq = s.swell.freqs[idx]
                            let fA = baseFreq * (1.0 - 0.00264)
                            let fB = baseFreq * (1.0 + 0.00264)
                            var pA = s.swell.phaseA[idx] + fA * dt
                            var pB = s.swell.phaseB[idx] + fB * dt
                            if pA >= 1.0 { pA -= 1.0 }
                            if pB >= 1.0 { pB -= 1.0 }
                            s.swell.phaseA[idx] = pA
                            s.swell.phaseB[idx] = pB

                            let sawA = 2.0 * pA - 1.0
                            let oscB: Double = idx < 2 ? (2.0 * pB - 1.0) : (1.0 - 4.0 * abs(pB - 0.5))
                            let weight = idx == 0 ? 0.24 : (idx < 3 ? 0.17 : 0.13)
                            let voiceVal = (sawA + oscB) * 0.5 * weight
                            let spread = nCount > 1 ? (Double(idx) / Double(nCount - 1)) * 2.0 - 1.0 : 0.0
                            let panAngle = (spread * 0.45 + 1.0) * 0.25 * Double.pi
                            rawL += voiceVal * cos(panAngle)
                            rawR += voiceVal * sin(panAngle)
                        }

                        let fSvf = min(0.38, 2.0 * sin(Double.pi * fc / sampleRate))
                        let damp = 0.625 // Q = 1.6
                        let hpL = rawL * env - s.swell.lpL - damp * s.swell.bpL
                        s.swell.bpL += fSvf * hpL
                        s.swell.lpL += fSvf * s.swell.bpL

                        let hpR = rawR * env - s.swell.lpR - damp * s.swell.bpR
                        s.swell.bpR += fSvf * hpR
                        s.swell.lpR += fSvf * s.swell.bpR

                        outL += s.swell.lpL
                        outR += s.swell.lpR

                        // Reverse-air dark cinema riser sweeping into the peak at `build`
                        if age < build + 0.40 {
                            let airEnv: Double
                            let airFc: Double
                            if age < build {
                                let u = age / build
                                airEnv = 0.001 * pow(0.14 / 0.001, u)
                                airFc = 110.0 * pow(1450.0 / 110.0, u)
                            } else {
                                let u = min(1.0, (age - build) / 0.38)
                                airEnv = 0.14 * pow(0.001 / 0.14, u)
                                airFc = 1450.0 * pow(240.0 / 1450.0, min(1.0, (age - build) / 0.35))
                            }
                            let wn = s.swell.nextNoise()
                            let af = min(0.34, 2.0 * sin(Double.pi * airFc / sampleRate))
                            let ahp = wn - s.swell.airLp - 0.667 * s.swell.airBp
                            s.swell.airBp += af * ahp
                            s.swell.airLp += af * s.swell.airBp
                            let airOut = s.swell.airBp * airEnv
                            outL += airOut * 0.72
                            outR += airOut * 0.72
                        }
                    }
                }

                left[frame] = Float(tanh(outL) * s.startupRamp)
                right[frame] = Float(tanh(outR) * s.startupRamp)
            }
        }
        if rendered == nil {
            memset(left, 0, safeFrames * MemoryLayout<Float>.stride)
            memset(right, 0, safeFrames * MemoryLayout<Float>.stride)
        }
    }
}

/// Dry, zero-reverb real-time DSP renderer for intimate tactile SFX: MacBook keystrokes, Return key,
/// delicate terminal output ticks, soft bezel drop taps, and a silky clean harmonic + velvet-air swoosh.
private nonisolated final class TactileCore: Sendable {
    private struct ThockVoice {
        var active: Bool = false
        var delayRemaining: Double = 0
        var age: Double = 0
        var decay: Double = 0.022
        var startFreq: Double = 240
        var endFreq: Double = 110
        var phase: Double = 0
        var bodyAmp: Double = 0.1
        var clickAmp: Double = 0.035
        var clickCutoff: Double = 2200
        var lp: Double = 0
        var bp: Double = 0
        var panL: Double = 0.707
        var panR: Double = 0.707
    }

    private struct SampleVoice {
        enum Kind { case keystroke, returnKey, mouseClick }
        var active: Bool = false
        var kind: Kind = .keystroke
        var sampleIndex: Int = 0
        var position: Double = 0
        var rate: Double = 1.0
        var gain: Double = 0.45
        var panL: Double = 0.707
        var panR: Double = 0.707
    }

    private struct CleanSwoosh {
        enum Mode { case swoosh, monolithSub }
        var active: Bool = false
        var mode: Mode = .swoosh
        var age: Double = 0
        var span: Double = 0.46
        var buildDur: Double = 0.95
        var subFreq: Double = 46.25
        var amp: Double = 0.36
        var subPhase: Double = 0
        var lpL: Double = 0
        var bpL: Double = 0
        var lpR: Double = 0
        var bpR: Double = 0
    }

    private struct State {
        var thocks: [ThockVoice] = Array(repeating: ThockVoice(), count: 40)
        var nextThockIndex = 0
        var sampleVoices: [SampleVoice] = Array(repeating: SampleVoice(), count: 16)
        var nextSampleVoiceIndex = 0
        var bank: LoadedSFXBank?
        var splashTypingActive = false
        var splashTypingPos: Double = 0
        var splashTypingGain: Double = 0.62
        var textBreakActive = false
        var textBreakPos: Double = 0
        var textBreakGain: Double = 0.54
        var swoosh = CleanSwoosh()
        var rng: UInt64 = 0xD1B5_4A32_D192_ED03
        var startupRamp: Double = 0

        mutating func nextWhiteNoise() -> Double {
            var x = rng
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            rng = x
            return (Double(x & 0xFFFF_FFFF) / Double(UInt32.max)) * 2.0 - 1.0
        }
    }

    private let state = Mutex(State())

    func resetStartupRamp() {
        state.withLock { $0.startupRamp = 0 }
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let core = self
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            core.render(frameCount: Int(frameCount), sampleRate: 48_000, bufferList: audioBufferList)
            return noErr
        }
    }

    func setBundledSamples(_ newBank: LoadedSFXBank) {
        state.withLock { $0.bank = newBank }
    }

    func triggerSplashTyping(gain: Double) -> Bool {
        state.withLock { s in
            guard let splash = s.bank?.splash, !splash.left.isEmpty else { return false }
            s.splashTypingActive = true
            s.splashTypingPos = 0
            s.splashTypingGain = gain
            return true
        }
    }

    func triggerTextBreakSample(gain: Double) -> Bool {
        state.withLock { s in
            guard let textBreak = s.bank?.textBreak, !textBreak.left.isEmpty else { return false }
            s.textBreakActive = true
            s.textBreakPos = 0
            s.textBreakGain = gain
            return true
        }
    }

    func triggerKeystrokeSample(index: Int, rate: Double, gain: Double, pan: Double) -> Bool {
        state.withLock { s in
            guard let keys = s.bank?.keystrokes, !keys.isEmpty else { return false }
            for i in s.sampleVoices.indices where s.sampleVoices[i].active && s.sampleVoices[i].kind == .keystroke {
                s.sampleVoices[i].gain *= 0.45
            }
            let voiceIdx = s.nextSampleVoiceIndex
            s.nextSampleVoiceIndex = (s.nextSampleVoiceIndex + 1) % s.sampleVoices.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            let sampleIdx = abs(index) % keys.count
            s.sampleVoices[voiceIdx] = SampleVoice(
                active: true,
                kind: .keystroke,
                sampleIndex: sampleIdx,
                position: 0,
                rate: rate * keys[sampleIdx].rateScale,
                gain: gain,
                panL: cos(angle),
                panR: sin(angle)
            )
            return true
        }
    }

    func triggerReturnSample(gain: Double, pan: Double) -> Bool {
        state.withLock { s in
            guard let ret = s.bank?.returnKey else { return false }
            let voiceIdx = s.nextSampleVoiceIndex
            s.nextSampleVoiceIndex = (s.nextSampleVoiceIndex + 1) % s.sampleVoices.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            s.sampleVoices[voiceIdx] = SampleVoice(
                active: true,
                kind: .returnKey,
                sampleIndex: 0,
                position: 0,
                rate: ret.rateScale,
                gain: gain,
                panL: cos(angle),
                panR: sin(angle)
            )
            return true
        }
    }

    func triggerMouseClickSample(rate: Double, gain: Double, pan: Double) -> Bool {
        state.withLock { s in
            guard let click = s.bank?.mouseClick else { return false }
            let voiceIdx = s.nextSampleVoiceIndex
            s.nextSampleVoiceIndex = (s.nextSampleVoiceIndex + 1) % s.sampleVoices.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            s.sampleVoices[voiceIdx] = SampleVoice(
                active: true,
                kind: .mouseClick,
                sampleIndex: 0,
                position: 0,
                rate: rate * click.rateScale,
                gain: gain,
                panL: cos(angle),
                panR: sin(angle)
            )
            return true
        }
    }

    func clear() {
        state.withLock { s in
            for i in s.thocks.indices { s.thocks[i].active = false }
            for i in s.sampleVoices.indices { s.sampleVoices[i].active = false }
            s.splashTypingActive = false
            s.splashTypingPos = 0
            s.textBreakActive = false
            s.textBreakPos = 0
            s.swoosh.active = false
        }
    }

    func triggerThock(
        startFreq: Double,
        endFreq: Double,
        bodyAmp: Double,
        clickAmp: Double,
        clickCutoff: Double,
        decay: Double,
        delay: Double,
        pan: Double
    ) {
        state.withLock { s in
            let idx = s.nextThockIndex
            s.nextThockIndex = (s.nextThockIndex + 1) % s.thocks.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            s.thocks[idx] = ThockVoice(
                active: true,
                delayRemaining: max(0, delay),
                age: 0,
                decay: max(0.008, decay),
                startFreq: startFreq,
                endFreq: endFreq,
                phase: 0,
                bodyAmp: bodyAmp,
                clickAmp: clickAmp,
                clickCutoff: clickCutoff,
                lp: 0,
                bp: 0,
                panL: cos(angle),
                panR: sin(angle)
            )
        }
    }

    func triggerCleanSwoosh(span: Double, amp: Double) {
        state.withLock { s in
            s.swoosh = CleanSwoosh(
                active: true,
                mode: .swoosh,
                age: 0,
                span: max(0.14, span),
                amp: amp
            )
        }
    }

    func triggerMonolithSub(buildDur: Double, subFreq: Double, amp: Double) {
        state.withLock { s in
            s.swoosh = CleanSwoosh(
                active: true,
                mode: .monolithSub,
                age: 0,
                span: max(0.2, buildDur) + 1.9,
                buildDur: max(0.2, buildDur),
                subFreq: subFreq,
                amp: amp
            )
        }
    }

    func render(frameCount: Int, sampleRate: Double, bufferList: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard abl.count >= 2,
              let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let right = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
            return
        }
        let maxL = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.stride
        let maxR = Int(abl[1].mDataByteSize) / MemoryLayout<Float>.stride
        let safeFrames = min(frameCount, min(maxL, maxR))
        guard safeFrames > 0 else { return }

        // NEVER block CoreAudio's real-time IO thread; output clean silence on rare lock contention.
        let rendered: Void? = state.withLockIfAvailable { s in
            var anyActive = s.splashTypingActive || s.textBreakActive || s.swoosh.active
            if !anyActive {
                for i in 0..<s.sampleVoices.count where s.sampleVoices[i].active { anyActive = true; break }
            }
            if !anyActive {
                for i in 0..<s.thocks.count where s.thocks[i].active { anyActive = true; break }
            }
            let dt = 1.0 / sampleRate
            if !anyActive {
                if s.startupRamp < 1.0 {
                    s.startupRamp = min(1.0, s.startupRamp + Double(safeFrames) * dt / 0.025)
                }
                memset(left, 0, safeFrames * MemoryLayout<Float>.stride)
                memset(right, 0, safeFrames * MemoryLayout<Float>.stride)
                return
            }

            let twoPi = 2.0 * Double.pi
            let currentBank = s.bank

            for frame in 0..<safeFrames {
                if s.startupRamp < 1.0 {
                    s.startupRamp = min(1.0, s.startupRamp + dt / 0.025)
                }
                var outL = 0.0
                var outR = 0.0

                if s.splashTypingActive, let splash = currentBank?.splash {
                    let idx = Int(s.splashTypingPos)
                    if idx < splash.left.count - 1 && idx < splash.right.count - 1 {
                        let frac = s.splashTypingPos - Double(idx)
                        let lVal = Double(splash.left[idx]) * (1.0 - frac) + Double(splash.left[idx + 1]) * frac
                        let rVal = Double(splash.right[idx]) * (1.0 - frac) + Double(splash.right[idx + 1]) * frac
                        outL += lVal * s.splashTypingGain
                        outR += rVal * s.splashTypingGain
                        s.splashTypingPos += splash.rateScale
                    } else {
                        s.splashTypingActive = false
                    }
                } else if s.splashTypingActive {
                    s.splashTypingActive = false
                }

                if s.textBreakActive, let textBreak = currentBank?.textBreak {
                    let idx = Int(s.textBreakPos)
                    if idx < textBreak.left.count - 1 && idx < textBreak.right.count - 1 {
                        let frac = s.textBreakPos - Double(idx)
                        let lVal = Double(textBreak.left[idx]) * (1.0 - frac) + Double(textBreak.left[idx + 1]) * frac
                        let rVal = Double(textBreak.right[idx]) * (1.0 - frac) + Double(textBreak.right[idx + 1]) * frac
                        outL += lVal * s.textBreakGain
                        outR += rVal * s.textBreakGain
                        s.textBreakPos += textBreak.rateScale
                    } else {
                        s.textBreakActive = false
                    }
                } else if s.textBreakActive {
                    s.textBreakActive = false
                }

                if let currentBank {
                    for i in 0..<s.sampleVoices.count where s.sampleVoices[i].active {
                        let sampleVal: Double
                        let pos = s.sampleVoices[i].position
                        let idx = Int(pos)
                        let frac = pos - Double(idx)
                        switch s.sampleVoices[i].kind {
                        case .returnKey:
                            guard let ret = currentBank.returnKey, idx < ret.samples.count - 1 else {
                                s.sampleVoices[i].active = false
                                continue
                            }
                            sampleVal = Double(ret.samples[idx]) * (1.0 - frac) + Double(ret.samples[idx + 1]) * frac
                        case .mouseClick:
                            guard let click = currentBank.mouseClick, idx < click.samples.count - 1 else {
                                s.sampleVoices[i].active = false
                                continue
                            }
                            sampleVal = Double(click.samples[idx]) * (1.0 - frac) + Double(click.samples[idx + 1]) * frac
                        case .keystroke:
                            let kIdx = s.sampleVoices[i].sampleIndex
                            guard kIdx < currentBank.keystrokes.count else {
                                s.sampleVoices[i].active = false
                                continue
                            }
                            let samples = currentBank.keystrokes[kIdx].samples
                            guard idx < samples.count - 1 else {
                                s.sampleVoices[i].active = false
                                continue
                            }
                            sampleVal = Double(samples[idx]) * (1.0 - frac) + Double(samples[idx + 1]) * frac
                        }
                        let val = sampleVal * s.sampleVoices[i].gain
                        outL += val * s.sampleVoices[i].panL
                        outR += val * s.sampleVoices[i].panR
                        s.sampleVoices[i].position = pos + s.sampleVoices[i].rate
                    }
                }

                for i in 0..<s.thocks.count where s.thocks[i].active {
                    if s.thocks[i].delayRemaining > 0 {
                        s.thocks[i].delayRemaining -= dt
                        continue
                    }
                    let age = s.thocks[i].age
                    s.thocks[i].age = age + dt

                    let bodyEnv = exp(-age / s.thocks[i].decay)
                    if bodyEnv < 0.0005 {
                        s.thocks[i].active = false
                        continue
                    }
                    let pitchDrop = exp(-age * 165.0)
                    let freq = s.thocks[i].endFreq + (s.thocks[i].startFreq - s.thocks[i].endFreq) * pitchDrop
                    s.thocks[i].phase += twoPi * freq * dt
                    if s.thocks[i].phase > twoPi { s.thocks[i].phase -= twoPi }

                    let attack = min(1.0, age / 0.0007)
                    let body = sin(s.thocks[i].phase) * s.thocks[i].bodyAmp * bodyEnv * attack

                    let clickEnv = exp(-age / 0.0038) * attack
                    var click = 0.0
                    if clickEnv > 0.001 && s.thocks[i].clickAmp > 0 {
                        let white = s.nextWhiteNoise()
                        let f = min(0.42, 2.0 * sin(Double.pi * s.thocks[i].clickCutoff / sampleRate))
                        let hp = white - s.thocks[i].lp - 0.65 * s.thocks[i].bp
                        s.thocks[i].bp += f * hp
                        s.thocks[i].lp += f * s.thocks[i].bp
                        click = s.thocks[i].bp * s.thocks[i].clickAmp * clickEnv
                    }

                    let sample = body + click
                    outL += sample * s.thocks[i].panL
                    outR += sample * s.thocks[i].panR
                }

                if s.swoosh.active {
                    let age = s.swoosh.age
                    let span = s.swoosh.span
                    s.swoosh.age += dt
                    if age >= span {
                        s.swoosh.active = false
                    } else {
                        switch s.swoosh.mode {
                        case .swoosh:
                            // Cinema Whip (1:1 from approved Splash Cinema Sound Lab):
                            // reverse suction -> crisp stereo whip pass (160 -> 2600 -> 340 Hz) + sub chest thump
                            let u = age / span
                            let apex = span * (0.27 / 0.46)
                            let nL = s.nextWhiteNoise()
                            let nR = s.nextWhiteNoise()
                            let fc: Double
                            let env: Double
                            if age < apex {
                                let au = age / apex
                                fc = 160.0 * pow(2600.0 / 160.0, au)
                                env = 0.001 * pow(1.0 / 0.001, au)
                            } else {
                                let ru = min(1.0, (age - apex) / max(0.02, span - apex))
                                fc = 2600.0 * pow(340.0 / 2600.0, ru)
                                env = pow(0.001, ru)
                            }
                            let fL = min(0.38, 2.0 * sin(Double.pi * (fc * 0.97) / sampleRate))
                            let fR = min(0.38, 2.0 * sin(Double.pi * (fc * 1.03) / sampleRate))
                            let damp = 0.54 // Q ~= 1.85
                            let hpL = nL - s.swoosh.lpL - damp * s.swoosh.bpL
                            s.swoosh.bpL += fL * hpL
                            s.swoosh.lpL += fL * s.swoosh.bpL
                            let hpR = nR - s.swoosh.lpR - damp * s.swoosh.bpR
                            s.swoosh.bpR += fR * hpR
                            s.swoosh.lpR += fR * s.swoosh.bpR

                            let pan = -0.55 + 1.10 * u
                            let angle = (pan + 1.0) * 0.25 * Double.pi
                            let airAmp = s.swoosh.amp * env
                            outL += s.swoosh.bpL * airAmp * cos(angle) * 1.15
                            outR += s.swoosh.bpR * airAmp * sin(angle) * 1.15

                            // Tight chest sub-thump peaking right at the whip apex (0.14 s .. 0.46 s)
                            let subStart = span * (0.14 / 0.46)
                            if age >= subStart {
                                let su = min(1.0, (age - subStart) / max(0.02, span - subStart))
                                let subFreq = 115.0 * pow(44.0 / 115.0, su)
                                s.swoosh.subPhase += twoPi * subFreq * dt
                                if s.swoosh.subPhase > twoPi { s.swoosh.subPhase -= twoPi }
                                let subEnv: Double
                                if age < apex {
                                    let a = (age - subStart) / max(0.01, apex - subStart)
                                    subEnv = 0.001 * pow(1.0 / 0.001, a)
                                } else {
                                    let r = min(1.0, (age - apex) / max(0.02, span - apex))
                                    subEnv = pow(0.001, r)
                                }
                                let subOut = sin(s.swoosh.subPhase) * 0.24 * subEnv
                                outL += subOut
                                outR += subOut
                            }

                        case .monolithSub:
                            // Dry F#1 sub-bass gravity rise (43.48 -> 46.25 Hz over 0.95 s, 1.9 s decay)
                            let build = s.swoosh.buildDur
                            let freq: Double
                            let env: Double
                            if age < build {
                                let u = age / build
                                freq = (s.swoosh.subFreq * 0.94) * pow(1.0 / 0.94, u)
                                env = 0.001 * pow(1.0 / 0.001, u)
                            } else {
                                let u = min(1.0, (age - build) / max(0.1, span - build))
                                freq = s.swoosh.subFreq
                                env = pow(0.001, u)
                            }
                            s.swoosh.subPhase += twoPi * freq * dt
                            if s.swoosh.subPhase > twoPi { s.swoosh.subPhase -= twoPi }
                            let subOut = sin(s.swoosh.subPhase) * s.swoosh.amp * env
                            outL += subOut
                            outR += subOut
                        }
                    }
                }

                left[frame] = Float(tanh(outL) * s.startupRamp)
                right[frame] = Float(tanh(outR) * s.startupRamp)
            }
        }
        if rendered == nil {
            memset(left, 0, safeFrames * MemoryLayout<Float>.stride)
            memset(right, 0, safeFrames * MemoryLayout<Float>.stride)
        }
    }
}
