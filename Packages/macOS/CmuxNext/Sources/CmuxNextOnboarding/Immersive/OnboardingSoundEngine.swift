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
        case arrival
        case typingSplash
        case keystroke
        case keyReturn
        case mouseClick
        case terminalPrint
        case textBreak
        case bezelDrop
        case logoSwoosh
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
            case .arrival: "Arrival"
            case .typingSplash: "Splash Typing"
            case .keystroke: "Keystroke"
            case .keyReturn: "Key Return"
            case .mouseClick: "Mouse Click"
            case .terminalPrint: "Terminal Print"
            case .textBreak: "Text Break"
            case .bezelDrop: "Bezel Drop"
            case .logoSwoosh: "Logo Swoosh"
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
        case .hover:
            guard now - lastHoverTime > 0.065 else { return }
            lastHoverTime = now
            synth.trigger([
                VoiceSpec(freq: 1318.51, amp: 0.032, attack: 0.004, decay: 0.09, delay: 0, overtone: 0.12, pan: 0.0), // E6
            ])

        case .arrival:
            // Ethereal rising Cmaj9 glass chord bloom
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
            // Clean isolated Return key strike balanced with soft composer keystrokes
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
            // Delicate, rapid dry micro-tick cascade as the welcome banner prints
            tactile.triggerThock(startFreq: 960, endFreq: 720, bodyAmp: 0.024, clickAmp: 0.014, clickCutoff: 2800, decay: 0.014, delay: 0.000, pan: -0.18)
            tactile.triggerThock(startFreq: 1120, endFreq: 860, bodyAmp: 0.022, clickAmp: 0.012, clickCutoff: 3000, decay: 0.014, delay: 0.034, pan: -0.04)
            tactile.triggerThock(startFreq: 1280, endFreq: 980, bodyAmp: 0.020, clickAmp: 0.011, clickCutoff: 3200, decay: 0.015, delay: 0.068, pan: 0.08)
            tactile.triggerThock(startFreq: 1460, endFreq: 1120, bodyAmp: 0.018, clickAmp: 0.010, clickCutoff: 3400, decay: 0.016, delay: 0.105, pan: 0.18)

        case .textBreak:
            // Real recorded stereo domino cascade (`text-break.wav`, 952 ms) spanning the entire
            // glyph detach, fall, bezel bounce, and settle naturally.
            _ = tactile.triggerTextBreakSample(gain: 0.54)

        case .bezelDrop:
            // Handled naturally by the middle swell of `text-break.wav`; stay quiet so nothing
            // artificial layers over the real domino cascade.
            break

        case .logoSwoosh:
            // Clean silk-smooth Apple-style harmonic glass glide + velvet low-passed air breath (zero harsh static)
            tactile.triggerCleanSwoosh(span: 0.28, amp: 0.12)
            synth.trigger([
                VoiceSpec(freq: 1318.51, amp: 0.022, attack: 0.014, decay: 0.30, delay: 0.13, overtone: 0.18, pan: 0.16), // E6 glass lock-in
            ])

        case .stepForward:
            // Silky ascending fifth + ninth glass swell
            synth.trigger([
                VoiceSpec(freq: 392.00, amp: 0.085, attack: 0.015, decay: 0.65, delay: 0.00, overtone: 0.22, pan: -0.18), // G4
                VoiceSpec(freq: 587.33, amp: 0.090, attack: 0.018, decay: 0.85, delay: 0.055, overtone: 0.28, pan: 0.14), // D5
                VoiceSpec(freq: 659.25, amp: 0.065, attack: 0.025, decay: 1.05, delay: 0.11, overtone: 0.18, pan: 0.24),  // E5
            ])

        case .stepBack:
            // Soft descending warm interval
            synth.trigger([
                VoiceSpec(freq: 587.33, amp: 0.075, attack: 0.014, decay: 0.50, delay: 0.00, overtone: 0.18, pan: 0.15),  // D5
                VoiceSpec(freq: 440.00, amp: 0.080, attack: 0.018, decay: 0.70, delay: 0.06, overtone: 0.16, pan: -0.15), // A4
            ])

        case .tourBeat1:
            synth.trigger([
                VoiceSpec(freq: 523.25, amp: 0.085, attack: 0.010, decay: 0.90, delay: 0.00, overtone: 0.28, pan: -0.25), // C5
                VoiceSpec(freq: 659.25, amp: 0.075, attack: 0.012, decay: 1.00, delay: 0.07, overtone: 0.26, pan: 0.05),  // E5
                VoiceSpec(freq: 783.99, amp: 0.065, attack: 0.015, decay: 1.15, delay: 0.14, overtone: 0.22, pan: 0.28),  // G5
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
            // Signature cmux angelic completion bell
            synth.trigger([
                VoiceSpec(freq: 783.99, amp: 0.10, attack: 0.006, decay: 1.10, delay: 0.00, overtone: 0.34, pan: -0.14),  // G5
                VoiceSpec(freq: 1174.66, amp: 0.095, attack: 0.006, decay: 1.50, delay: 0.095, overtone: 0.30, pan: 0.18), // D6
                VoiceSpec(freq: 1567.98, amp: 0.045, attack: 0.010, decay: 1.70, delay: 0.16, overtone: 0.18, pan: 0.0),   // G6
            ])

        case .interact:
            // Warm tactile glass droplet
            synth.trigger([
                VoiceSpec(freq: 880.00, amp: 0.075, attack: 0.005, decay: 0.38, delay: 0.00, overtone: 0.26, pan: -0.08), // A5
                VoiceSpec(freq: 1318.51, amp: 0.045, attack: 0.007, decay: 0.50, delay: 0.03, overtone: 0.18, pan: 0.10), // E6
            ])

        case .granted:
            // Radiant ascending major-9 triumph bloom
            synth.trigger([
                VoiceSpec(freq: 523.25, amp: 0.090, attack: 0.012, decay: 1.30, delay: 0.00, overtone: 0.26, pan: -0.25), // C5
                VoiceSpec(freq: 659.25, amp: 0.085, attack: 0.012, decay: 1.40, delay: 0.065, overtone: 0.26, pan: -0.08), // E5
                VoiceSpec(freq: 783.99, amp: 0.085, attack: 0.012, decay: 1.50, delay: 0.13, overtone: 0.28, pan: 0.10),  // G5
                VoiceSpec(freq: 987.77, amp: 0.075, attack: 0.015, decay: 1.65, delay: 0.195, overtone: 0.24, pan: 0.24), // B5
                VoiceSpec(freq: 1174.66, amp: 0.065, attack: 0.020, decay: 1.90, delay: 0.26, overtone: 0.20, pan: 0.0),  // D6
            ])

        case .nudge:
            // Soft muted double-tap glass knock when a gated step is still required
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
            // Majestic Apple-like resolving Cmaj9 chord bloom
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

private nonisolated struct VoiceSpec: Sendable {
    let freq: Double
    let amp: Double
    let attack: Double
    let decay: Double
    let delay: Double
    let overtone: Double
    let pan: Double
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
        var active: Bool = false
    }

    private struct State {
        var voices: [ActiveVoice] = Array(repeating: ActiveVoice(), count: 32)
        var nextVoiceIndex = 0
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
            s.ambientGain = 0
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
            var anyActive = s.ambientGain > 0.0005 || s.ambientTarget > 0.0005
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
                    s.voices[i].phase1 += twoPi * f * dt
                    s.voices[i].phase2 += twoPi * (f * 2.0) * dt
                    s.voices[i].phase3 += twoPi * (f * 2.998) * dt
                    if s.voices[i].phase1 > twoPi { s.voices[i].phase1 -= twoPi }
                    if s.voices[i].phase2 > twoPi { s.voices[i].phase2 -= twoPi }
                    if s.voices[i].phase3 > twoPi { s.voices[i].phase3 -= twoPi }

                    let overtoneDecay = exp(-age * 4.2)
                    let sample = (
                        sin(s.voices[i].phase1)
                        + s.voices[i].overtone * overtoneDecay * sin(s.voices[i].phase2)
                        + (s.voices[i].overtone * 0.35) * overtoneDecay * sin(s.voices[i].phase3)
                    ) * s.voices[i].amp * env

                    outL += sample * s.voices[i].panL
                    outR += sample * s.voices[i].panR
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
        var active: Bool = false
        var age: Double = 0
        var span: Double = 0.28
        var amp: Double = 0.12
        var phase1: Double = 0
        var phase2: Double = 0
        var lp1: Double = 0
        var lp2: Double = 0
        var hpPrev: Double = 0
        var hpOut: Double = 0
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
            s.swoosh.active = true
            s.swoosh.age = 0
            s.swoosh.span = max(0.10, span)
            s.swoosh.amp = amp
            s.swoosh.phase1 = 0
            s.swoosh.phase2 = 0
            s.swoosh.lp1 = 0
            s.swoosh.lp2 = 0
            s.swoosh.hpPrev = 0
            s.swoosh.hpOut = 0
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
                    let u = s.swoosh.age / s.swoosh.span
                    s.swoosh.age += dt
                    if u >= 1.0 {
                        s.swoosh.active = false
                    } else {
                        let ease = u < 0.5 ? 2.0 * u * u : 1.0 - pow(-2.0 * u + 2.0, 2.0) / 2.0
                        let bell = pow(max(0.0, sin(u * Double.pi)), 1.75)

                        let f1 = 290.0 + 590.0 * ease
                        let f2 = f1 * 1.5
                        s.swoosh.phase1 += twoPi * f1 * dt
                        s.swoosh.phase2 += twoPi * f2 * dt
                        if s.swoosh.phase1 > twoPi { s.swoosh.phase1 -= twoPi }
                        if s.swoosh.phase2 > twoPi { s.swoosh.phase2 -= twoPi }
                        let harmonic = (sin(s.swoosh.phase1) * 0.68 + sin(s.swoosh.phase2) * 0.24) * 0.52

                        let white = s.nextWhiteNoise()
                        let hpAlpha = 0.972
                        let hp = hpAlpha * (s.swoosh.hpOut + white - s.swoosh.hpPrev)
                        s.swoosh.hpPrev = white
                        s.swoosh.hpOut = hp

                        let airCutoff = 420.0 + 1230.0 * pow(max(0.0, sin(u * Double.pi)), 1.2)
                        let lpAlpha = min(0.32, twoPi * airCutoff * dt / (1.0 + twoPi * airCutoff * dt))
                        s.swoosh.lp1 += lpAlpha * (hp - s.swoosh.lp1)
                        s.swoosh.lp2 += lpAlpha * (s.swoosh.lp1 - s.swoosh.lp2)
                        let air = s.swoosh.lp2 * 0.42

                        let sample = (harmonic + air) * s.swoosh.amp * bell
                        let pan = -0.46 + 0.92 * ease
                        let angle = (pan + 1.0) * 0.25 * Double.pi
                        outL += sample * cos(angle)
                        outR += sample * sin(angle)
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
