#if os(iOS)
import Foundation
import Observation

/// What the age range a person's Apple Account shares says about the one line cmux draws: 18, the minimum age
/// in its Terms of Service. Never a birthday, and no narrower range is kept than this.
enum AgeSignal: Equatable, Sendable {
    case adult, minor
    /// Declined, not available, failed, or a range that spans 18. Never read as an adult.
    case unknown

    /// - Parameters: the bounds iOS gave. A region's law can replace the gate the app asked with (California: 13,
    ///   16, 18), so any bounds are read, not only 18.
    init(lowerBound: Int?, upperBound: Int?) {
        if let lowerBound, lowerBound >= AgeGate.minimumAge {
            self = .adult
        } else if let upperBound, upperBound <= AgeGate.minimumAge {
            self = .minor
        } else {
            self = .unknown
        }
    }
}

/// California's Digital Age Assurance Act and laws like it (cmux-next-ios/docs/AGE-RANGE.md): where one applies,
/// asks iOS for the person's age range and closes the app to a person it says is under 18.
///
/// The answer stays on this device. This file and `AgeRangeSystem` log nothing and import no telemetry, analytics or
/// crash reporting (`tests/test_ios_age_range_private.py`).
@MainActor
@Observable
final class AgeGate {
    /// The Terms of Service's minimum age, and the only age gate the app asks with.
    nonisolated static let minimumAge = 18
    /// How long an answer (a range or a refusal) stands before the app asks again.
    nonisolated static let askAgainAfter: TimeInterval = 90 * 24 * 60 * 60

    enum Answer: Equatable, Sendable {
        case shared(lowerBound: Int?, upperBound: Int?)
        case declined
    }

    /// iOS's two questions (`AgeRangeSystem.live`; tests and the developer switch pass their own).
    struct System {
        /// Whether an age law applies to this person. Asked first, always: the range is requested only on true.
        var isEligible: @MainActor () async throws -> Bool
        /// The range for one gate. Throws only when there was no answer, so the next launch asks again.
        var request: @MainActor (_ gate: Int) async throws -> Answer
    }

    /// The person is known to be under 18: the app shows only `UnderageView`, signed out.
    private(set) var isBlocked: Bool
    private(set) var isChecking = false
    /// Check Again ran and did not open the app.
    private(set) var stillBlocked = false

    @ObservationIgnored private var system: System
    @ObservationIgnored private var store: AgeGateStore
    @ObservationIgnored private let osVersion: String
    @ObservationIgnored private let now: () -> Date

    init(system: System, store: AgeGateStore,
         osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString, now: @escaping () -> Date = Date.init) {
        self.system = system
        self.store = store
        self.osVersion = osVersion
        self.now = now
        isBlocked = store.record?.blocked ?? false
    }

    /// The app is in front: asks when a law applies and no recent answer stands. A closed app asks only through
    /// ``checkAgain()``.
    func check() async {
        guard !isBlocked, !hasRecentAnswer else { return }
        await ask()
    }

    /// `UnderageView`'s Check Again.
    func checkAgain() async {
        stillBlocked = false
        await ask()
        stillBlocked = isBlocked
    }

    private func ask() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        // No answer (offline, no Apple Account, an iOS without the API): nothing is known and nothing is stored,
        // so the next time the app comes to the front asks again.
        guard (try? await system.isEligible()) == true,
              let answer = try? await system.request(Self.minimumAge) else { return }
        switch answer {
        case let .shared(lowerBound, upperBound):
            switch AgeSignal(lowerBound: lowerBound, upperBound: upperBound) {
            case .minor: isBlocked = true
            case .adult: isBlocked = false
            case .unknown: break
            }
        case .declined:
            // A refusal never opens an app a shared range closed.
            break
        }
        store.record = AgeGateStore.Record(askedAt: now(), osVersion: osVersion, blocked: isBlocked)
    }

    /// An iOS update can bring a law's support with it, so an answer from another version does not stand.
    private var hasRecentAnswer: Bool {
        guard let record = store.record, record.osVersion == osVersion else { return false }
        let age = now().timeIntervalSince(record.askedAt)
        return age >= 0 && age < Self.askAgainAfter
    }

    #if DEBUG
    /// The `age.signal` developer switch changed: starts over with the picked iOS answers.
    func restart(system: System, store: AgeGateStore) async {
        self.system = system
        self.store = store
        isBlocked = store.record?.blocked ?? false
        stillBlocked = false
        await check()
    }
    #endif
}

/// When the app last asked, and whether the answer closed it. The range itself is never written.
///
/// A file of its own, left out of backups: deleting the app deletes it, and a new device asks for itself (the law's
/// question is per download and device).
@MainActor
struct AgeGateStore {
    struct Record: Codable, Equatable {
        var askedAt: Date
        var osVersion: String
        var blocked: Bool
    }

    /// nil keeps the record in memory only.
    let url: URL?

    var record: Record? {
        didSet { save() }
    }

    init(url: URL?) {
        self.url = url
        record = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    static var standard: AgeGateStore {
        AgeGateStore(url: .applicationSupportDirectory.appending(path: "age-gate.json"))
    }

    private func save() {
        guard var url, let record, let data = try? JSONEncoder().encode(record) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
#endif
