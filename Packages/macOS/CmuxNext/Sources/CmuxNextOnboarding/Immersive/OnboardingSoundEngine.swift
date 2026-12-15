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
    private let splashPlanBox = SplashPlanBox()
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
    private nonisolated static let cachedSFXBank = Mutex<LoadedSFXBank?>(nil)
    private var hasStartedSampleLoad = false
    private var pendingPlayCues: [(cue: Cue, at: TimeInterval)] = []
    private var ringOutTask: Task<Void, Never>?
    private var wetIdleTask: Task<Void, Never>?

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
        if let cached = Self.cachedSFXBank.withLock({ $0 }) {
            hasStartedSampleLoad = true
            tactile.setBundledSamples(cached)
            hasLoadedSamples = true
            splashPlanBox.submit(synth: synth, tactile: tactile, engine: engineBox)
            notifySplashReadyIfNeeded()
            return
        }
        guard !hasStartedSampleLoad else { return }
        hasStartedSampleLoad = true
        let tactileCore = tactile
        let synthCore = synth
        let box = engineBox
        let planBox = splashPlanBox
        // task-owner: one-shot background read of bundled SFX WAV files into memory; exits once loaded.
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = Self.loadBundledSFXSamples()
            Self.cachedSFXBank.withLock { $0 = loaded }
            tactileCore.setBundledSamples(loaded)
            // An intro that began before its samples were in memory: its cues go in now.
            planBox.submit(synth: synthCore, tactile: tactileCore, engine: box)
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
            textBreak: readStereo(named: "text-break")
        )
    }

    public func start() {
        ringOutTask?.cancel()
        ringOutTask = nil
        preloadTypingSamplesIfNeeded()
        if isRunning, !engineBox.isEngineRunning {
            // CoreAudio stopped the graph (hardware route switch / wake); rebuild cleanly.
            stop()
        }
        guard !isRunning, !isStarting else {
            // Restore mixer output in case `finishAndStopAfterRingOut()` was mid-fade when onboarding reopened.
            let vol: Float = isMuted ? 0 : 0.85
            let box = engineBox
            audioQueue.async { box.setVolume(vol) }
            notifySplashReadyIfNeeded()
            return
        }
        isStarting = true
        didFinishAudioBoot = false
        startGeneration &+= 1
        let gen = startGeneration
        engineBox.beginGeneration(gen)
        startEngineOnAudioQueue(gen: gen, attempt: 0)
    }

    private func startEngineOnAudioQueue(gen: UInt64, attempt: Int) {
        let muted = isMuted
        let synthCore = synth
        let tactileCore = tactile
        let box = engineBox
        let planBox = splashPlanBox
        let log = logger
        let queue = audioQueue

        // Build, prepare, and start CoreAudio strictly off `@MainActor` so HAL bring-up and
        // `AVAudioUnitReverb` instantiation never stall initial Splash animation frames.
        queue.async { [weak self] in
            guard box.isCurrentGeneration(gen) else { return }
            let engine = AVAudioEngine()
            // Guard against 0-channel / 0-Hz hardware formats (headless Mac, virtual drivers,
            // mid-switch Bluetooth) which otherwise raise an uncatchable Obj-C NSException.
            let hwFormat = engine.outputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0,
                  hwFormat.channelCount > 0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
                if attempt == 0 {
                    queue.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
                        guard box.isCurrentGeneration(gen) else { return }
                        MainDelivery().run { [weak self] in
                            guard let self, self.startGeneration == gen, self.isStarting else { return }
                            self.startEngineOnAudioQueue(gen: gen, attempt: 1)
                        }
                    }
                    return
                }
                MainDelivery().run { [weak self] in
                    guard let self, self.startGeneration == gen else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.didFinishAudioBoot = true
                    self.pendingPlayCues.removeAll()
                    self.notifySplashReadyIfNeeded()
                }
                return
            }

            synthCore.resetStartupRamp()
            tactileCore.resetStartupRamp()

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
            // Start bypassed until the first chime fires so idle concert-hall reverb burns 0% CPU.
            eq.bypass = true
            reverb.bypass = true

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
            engine.mainMixerNode.outputVolume = muted ? 0 : 0.85
            engine.prepare()

            do {
                try engine.start()
            } catch {
                log.debug("Onboarding audio start attempt \(attempt) failed: \(error.localizedDescription, privacy: .public)")
                if attempt == 0 {
                    queue.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
                        guard box.isCurrentGeneration(gen) else { return }
                        MainDelivery().run { [weak self] in
                            guard let self, self.startGeneration == gen, self.isStarting else { return }
                            self.startEngineOnAudioQueue(gen: gen, attempt: 1)
                        }
                    }
                    return
                }
                MainDelivery().run { [weak self] in
                    guard let self, self.startGeneration == gen else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.didFinishAudioBoot = true
                    self.pendingPlayCues.removeAll()
                    self.notifySplashReadyIfNeeded()
                }
                return
            }

            let graph = AudioEngineBox.Graph(engine: engine, eq: eq, reverb: reverb)
            guard box.install(graph, generation: gen) else { return }
            // An intro that began before the engine ran: its cues go in now, each at its own time.
            planBox.submit(synth: synthCore, tactile: tactileCore, engine: box)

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
                let vol: Float = self.isMuted ? 0 : 0.85
                self.audioQueue.async {
                    box.setVolume(vol)
                }
                planBox.submit(synth: synthCore, tactile: tactileCore, engine: box)
                self.notifySplashReadyIfNeeded()
                self.flushPendingPlayCues()
            }
        }
    }

    private func queuePendingCueIfWorthKeeping(_ cue: Cue) {
        switch cue {
        case .hover, .cardShimmer, .keystroke, .cursorBlink, .typingSplash, .terminalPrint, .bezelDrop:
            return
        default:
            let now = ProcessInfo.processInfo.systemUptime
            pendingPlayCues.removeAll { now - $0.at > 1.5 }
            if pendingPlayCues.count >= 6 { pendingPlayCues.removeFirst() }
            pendingPlayCues.append((cue, now))
        }
    }

    private func flushPendingPlayCues() {
        let queued = pendingPlayCues
        pendingPlayCues.removeAll()
        guard !queued.isEmpty, isRunning, !isMuted else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for entry in queued where now - entry.at <= 1.5 {
            play(entry.cue)
        }
    }

    /// One cue of the page's intro timeline, at its time on that timeline.
    public struct SplashCue {
        public let cue: Cue
        public let atMs: Double
        public init(cue: Cue, atMs: Double) {
            self.cue = cue
            self.atMs = atMs
        }
    }

    /// The intro cues ``scheduleSplashCues(_:epochMs:)`` owns (the silent cursor blink included, so the
    /// page sends no message for it); the page plays every other cue with `play`.
    public static let splashScheduledCues: [Cue] = [.angelicWake, .cursorBlink, .splashKeystroke, .splashReturn, .textBreak, .logoSwoosh]

    /// Plays the intro's cues at their own times from one submission: each voice carries the delay to
    /// its cue, counted in samples by the render thread. No cue waits for the main thread, so a busy
    /// launch cannot delay or bunch the typing sounds. `epochMs` is the wall-clock time (ms since 1970)
    /// of the timeline's zero; a cue whose time has passed when the submission lands is left out.
    /// `joining`: these cues add to a timeline that already plays (the wake the opening terminal started
    /// before the page was up), so what sounds now rings on and what still waits is kept.
    public func scheduleSplashCues(_ cues: [SplashCue], epochMs: Double, joining: Bool = false) {
        ringOutTask?.cancel()
        ringOutTask = nil
        // What still waits for the engine or the samples, on the new timeline's clock.
        let waiting: [SplashCuePlan.Item] = splashPlanBox.plan.withLock { pending in
            defer { pending = nil }
            guard joining, let pending else { return [] }
            return pending.items.map { SplashCuePlan.Item(kind: $0.kind, atMs: $0.atMs + pending.epochMs - epochMs) }
        }
        if !joining {
            // A replay starts the timeline again: what the last run still holds goes.
            synth.clearVoices()
            tactile.clear()
        }
        guard !isMuted else { return }
        if isRunning, !engineBox.isEngineRunning {
            // Hardware route switch stopped the graph (e.g. Bluetooth / HDMI); rebuild, and its start submits the plan.
            stop()
        }
        var keystrokes = 0
        var items: [SplashCuePlan.Item] = waiting
        var lastAtMs: Double = 0
        for entry in cues.sorted(by: { $0.atMs < $1.atMs }) {
            let kind: SplashCuePlan.Kind
            switch entry.cue {
            case .angelicWake: kind = .wake
            case .splashKeystroke:
                kind = .keystroke(keystrokes)
                keystrokes += 1
            case .splashReturn: kind = .returnKey
            case .textBreak: kind = .textBreak
            case .logoSwoosh: kind = .swoosh
            default: continue
            }
            items.append(SplashCuePlan.Item(kind: kind, atMs: entry.atMs))
            lastAtMs = max(lastAtMs, entry.atMs)
        }
        guard !items.isEmpty else { return }
        if !joining {
            cursorBlinkCounter = 0
            splashKeystrokeCounter = keystrokes
        }
        splashPlanBox.plan.withLock { $0 = SplashCuePlan(items: items, epochMs: epochMs) }
        if !isRunning, !isStarting {
            start()
        } else if isRunning {
            let vol: Float = isMuted ? 0 : 0.85
            let box = engineBox
            audioQueue.async { box.setVolume(vol) }
        }
        splashPlanBox.submit(synth: synth, tactile: tactile, engine: engineBox)

        // The wet bus goes back to bypass once the last chord of the timeline has rung out.
        wetIdleTask?.cancel()
        let remainingMs = max(0, epochMs + lastAtMs - Date().timeIntervalSince1970 * 1000)
        let gen = startGeneration
        wetIdleTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: Int(remainingMs) + 5400)
            guard let self, !Task.isCancelled, self.startGeneration == gen, self.synth.isIdle else { return }
            let box = self.engineBox
            // Read here, not on the audio queue: a chord that starts in between moves the count and keeps its bus.
            let wetGen = box.wetGeneration
            self.audioQueue.async {
                box.deactivateWetBusIfMatching(wetGen)
            }
        }
    }

    /// Exact `v88` (`snapshot/splash-real-handoff-v88`) ethereal rising Cmaj9 glass chord
    /// bloom: warm crystalline entrance with zero sawtooth swell or air-swoosh riser.
    nonisolated static let angelicWakeVoices: [VoiceSpec] = [
        VoiceSpec(freq: 261.63, amp: 0.11, attack: 0.09, decay: 2.6, delay: 0.00, overtone: 0.18, pan: -0.25), // C4
        VoiceSpec(freq: 392.00, amp: 0.10, attack: 0.11, decay: 2.5, delay: 0.06, overtone: 0.22, pan: 0.20),  // G4
        VoiceSpec(freq: 493.88, amp: 0.08, attack: 0.12, decay: 2.4, delay: 0.13, overtone: 0.25, pan: -0.15), // B4
        VoiceSpec(freq: 587.33, amp: 0.07, attack: 0.10, decay: 2.2, delay: 0.21, overtone: 0.30, pan: 0.30),  // D5
        VoiceSpec(freq: 659.25, amp: 0.07, attack: 0.08, decay: 2.6, delay: 0.30, overtone: 0.20, pan: 0.0),   // E5
    ]

    /// Frame-locked cinema foley keystroke `index` of the intro: real bundled mechanical keys pitched gently
    /// warmer (`0.87..0.93` for deeper thock) sweeping left-to-right, with its subtle warm mid-room halo.
    nonisolated static func splashKeystroke(_ index: Int) -> (rate: Double, gain: Double, pan: Double, halo: VoiceSpec) {
        let rates: [Double] = [0.89, 0.915, 0.885, 0.925, 0.865, 0.91, 0.92, 0.88, 0.912, 0.895, 0.922, 0.89]
        let gains: [Double] = [0.36, 0.34, 0.33, 0.37, 0.30, 0.38, 0.34, 0.35, 0.33, 0.36, 0.34, 0.38]
        let haloFreqs: [Double] = [261.63, 293.66, 329.63, 392.00] // C4, D4, E4, G4 (in key with v88 Cmaj9 entrance)
        let pan = -0.16 + Double(index % 12) * 0.028
        let halo = VoiceSpec(freq: haloFreqs[index % haloFreqs.count], amp: 0.008, attack: 0.006, decay: 0.16, delay: 0, overtone: 0.05, pan: pan)
        return (rates[index % rates.count], gains[index % gains.count], pan, halo)
    }

    public func stop() {
        splashPlanBox.plan.withLock { $0 = nil }
        pendingPlayCues.removeAll()
        startGeneration &+= 1
        let stopGen = startGeneration
        engineBox.invalidate(nextGeneration: stopGen)
        ringOutTask?.cancel()
        ringOutTask = nil
        wetIdleTask?.cancel()
        wetIdleTask = nil
        synth.clearVoices()
        tactile.clear()
        isStarting = false
        isRunning = false
        didFinishAudioBoot = false
        notifySplashReadyIfNeeded()
        let box = engineBox
        audioQueue.async {
            box.stopAndClear(upToGeneration: stopGen)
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
            let startVolume: Float = self.isMuted ? 0 : 0.85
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
        notifySplashReadyIfNeeded()
        let vol: Float = muted ? 0 : 0.85
        let box = engineBox
        audioQueue.async {
            box.setVolume(vol)
        }
    }

    private func triggerWet(_ specs: [VoiceSpec]) {
        let wetGen = engineBox.activateWetBus()
        synth.trigger(specs)
        wetIdleTask?.cancel()
        let maxTail = specs.reduce(0.0) { max($0, $1.delay + $1.attack + $1.decay) }
        let holdMs = Int(ceil((maxTail + 2.4) * 1000))
        let gen = startGeneration
        wetIdleTask = Task { [weak self] in
            await OnboardingClock.pause(milliseconds: max(1500, holdMs))
            guard let self, !Task.isCancelled, self.startGeneration == gen, self.synth.isIdle else { return }
            let box = self.engineBox
            self.audioQueue.async {
                box.deactivateWetBusIfMatching(wetGen)
            }
        }
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    public func play(_ cue: Cue) {
        guard !isMuted else { return }
        if isRunning, !engineBox.isEngineRunning {
            // Hardware route switch stopped the graph (e.g. Bluetooth / HDMI); rebuild and replay cue.
            stop()
            queuePendingCueIfWorthKeeping(cue)
            start()
            return
        }
        if !isRunning {
            queuePendingCueIfWorthKeeping(cue)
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
            triggerWet(Self.angelicWakeVoices)

        case .cursorBlink:
            // Intentionally silent on cursor blink so the felt wake breathes cleanly into typing.
            cursorBlinkCounter &+= 1

        case .splashKeystroke:
            let idx = splashKeystrokeCounter
            splashKeystrokeCounter &+= 1
            let key = Self.splashKeystroke(idx)
            let r = key.rate
            let g = key.gain
            let pan = key.pan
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
            triggerWet([key.halo])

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
            triggerWet([
                VoiceSpec(freq: 1318.51, amp: 0.032, attack: 0.004, decay: 0.09, delay: 0, overtone: 0.12, pan: 0.0), // E6
            ])

        case .arrival:
            // Ethereal rising Cmaj9 glass chord bloom (exact base).
            triggerWet([
                VoiceSpec(freq: 261.63, amp: 0.11, attack: 0.09, decay: 2.6, delay: 0.00, overtone: 0.18, pan: -0.25), // C4
                VoiceSpec(freq: 392.00, amp: 0.10, attack: 0.11, decay: 2.5, delay: 0.06, overtone: 0.22, pan: 0.20),  // G4
                VoiceSpec(freq: 493.88, amp: 0.08, attack: 0.12, decay: 2.4, delay: 0.13, overtone: 0.25, pan: -0.15), // B4
                VoiceSpec(freq: 587.33, amp: 0.07, attack: 0.10, decay: 2.2, delay: 0.21, overtone: 0.30, pan: 0.30),  // D5
                VoiceSpec(freq: 659.25, amp: 0.07, attack: 0.08, decay: 2.6, delay: 0.30, overtone: 0.20, pan: 0.0),   // E5
            ])

        case .typingSplash:
            break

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
            triggerWet([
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
            triggerWet([
                VoiceSpec(freq: 392.00, amp: 0.085, attack: 0.015, decay: 0.65, delay: 0.00, overtone: 0.22, pan: -0.18), // G4
                VoiceSpec(freq: 587.33, amp: 0.090, attack: 0.018, decay: 0.85, delay: 0.055, overtone: 0.28, pan: 0.14), // D5
                VoiceSpec(freq: 659.25, amp: 0.065, attack: 0.025, decay: 1.05, delay: 0.11, overtone: 0.18, pan: 0.24),  // E5
            ])

        case .stepBack:
            // Soft descending warm interval (exact base).
            triggerWet([
                VoiceSpec(freq: 587.33, amp: 0.075, attack: 0.014, decay: 0.50, delay: 0.00, overtone: 0.18, pan: 0.15),  // D5
                VoiceSpec(freq: 440.00, amp: 0.080, attack: 0.018, decay: 0.70, delay: 0.06, overtone: 0.16, pan: -0.15), // A4
            ])

        case .tourBeat1:
            triggerWet([
                VoiceSpec(freq: 261.63, amp: 0.068, attack: 0.008, decay: 0.72, delay: 0.000, overtone: 0.14, pan: -0.18), VoiceSpec(freq: 329.63, amp: 0.074, attack: 0.007, decay: 0.65, delay: 0.000, overtone: 0.22, pan: -0.12), // C4+E4 warm upbeat attack
                VoiceSpec(freq: 392.00, amp: 0.084, attack: 0.007, decay: 0.78, delay: 0.042, overtone: 0.26, pan: 0.04), VoiceSpec(freq: 523.25, amp: 0.092, attack: 0.008, decay: 0.96, delay: 0.084, overtone: 0.30, pan: 0.16), // G4 -> C5 lively lift
                VoiceSpec(freq: 587.33, amp: 0.060, attack: 0.011, decay: 1.15, delay: 0.126, overtone: 0.22, pan: 0.24), VoiceSpec(freq: 659.25, amp: 0.058, attack: 0.013, decay: 1.25, delay: 0.132, overtone: 0.20, pan: 0.28), // D5+E5 sunny bloom
            ])

        case .tourBeat2:
            triggerWet([
                VoiceSpec(freq: 587.33, amp: 0.085, attack: 0.010, decay: 0.90, delay: 0.00, overtone: 0.28, pan: -0.20), // D5
                VoiceSpec(freq: 739.99, amp: 0.070, attack: 0.012, decay: 1.00, delay: 0.07, overtone: 0.24, pan: 0.10),  // F#5 (Lydian sparkle)
                VoiceSpec(freq: 880.00, amp: 0.068, attack: 0.015, decay: 1.15, delay: 0.14, overtone: 0.22, pan: 0.25),  // A5
            ])

        case .tourBeat3:
            triggerWet([
                VoiceSpec(freq: 659.25, amp: 0.082, attack: 0.010, decay: 0.95, delay: 0.00, overtone: 0.26, pan: -0.22), // E5
                VoiceSpec(freq: 783.99, amp: 0.075, attack: 0.012, decay: 1.05, delay: 0.07, overtone: 0.26, pan: 0.08),  // G5
                VoiceSpec(freq: 987.77, amp: 0.068, attack: 0.015, decay: 1.25, delay: 0.14, overtone: 0.22, pan: 0.26),  // B5
            ])

        case .tourBeat4:
            triggerWet([
                VoiceSpec(freq: 783.99, amp: 0.085, attack: 0.010, decay: 1.00, delay: 0.00, overtone: 0.28, pan: -0.20), // G5
                VoiceSpec(freq: 987.77, amp: 0.075, attack: 0.012, decay: 1.15, delay: 0.07, overtone: 0.24, pan: 0.10),  // B5
                VoiceSpec(freq: 1174.66, amp: 0.065, attack: 0.015, decay: 1.35, delay: 0.14, overtone: 0.20, pan: 0.28), // D6
            ])

        case .notification:
            // Signature cmux angelic completion bell (exact base).
            triggerWet([
                VoiceSpec(freq: 783.99, amp: 0.10, attack: 0.006, decay: 1.10, delay: 0.00, overtone: 0.34, pan: -0.14),  // G5
                VoiceSpec(freq: 1174.66, amp: 0.095, attack: 0.006, decay: 1.50, delay: 0.095, overtone: 0.30, pan: 0.18), // D6
                VoiceSpec(freq: 1567.98, amp: 0.045, attack: 0.010, decay: 1.70, delay: 0.16, overtone: 0.18, pan: 0.0),   // G6
            ])

        case .interact:
            // Warm tactile glass droplet (exact base).
            triggerWet([
                VoiceSpec(freq: 880.00, amp: 0.075, attack: 0.005, decay: 0.38, delay: 0.00, overtone: 0.26, pan: -0.08), // A5
                VoiceSpec(freq: 1318.51, amp: 0.045, attack: 0.007, decay: 0.50, delay: 0.03, overtone: 0.18, pan: 0.10), // E6
            ])

        case .granted:
            // Radiant ascending major-9 triumph bloom (exact base).
            triggerWet([
                VoiceSpec(freq: 523.25, amp: 0.090, attack: 0.012, decay: 1.30, delay: 0.00, overtone: 0.26, pan: -0.25), // C5
                VoiceSpec(freq: 659.25, amp: 0.085, attack: 0.012, decay: 1.40, delay: 0.065, overtone: 0.26, pan: -0.08), // E5
                VoiceSpec(freq: 783.99, amp: 0.085, attack: 0.012, decay: 1.50, delay: 0.13, overtone: 0.28, pan: 0.10),  // G5
                VoiceSpec(freq: 987.77, amp: 0.075, attack: 0.015, decay: 1.65, delay: 0.195, overtone: 0.24, pan: 0.24), // B5
                VoiceSpec(freq: 1174.66, amp: 0.065, attack: 0.020, decay: 1.90, delay: 0.26, overtone: 0.20, pan: 0.0),  // D6
            ])

        case .nudge:
            // Soft muted double-tap glass knock when a gated step is still required (exact base).
            triggerWet([
                VoiceSpec(freq: 329.63, amp: 0.085, attack: 0.004, decay: 0.14, delay: 0.00, overtone: 0.10, pan: -0.08),
                VoiceSpec(freq: 293.66, amp: 0.075, attack: 0.004, decay: 0.18, delay: 0.075, overtone: 0.08, pan: 0.08),
            ])

        case .cardShimmer:
            guard now - lastShimmerTime > 0.24 else { return }
            lastShimmerTime = now
            let pool: [Double] = [987.77, 1174.66, 1318.51, 1567.98, 1975.53] // B5, D6, E6, G6, B6
            let index = Int((now * 13.7).truncatingRemainder(dividingBy: Double(pool.count)))
            let freq = pool[max(0, min(pool.count - 1, index))]
            triggerWet([
                VoiceSpec(freq: freq, amp: 0.028, attack: 0.018, decay: 0.55, delay: 0, overtone: 0.22, pan: Double.random(in: -0.35...0.35)),
            ])

        case .finale:
            // Majestic Apple-like resolving Cmaj9 chord bloom (exact base).
            triggerWet([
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

/// Fast rational soft-clipper closely matching `tanh(x)` without per-sample libm calls.
@inline(__always)
private nonisolated func fastSoftClip(_ x: Double) -> Double {
    if x >= 3.0 { return 1.0 }
    if x <= -3.0 { return -1.0 }
    let x2 = x * x
    return x * (27.0 + x2) / (27.0 + 9.0 * x2)
}

nonisolated struct MonoSample: Sendable {
    let samples: [Float]
    let rateScale: Double
}

nonisolated struct StereoSample: Sendable {
    let left: [Float]
    let right: [Float]
    let rateScale: Double
}

/// Immutable decoded WAV sample bank swapped atomically into `TactileCore` once background I/O completes.
nonisolated struct LoadedSFXBank: Sendable {
    let keystrokes: [MonoSample]
    let returnKey: MonoSample?
    let mouseClick: MonoSample?
    let textBreak: StereoSample?
}

nonisolated struct VoiceSpec: Sendable {
    let freq: Double
    let amp: Double
    let attack: Double
    let decay: Double
    let delay: Double
    let overtone: Double
    let pan: Double

    func delayed(by seconds: Double) -> VoiceSpec {
        VoiceSpec(freq: freq, amp: amp, attack: attack, decay: decay, delay: delay + seconds, overtone: overtone, pan: pan)
    }
}

/// Lock-protected real-time polyphonic chime renderer using loop-inverted complex-rotation oscillators
/// and multiplicative envelopes (zero `sin`, `cos`, `exp`, or array bounds checks in the 48 kHz loop).
nonisolated final class SynthCore: Sendable {
    private static let sampleRate: Double = 48_000.0
    private static let overtoneDecayMul: Double = exp(-4.2 / 48_000.0)

    private struct ActiveVoice {
        var delaySamples: Int = 0
        var attackSamples: Int = 480
        var attackCursor: Int = 0
        var attSin: Double = 0
        var attCos: Double = 1
        var attDS: Double = 0
        var attDC: Double = 1
        var decayEnv: Double = 1
        var decayMul: Double = 0.9999
        var otEnv: Double = 1
        var s1: Double = 0
        var c1: Double = 1
        var ds1: Double = 0
        var dc1: Double = 1
        var s3: Double = 0
        var c3: Double = 1
        var ds3: Double = 0
        var dc3: Double = 1
        var ot2Scale: Double = 0.2
        var ot3Scale: Double = 0.07
        var panLGain: Double = 0.07
        var panRGain: Double = 0.07
        var active: Bool = false
    }

    private struct State {
        var voices: [ActiveVoice] = Array(repeating: ActiveVoice(), count: 32)
        var nextVoiceIndex = 0
        var startupRamp: Double = 0
    }

    private let state = Mutex(State())

    var isIdle: Bool {
        state.withLock { s in
            for i in 0..<s.voices.count where s.voices[i].active { return false }
            return true
        }
    }

    func resetStartupRamp() {
        state.withLock { $0.startupRamp = 0 }
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let core = self
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            core.render(frameCount: Int(frameCount), sampleRate: SynthCore.sampleRate, bufferList: audioBufferList)
            return noErr
        }
    }

    func clearVoices() {
        state.withLock { s in
            for i in s.voices.indices {
                s.voices[i].active = false
            }
        }
    }

    func trigger(_ specs: [VoiceSpec]) {
        let sr = Self.sampleRate
        let twoPiOverSR = (2.0 * Double.pi) / sr
        state.withLock { s in
            for spec in specs {
                let idx = s.nextVoiceIndex
                s.nextVoiceIndex = (s.nextVoiceIndex + 1) % s.voices.count
                let angle = (spec.pan + 1.0) * 0.25 * Double.pi
                let attSec = max(0.002, spec.attack)
                let attSamples = max(1, Int(round(attSec * sr)))
                let attStep = Double.pi / Double(attSamples)
                let w1 = spec.freq * twoPiOverSR
                let w3 = (spec.freq * 2.998) * twoPiOverSR
                s.voices[idx] = ActiveVoice(
                    delaySamples: max(0, Int(round(spec.delay * sr))),
                    attackSamples: attSamples,
                    attackCursor: 0,
                    attSin: 0,
                    attCos: 1,
                    attDS: sin(attStep),
                    attDC: cos(attStep),
                    decayEnv: 1.0,
                    decayMul: exp(-(4.8 / max(0.03, spec.decay)) / sr),
                    otEnv: 1.0,
                    s1: 0,
                    c1: 1,
                    ds1: sin(w1),
                    dc1: cos(w1),
                    s3: 0,
                    c3: 1,
                    ds3: sin(w3),
                    dc3: cos(w3),
                    ot2Scale: spec.overtone,
                    ot3Scale: spec.overtone * 0.35,
                    panLGain: spec.amp * cos(angle),
                    panRGain: spec.amp * sin(angle),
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
            let byteCount = safeFrames * MemoryLayout<Float>.stride
            memset(left, 0, byteCount)
            memset(right, 0, byteCount)

            var anyActive = false
            for i in 0..<s.voices.count where s.voices[i].active {
                anyActive = true
                break
            }
            let rampStep = 1.0 / (sampleRate * 0.025)
            if !anyActive {
                if s.startupRamp < 1.0 {
                    s.startupRamp = min(1.0, s.startupRamp + Double(safeFrames) * rampStep)
                }
                return
            }

            let otMul = Self.overtoneDecayMul
            for i in 0..<s.voices.count where s.voices[i].active {
                var v = s.voices[i]
                if v.delaySamples >= safeFrames {
                    v.delaySamples -= safeFrames
                    s.voices[i] = v
                    continue
                }
                let startFrame = v.delaySamples
                v.delaySamples = 0

                var s1 = v.s1; var c1 = v.c1
                let ds1 = v.ds1; let dc1 = v.dc1
                var s3 = v.s3; var c3 = v.c3
                let ds3 = v.ds3; let dc3 = v.dc3
                var attSin = v.attSin; var attCos = v.attCos
                let attDS = v.attDS; let attDC = v.attDC
                var attCursor = v.attackCursor
                let attSamples = v.attackSamples
                var decayEnv = v.decayEnv
                let decayMul = v.decayMul
                var otEnv = v.otEnv
                let ot2Scale = v.ot2Scale
                let ot3Scale = v.ot3Scale
                let panL = v.panLGain
                let panR = v.panRGain
                var alive = true

                for frame in startFrame..<safeFrames {
                    let env: Double
                    if attCursor < attSamples {
                        env = 0.5 - 0.5 * attCos
                        let nextAS = attSin * attDC + attCos * attDS
                        attCos = attCos * attDC - attSin * attDS
                        attSin = nextAS
                        attCursor &+= 1
                    } else {
                        env = decayEnv
                        decayEnv *= decayMul
                        if decayEnv < 0.0002 {
                            alive = false
                            break
                        }
                    }

                    let nextS1 = s1 * dc1 + c1 * ds1
                    c1 = c1 * dc1 - s1 * ds1
                    s1 = nextS1

                    let nextS3 = s3 * dc3 + c3 * ds3
                    c3 = c3 * dc3 - s3 * ds3
                    s3 = nextS3

                    let s2 = 2.0 * s1 * c1
                    let sig = (s1 + (ot2Scale * s2 + ot3Scale * s3) * otEnv) * env
                    otEnv *= otMul

                    left[frame] += Float(sig * panL)
                    right[frame] += Float(sig * panR)
                }

                // Renormalize oscillators once per buffer so amplitude stays exact across long tails.
                let inv1 = 1.0 / max(1e-9, hypot(s1, c1))
                v.s1 = s1 * inv1; v.c1 = c1 * inv1
                let inv3 = 1.0 / max(1e-9, hypot(s3, c3))
                v.s3 = s3 * inv3; v.c3 = c3 * inv3
                v.attSin = attSin; v.attCos = attCos
                v.attackCursor = attCursor
                v.decayEnv = decayEnv
                v.otEnv = otEnv
                v.active = alive
                s.voices[i] = v
            }

            var ramp = s.startupRamp
            if ramp < 1.0 {
                for frame in 0..<safeFrames {
                    ramp = min(1.0, ramp + rampStep)
                    left[frame] = Float(fastSoftClip(Double(left[frame])) * ramp)
                    right[frame] = Float(fastSoftClip(Double(right[frame])) * ramp)
                }
                s.startupRamp = ramp
            } else {
                for frame in 0..<safeFrames {
                    left[frame] = Float(fastSoftClip(Double(left[frame])))
                    right[frame] = Float(fastSoftClip(Double(right[frame])))
                }
            }
        }
        if rendered == nil {
            memset(left, 0, safeFrames * MemoryLayout<Float>.stride)
            memset(right, 0, safeFrames * MemoryLayout<Float>.stride)
        }
    }
}

/// Dry, zero-reverb real-time DSP renderer for intimate tactile SFX: MacBook keystrokes, Return key,
/// mouse clicks, domino cascade, and stereo Cinema Whip swoosh.
nonisolated final class TactileCore: Sendable {
    private static let sampleRate: Double = 48_000.0
    private static let pitchDropMul: Double = exp(-165.0 / 48_000.0)
    private static let clickEnvMul: Double = exp(-1.0 / (0.0038 * 48_000.0))

    private struct ThockVoice {
        var active: Bool = false
        var delaySamples: Int = 0
        var ageSamples: Int = 0
        var bodyEnv: Double = 1.0
        var bodyMul: Double = 0.999
        var pitchDrop: Double = 1.0
        var clickEnv: Double = 1.0
        var startFreq: Double = 240
        var endFreq: Double = 110
        var phase: Double = 0
        var bodyAmp: Double = 0.1
        var clickAmp: Double = 0.035
        var clickFilterF: Double = 0.25
        var lp: Double = 0
        var bp: Double = 0
        var panL: Double = 0.707
        var panR: Double = 0.707
    }

    private struct SampleVoice {
        enum Kind { case keystroke, returnKey, mouseClick }
        var active: Bool = false
        var kind: Kind = .keystroke
        /// Samples until the voice starts (a cue submitted ahead of its time).
        var delaySamples: Int = 0
        /// A delayed keystroke softens the keystrokes that already sound when it starts, as a direct trigger does at once.
        var ducksOnStart: Bool = false
        var sampleIndex: Int = 0
        var position: Double = 0
        var rate: Double = 1.0
        var gainL: Double = 0.3
        var gainR: Double = 0.3
    }

    private struct CleanSwoosh {
        var active: Bool = false
        var delaySamples: Int = 0
        var age: Double = 0
        var span: Double = 0.46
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
        var textBreakActive = false
        var textBreakDelaySamples = 0
        var textBreakPos: Double = 0
        var textBreakGain: Double = 0.54
        var swoosh = CleanSwoosh()
        var rng: UInt64 = 0xD1B5_4A32_D192_ED03
        var startupRamp: Double = 0
    }

    private let state = Mutex(State())

    func resetStartupRamp() {
        state.withLock { $0.startupRamp = 0 }
    }

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let core = self
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            core.render(frameCount: Int(frameCount), sampleRate: TactileCore.sampleRate, bufferList: audioBufferList)
            return noErr
        }
    }

    func setBundledSamples(_ newBank: LoadedSFXBank) {
        state.withLock { $0.bank = newBank }
    }

    func triggerTextBreakSample(gain: Double, delay: Double = 0) -> Bool {
        state.withLock { s in
            guard let textBreak = s.bank?.textBreak, !textBreak.left.isEmpty else { return false }
            s.textBreakActive = true
            s.textBreakDelaySamples = max(0, Int(round(delay * Self.sampleRate)))
            s.textBreakPos = 0
            s.textBreakGain = gain
            return true
        }
    }

    func triggerKeystrokeSample(index: Int, rate: Double, gain: Double, pan: Double, delay: Double = 0) -> Bool {
        state.withLock { s in
            guard let keys = s.bank?.keystrokes, !keys.isEmpty else { return false }
            let delaySamples = max(0, Int(round(delay * Self.sampleRate)))
            if delaySamples == 0 {
                for i in s.sampleVoices.indices where s.sampleVoices[i].active && s.sampleVoices[i].kind == .keystroke && s.sampleVoices[i].delaySamples == 0 {
                    s.sampleVoices[i].gainL *= 0.45
                    s.sampleVoices[i].gainR *= 0.45
                }
            }
            let voiceIdx = s.nextSampleVoiceIndex
            s.nextSampleVoiceIndex = (s.nextSampleVoiceIndex + 1) % s.sampleVoices.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            let sampleIdx = abs(index) % keys.count
            s.sampleVoices[voiceIdx] = SampleVoice(
                active: true,
                kind: .keystroke,
                delaySamples: delaySamples,
                ducksOnStart: delaySamples > 0,
                sampleIndex: sampleIdx,
                position: 0,
                rate: rate * keys[sampleIdx].rateScale,
                gainL: gain * cos(angle),
                gainR: gain * sin(angle)
            )
            return true
        }
    }

    func triggerReturnSample(gain: Double, pan: Double, delay: Double = 0) -> Bool {
        state.withLock { s in
            guard let ret = s.bank?.returnKey else { return false }
            let voiceIdx = s.nextSampleVoiceIndex
            s.nextSampleVoiceIndex = (s.nextSampleVoiceIndex + 1) % s.sampleVoices.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            s.sampleVoices[voiceIdx] = SampleVoice(
                active: true,
                kind: .returnKey,
                delaySamples: max(0, Int(round(delay * Self.sampleRate))),
                sampleIndex: 0,
                position: 0,
                rate: ret.rateScale,
                gainL: gain * cos(angle),
                gainR: gain * sin(angle)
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
                gainL: gain * cos(angle),
                gainR: gain * sin(angle)
            )
            return true
        }
    }

    var hasBundledSamples: Bool {
        state.withLock { $0.bank != nil }
    }

    func clear() {
        state.withLock { s in
            for i in s.thocks.indices { s.thocks[i].active = false }
            for i in s.sampleVoices.indices { s.sampleVoices[i].active = false }
            s.textBreakActive = false
            s.textBreakDelaySamples = 0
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
        let sr = Self.sampleRate
        state.withLock { s in
            let idx = s.nextThockIndex
            s.nextThockIndex = (s.nextThockIndex + 1) % s.thocks.count
            let angle = (pan + 1.0) * 0.25 * Double.pi
            let safeDecay = max(0.008, decay)
            s.thocks[idx] = ThockVoice(
                active: true,
                delaySamples: max(0, Int(round(delay * sr))),
                ageSamples: 0,
                bodyEnv: 1.0,
                bodyMul: exp(-1.0 / (safeDecay * sr)),
                pitchDrop: 1.0,
                clickEnv: 1.0,
                startFreq: startFreq,
                endFreq: endFreq,
                phase: 0,
                bodyAmp: bodyAmp,
                clickAmp: clickAmp,
                clickFilterF: min(0.42, 2.0 * sin(Double.pi * clickCutoff / sr)),
                lp: 0,
                bp: 0,
                panL: cos(angle),
                panR: sin(angle)
            )
        }
    }

    func triggerCleanSwoosh(span: Double, amp: Double, delay: Double = 0) {
        state.withLock { s in
            s.swoosh = CleanSwoosh(
                active: true,
                delaySamples: max(0, Int(round(delay * Self.sampleRate))),
                age: 0,
                span: max(0.14, span),
                amp: amp
            )
        }
    }

    @inline(__always)
    private static func nextWhiteNoise(_ rng: inout UInt64) -> Double {
        var x = rng
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        rng = x
        return (Double(x & 0xFFFF_FFFF) / Double(UInt32.max)) * 2.0 - 1.0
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
            let byteCount = safeFrames * MemoryLayout<Float>.stride
            memset(left, 0, byteCount)
            memset(right, 0, byteCount)

            var hasSamples = false
            for i in 0..<s.sampleVoices.count where s.sampleVoices[i].active { hasSamples = true; break }
            var hasThocks = false
            for i in 0..<s.thocks.count where s.thocks[i].active { hasThocks = true; break }
            let anyActive = s.textBreakActive || s.swoosh.active || hasSamples || hasThocks
            let dt = 1.0 / sampleRate
            let rampStep = dt / 0.025
            if !anyActive {
                if s.startupRamp < 1.0 {
                    s.startupRamp = min(1.0, s.startupRamp + Double(safeFrames) * rampStep)
                }
                return
            }

            if s.textBreakActive, s.textBreakDelaySamples >= safeFrames {
                s.textBreakDelaySamples -= safeFrames
            } else if s.textBreakActive, let textBreak = s.bank?.textBreak {
                let startFrame = s.textBreakDelaySamples
                s.textBreakDelaySamples = 0
                var pos = s.textBreakPos
                let rate = textBreak.rateScale
                let gain = Float(s.textBreakGain)
                let limit = min(textBreak.left.count, textBreak.right.count) - 1
                var alive = true
                textBreak.left.withUnsafeBufferPointer { lBuf in
                    textBreak.right.withUnsafeBufferPointer { rBuf in
                        for frame in startFrame..<safeFrames {
                            let idx = Int(pos)
                            if idx >= limit {
                                alive = false
                                break
                            }
                            let frac = Float(pos - Double(idx))
                            let oneMinus = 1.0 - frac
                            left[frame] += (lBuf[idx] * oneMinus + lBuf[idx + 1] * frac) * gain
                            right[frame] += (rBuf[idx] * oneMinus + rBuf[idx + 1] * frac) * gain
                            pos += rate
                        }
                    }
                }
                s.textBreakPos = pos
                s.textBreakActive = alive
            } else if s.textBreakActive {
                s.textBreakActive = false
            }

            if hasSamples, let bank = s.bank {
                for i in 0..<s.sampleVoices.count where s.sampleVoices[i].active {
                    var v = s.sampleVoices[i]
                    if v.delaySamples >= safeFrames {
                        s.sampleVoices[i].delaySamples = v.delaySamples - safeFrames
                        continue
                    }
                    let startFrame = v.delaySamples
                    v.delaySamples = 0
                    if v.ducksOnStart {
                        v.ducksOnStart = false
                        for j in 0..<s.sampleVoices.count where j != i && s.sampleVoices[j].active && s.sampleVoices[j].kind == .keystroke && s.sampleVoices[j].delaySamples == 0 {
                            s.sampleVoices[j].gainL *= 0.45
                            s.sampleVoices[j].gainR *= 0.45
                        }
                    }
                    let monoSamples: [Float]?
                    switch v.kind {
                    case .returnKey: monoSamples = bank.returnKey?.samples
                    case .mouseClick: monoSamples = bank.mouseClick?.samples
                    case .keystroke: monoSamples = v.sampleIndex < bank.keystrokes.count ? bank.keystrokes[v.sampleIndex].samples : nil
                    }
                    guard let samples = monoSamples, samples.count > 1 else {
                        s.sampleVoices[i].active = false
                        continue
                    }
                    let limit = samples.count - 1
                    var pos = v.position
                    let rate = v.rate
                    let gL = Float(v.gainL)
                    let gR = Float(v.gainR)
                    var alive = true
                    samples.withUnsafeBufferPointer { buf in
                        for frame in startFrame..<safeFrames {
                            let idx = Int(pos)
                            if idx >= limit {
                                alive = false
                                break
                            }
                            let frac = Float(pos - Double(idx))
                            let val = buf[idx] * (1.0 - frac) + buf[idx + 1] * frac
                            left[frame] += val * gL
                            right[frame] += val * gR
                            pos += rate
                        }
                    }
                    v.position = pos
                    v.active = alive
                    s.sampleVoices[i] = v
                }
            }

            let twoPi = 2.0 * Double.pi
            if hasThocks {
                var rng = s.rng
                let pitchMul = Self.pitchDropMul
                let clickMul = Self.clickEnvMul
                let attackInv = 1.0 / (0.0007 * sampleRate)
                for i in 0..<s.thocks.count where s.thocks[i].active {
                    var v = s.thocks[i]
                    if v.delaySamples >= safeFrames {
                        v.delaySamples -= safeFrames
                        s.thocks[i] = v
                        continue
                    }
                    let startFrame = v.delaySamples
                    v.delaySamples = 0
                    let freqDelta = v.startFreq - v.endFreq
                    var alive = true
                    for frame in startFrame..<safeFrames {
                        if v.bodyEnv < 0.0005 {
                            alive = false
                            break
                        }
                        let freq = v.endFreq + freqDelta * v.pitchDrop
                        v.phase += twoPi * freq * dt
                        if v.phase > twoPi { v.phase -= twoPi }
                        let attack = min(1.0, Double(v.ageSamples) * attackInv)
                        let body = sin(v.phase) * v.bodyAmp * v.bodyEnv * attack
                        var click = 0.0
                        if v.clickEnv > 0.001 && v.clickAmp > 0 {
                            let white = Self.nextWhiteNoise(&rng)
                            let hp = white - v.lp - 0.65 * v.bp
                            v.bp += v.clickFilterF * hp
                            v.lp += v.clickFilterF * v.bp
                            click = v.bp * v.clickAmp * v.clickEnv * attack
                        }
                        let sample = body + click
                        left[frame] += Float(sample * v.panL)
                        right[frame] += Float(sample * v.panR)
                        v.ageSamples &+= 1
                        v.bodyEnv *= v.bodyMul
                        v.pitchDrop *= pitchMul
                        v.clickEnv *= clickMul
                    }
                    v.active = alive
                    s.thocks[i] = v
                }
                s.rng = rng
            }

            if s.swoosh.active, s.swoosh.delaySamples >= safeFrames {
                s.swoosh.delaySamples -= safeFrames
            } else if s.swoosh.active {
                var sw = s.swoosh
                let swooshStart = sw.delaySamples
                sw.delaySamples = 0
                var rng = s.rng
                let span = sw.span
                let apex = span * (0.27 / 0.46)
                let subStart = span * (0.14 / 0.46)
                var fL = 0.05; var fR = 0.05
                var gainL = 0.0; var gainR = 0.0
                var subPhaseStep = 0.0; var subGain = 0.0
                for frame in swooshStart..<safeFrames {
                    let age = sw.age
                    sw.age = age + dt
                    if age >= span {
                        sw.active = false
                        break
                    }
                    // Update sweep envelope/cutoff at 3 kHz control rate (every 16 samples = 0.33ms).
                    if ((frame - swooshStart) & 15) == 0 {
                        let u = age / span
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
                        fL = min(0.38, 2.0 * sin(Double.pi * (fc * 0.97) / sampleRate))
                        fR = min(0.38, 2.0 * sin(Double.pi * (fc * 1.03) / sampleRate))
                        let pan = -0.55 + 1.10 * u
                        let angle = (pan + 1.0) * 0.25 * Double.pi
                        let airAmp = sw.amp * env * 1.15
                        gainL = airAmp * cos(angle)
                        gainR = airAmp * sin(angle)

                        if age >= subStart {
                            let su = min(1.0, (age - subStart) / max(0.02, span - subStart))
                            let subFreq = 115.0 * pow(44.0 / 115.0, su)
                            subPhaseStep = twoPi * subFreq * dt
                            let subEnv: Double
                            if age < apex {
                                let a = (age - subStart) / max(0.01, apex - subStart)
                                subEnv = 0.001 * pow(1.0 / 0.001, a)
                            } else {
                                let r = min(1.0, (age - apex) / max(0.02, span - apex))
                                subEnv = pow(0.001, r)
                            }
                            subGain = 0.24 * subEnv
                        } else {
                            subGain = 0.0
                        }
                    }

                    let nL = Self.nextWhiteNoise(&rng)
                    let nR = Self.nextWhiteNoise(&rng)
                    let hpL = nL - sw.lpL - 0.54 * sw.bpL
                    sw.bpL += fL * hpL
                    sw.lpL += fL * sw.bpL
                    let hpR = nR - sw.lpR - 0.54 * sw.bpR
                    sw.bpR += fR * hpR
                    sw.lpR += fR * sw.bpR

                    var outL = sw.bpL * gainL
                    var outR = sw.bpR * gainR
                    if subGain > 0 {
                        sw.subPhase += subPhaseStep
                        if sw.subPhase > twoPi { sw.subPhase -= twoPi }
                        let subOut = sin(sw.subPhase) * subGain
                        outL += subOut
                        outR += subOut
                    }
                    left[frame] += Float(outL)
                    right[frame] += Float(outR)
                }
                s.swoosh = sw
                s.rng = rng
            }

            var ramp = s.startupRamp
            if ramp < 1.0 {
                for frame in 0..<safeFrames {
                    ramp = min(1.0, ramp + rampStep)
                    left[frame] = Float(fastSoftClip(Double(left[frame])) * ramp)
                    right[frame] = Float(fastSoftClip(Double(right[frame])) * ramp)
                }
                s.startupRamp = ramp
            } else {
                for frame in 0..<safeFrames {
                    left[frame] = Float(fastSoftClip(Double(left[frame])))
                    right[frame] = Float(fastSoftClip(Double(right[frame])))
                }
            }
        }
        if rendered == nil {
            memset(left, 0, safeFrames * MemoryLayout<Float>.stride)
            memset(right, 0, safeFrames * MemoryLayout<Float>.stride)
        }
    }
}
