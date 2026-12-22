#if os(iOS)
import CmuxMobileModel
import Foundation
import Observation

/// Chief's voice mode: listens, writes down what it hears and does it. It never speaks; what it heard and
/// did shows on ``VoiceControlBar``.
///
/// - New speech interrupts: words said while a command runs (or while a choice is up) stop what is left of
///   it, and the new command takes over.
/// - It listens only while it is on screen: in the background, behind the app lock or during a phone call
///   the microphone is off, and it comes back by itself.
/// - After ``quiet`` with nothing said it turns itself off.
/// - Being offline, or a model or microphone that did not start, is tried again by itself.
@MainActor
@Observable
public final class VoiceControl {
    public static let shared = VoiceControl()

    public enum Phase: Hashable, Sendable {
        case off
        case preparing(Double?)
        case listening
        case hearing(String)
        case acting(String)
        case done(String)
        /// Something voice never does ("delete"): nothing ran.
        case refused(String)
        /// Not understood; what was heard.
        case unsure(String)
        case unavailable(String)
        case choosing([VoiceRequest])
        case paused
        case failed(VoiceFailure)
    }

    public private(set) var phase: Phase = .off
    /// The last finished sentence, under what it did.
    public private(set) var heard = ""
    public var showsHelp = false
    /// What each scripted sentence ended in, for UI tests (`ScriptedVoiceListener`); empty with a microphone.
    @ObservationIgnored private(set) var record: [String] = []
    public var isOn: Bool { phase != .off }

    /// Opens iOS Settings for the microphone (set by the shell).
    @ObservationIgnored public var openMicrophoneSettings: (@MainActor () -> Void)?
    /// Ends a Chief call or an agent's voice mode before this takes the microphone (set by the shell).
    @ObservationIgnored public var endOtherAudio: (@MainActor () -> Void)?

    @ObservationIgnored private var navigator: (any VoiceNavigating)?
    @ObservationIgnored private var makeListener: (@MainActor () -> any VoiceListening)?
    @ObservationIgnored private let understanding: VoiceUnderstanding
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var listener: (any VoiceListening)?
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var silence: Task<Void, Never>?
    @ObservationIgnored private var retrying: Task<Void, Never>?
    @ObservationIgnored private var retried = 0
    @ObservationIgnored private var choices: [VoiceRequest] = []
    /// Why the microphone is off for now (in the background, the app lock).
    @ObservationIgnored private var holds: Set<Hold> = []

    public enum Hold: Hashable, Sendable { case background, locked }

    /// How long a result stays on the bar.
    static let resultShown: Duration = .seconds(3)
    /// How long it listens with nothing said.
    nonisolated static let quiet: Duration = .seconds(300)
    /// How often it tries again by itself after a failure: about five minutes of waits.
    nonisolated static let retries = 14
    /// How many commands one breath may hold.
    static let stepsPerBreath = 6

    init(understanding: VoiceUnderstanding = VoiceUnderstanding(),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.understanding = understanding
        self.sleep = sleep
    }

    /// The app to drive and how to listen; nil (signed out, or the feature is off) ends voice.
    public func install(_ navigator: (any VoiceNavigating)?, listener: (@MainActor () -> any VoiceListening)?) {
        if navigator == nil { stop() }
        self.navigator = navigator
        makeListener = listener
    }

    /// Whether voice can start here: signed in with the feature on.
    public var isInstalled: Bool { navigator != nil }

    public func toggle() { isOn ? stop() : start() }

    public func start() {
        guard navigator != nil, !isOn else { return }
        endOtherAudio?()
        heard = ""
        retried = 0
        phase = .preparing(nil)
        listen()
    }

    public func stop() {
        running?.cancel()
        // Started again, voice does not wait for what it was doing before.
        running = nil
        settling?.cancel()
        silence?.cancel()
        silenceMicrophone()
        choices = []
        showsHelp = false
        phase = .off
    }

    /// Tries again after `failure`, waiting longer each time. The reason stays on the bar until listening works. A
    /// denied microphone is the person's to allow, in iOS Settings.
    private func retry(after failure: VoiceFailure) {
        guard failure != .microphoneDenied, retried < Self.retries else { return }
        let wait = min(30, pow(2, Double(retried))) * Double.random(in: 0.8...1.2)
        retried += 1
        retrying = Task { [weak self, sleep] in
            try? await sleep(.seconds(wait))
            guard !Task.isCancelled, let self, self.phase == .failed(failure) else { return }
            self.listen()
        }
    }

    /// Turns the microphone off while `hold` lasts, and on again after the last one.
    public func set(_ hold: Hold, _ on: Bool) {
        if on { holds.insert(hold) } else { holds.remove(hold) }
        guard isOn else { return }
        if !holds.isEmpty {
            running?.cancel()
            settling?.cancel()
            // Whatever is showing: a phone call's pause leaves the listener waiting to turn the microphone on again.
            silenceMicrophone()
            if case .failed = phase { return }
            choices = []
            phase = .paused
        } else if phase == .paused {
            phase = .preparing(nil)
            listen()
        } else if case .failed(let failure) = phase, failure != .microphoneDenied {
            retried = 0
            listen()
        }
    }

    /// A tap on one of the choices.
    public func choose(_ request: VoiceRequest) {
        guard case .choosing(let offered) = phase, offered.contains(request) else { return }
        choices = []
        run { control in await control.perform(request) }
    }

    // MARK: Hearing

    private func listen() {
        guard holds.isEmpty, let makeListener else {
            if !holds.isEmpty { phase = .paused }
            return
        }
        silenceMicrophone()
        let listener = makeListener()
        self.listener = listener
        let stream = listener.start()
        listening = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self else { return }
                self.hear(event)
            }
        }
    }

    private func silenceMicrophone() {
        silence?.cancel()
        retrying?.cancel()
        listening?.cancel()
        listening = nil
        listener?.stop()
        listener = nil
    }

    private func hear(_ event: VoiceHeard) {
        guard holds.isEmpty else { return }
        switch event {
        case .preparing(let fraction):
            // Trying again keeps the reason up until there is something new to show.
            if case .failed = phase, fraction == nil { return }
            phase = .preparing(fraction)
        case .ready:
            retried = 0
            switch phase {
            case .preparing, .paused, .failed: phase = .listening
            default: break
            }
            // Counted from here: the permission question and the model's download take the time they take.
            waitForSpeech()
        case .partial(let words):
            let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return }
            // New speech takes over from what was running or being shown.
            running?.cancel()
            settling?.cancel()
            waitForSpeech()
            phase = .hearing(words)
        case .final(let sentence): said(sentence)
        case .interrupted:
            running?.cancel()
            settling?.cancel()
            silence?.cancel()
            choices = []
            phase = .paused
        case .failed(let failure):
            running?.cancel()
            settling?.cancel()
            silence?.cancel()
            silenceMicrophone()
            choices = []
            phase = .failed(failure)
            retry(after: failure)
        }
    }

    /// A finished sentence: what it asks for runs now.
    func said(_ sentence: String) {
        guard isOn, holds.isEmpty, phase != .paused else { return }
        waitForSpeech()
        let sentence = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        run { control in await control.obey(sentence) }
    }

    private func run(_ work: @escaping @MainActor (VoiceControl) async -> Void) {
        let before = running
        before?.cancel()
        settling?.cancel()
        running = Task { [weak self] in
            // The command this one takes over from has let go of the app first.
            await before?.value
            guard let self, !Task.isCancelled else { return }
            await work(self)
        }
    }

    // MARK: Doing

    private func obey(_ sentence: String) async {
        var rest = sentence
        for _ in 0..<Self.stepsPerBreath {
            guard !Task.isCancelled else { return }
            let offers = currentOffers()
            let meaning = await Self.meaning(of: rest, offers, understanding)
            guard !Task.isCancelled else { return }
            switch meaning {
            case .empty:
                // Noise: back to what was up, a choice included.
                phase = choices.isEmpty ? .listening : .choosing(choices)
                return
            case .unknown:
                heard = rest
                settle(.unsure(rest))
                return
            case .refused(let word):
                heard = rest
                choices = []
                showsHelp = false
                settle(.refused(word))
                return
            case .choose(let requests):
                heard = rest
                offer(requests)
                return
            case .run(let request, let next):
                heard = rest
                guard await perform(request), let next else { return }
                rest = next
            }
        }
    }

    /// Off the main actor: a large account has thousands of names to compare.
    @concurrent private nonisolated static func meaning(of sentence: String, _ offers: VoiceOffers,
                                                        _ understanding: VoiceUnderstanding) async -> VoiceMeaning {
        understanding.meaning(of: sentence, offers: offers)
    }

    /// The screen's offers with voice's own commands, and the choices while some are up.
    private func currentOffers() -> VoiceOffers {
        var offers = navigator?.offers() ?? VoiceOffers(commands: [])
        offers.commands.formUnion([.showHelp, .cancel, .end])
        if !choices.isEmpty {
            offers.commands.insert(.pick)
            offers.named[.choice] = choices.enumerated().map { index, request in
                VoiceNamed(id: String(index), name: request.target?.name ?? "", aliases: [request.target?.detail].compactMap(\.self) + (request.target?.aliases ?? []))
            }
        }
        return offers
    }

    /// Does `request` and shows what it did; whether a further command in the same breath may follow.
    @discardableResult private func perform(_ request: VoiceRequest) async -> Bool {
        switch request.command {
        case .end:
            stop()
            return false
        case .cancel:
            choices = []
            showsHelp = false
            settle(.done(VoiceControlText.cancelled))
            return false
        case .showHelp:
            choices = []
            showsHelp = true
            settle(.done(VoiceControlText.help))
            return false
        case .pick:
            let index = request.target.flatMap { Int($0.id) } ?? request.number.map { $0 - 1 }
            guard let index, choices.indices.contains(index) else {
                phase = .choosing(choices)
                return false
            }
            let picked = choices[index]
            choices = []
            return await perform(picked)
        default: break
        }
        choices = []
        showsHelp = false
        guard let navigator else { return false }
        phase = .acting(request.target?.name ?? "")
        let result = await navigator.perform(request)
        guard !Task.isCancelled else { return false }
        switch result {
        case .done(let what):
            settle(.done(what))
            return true
        case .unavailable(let why):
            settle(.unavailable(why))
            return false
        case .choose(let requests):
            offer(requests)
            return false
        }
    }

    /// Adds a scripted sentence's end to ``record``.
    private func note(_ end: String) {
        #if DEBUG
        if ScriptedVoiceListener.requested() != nil { record.append(end) }
        #endif
    }

    private func offer(_ requests: [VoiceRequest]) {
        note("choose:" + requests.compactMap { $0.target?.name }.joined(separator: ","))
        settling?.cancel()
        choices = Array(requests.prefix(6))
        phase = choices.isEmpty ? .listening : .choosing(choices)
    }

    /// Shows a result for a moment, then listens again.
    private func settle(_ result: Phase) {
        switch result {
        case .done(let what): note("done:" + what)
        case .refused(let word): note("refused:" + word)
        case .unsure(let words): note("unsure:" + words)
        case .unavailable(let why): note("unavailable:" + why)
        default: break
        }
        phase = result
        settling?.cancel()
        settling = Task { [weak self, sleep] in
            try? await sleep(Self.resultShown)
            guard !Task.isCancelled, let self, self.phase == result else { return }
            self.phase = .listening
        }
    }

    /// Starts the ``quiet`` time over.
    private func waitForSpeech() {
        silence?.cancel()
        silence = Task { [weak self, sleep] in
            try? await sleep(Self.quiet)
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
}
#endif
