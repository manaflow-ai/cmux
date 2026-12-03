public import Foundation

/// A runtime switch between competing implementations of one thing, so several lanes can ship into
/// one combined DEV build and the person picks which one runs (plans/cmux-next/debug-settings.md,
/// "Variants"). Each switch has a dotted name, two or more named variants and a default.
///
/// The value is a choice tunable under `variants.<name>`: Debug Settings > Variants lists every
/// switch, `cmux debug variants` lists, sets and resets them, and both write this build's
/// debug-tunables.json. DEV and NIGHTLY only: in Release and RC the tunable store never activates,
/// so `current` is always the default and no file is read.
///
/// A call site reads ``current`` where it decides, so a change applies at its next read; a read in an
/// Observation-tracked scope (a view, `ObservationStream`) is told of the change. A switch read once
/// while the app starts declares `readCadence: .launch` and reads ``settledCurrent``; Debug Settings
/// and the CLI then say a change needs a relaunch.
///
/// ```swift
/// // VariantSwitch+Registry.swift
/// public static let splitInset = VariantSwitch("motion.splitInset", default: "a",
///     ("a", "6 pt inset (lane split-inset)"), ("b", "Flush (lane split-flush)"),
///     help: "The gap around a new split pane while it animates in.")
/// // ...and `.splitInset,` in `all`.
///
/// // The call site:
/// let inset: CGFloat = VariantSwitch.splitInset.current == "b" ? 0 : 6
/// ```
public nonisolated struct VariantSwitch: Sendable, Identifiable {
    /// The tunable key prefix: `variants.motion.splitInset` is switch `motion.splitInset`.
    public static let keyPrefix = "variants."

    /// Dotted name, `motion.splitInset`: what the CLI takes and Debug Settings shows.
    public let name: String
    /// Every variant, in the order Debug Settings offers them: its value and a one-line title (what
    /// it does, and whose lane it came from).
    public let variants: [TunableChoiceOption]
    /// The variant without an override, and the only one Release and RC run.
    public let defaultVariant: String
    /// What the switch decides, for Debug Settings and `cmux debug variants`.
    public let help: String
    /// ``TunableReadCadence/launch`` when the call site reads it once while the app starts.
    public let readCadence: TunableReadCadence

    public init(_ name: String, default defaultVariant: String, _ variants: (value: String, title: String)...,
                help: String, readCadence: TunableReadCadence = .live) {
        self.init(name: name, defaultVariant: defaultVariant,
                  variants: variants.map { TunableChoiceOption(value: $0.value, title: $0.title) },
                  help: help, readCadence: readCadence)
    }

    public init(name: String, defaultVariant: String, variants: [TunableChoiceOption], help: String,
                readCadence: TunableReadCadence = .live) {
        self.name = name
        self.defaultVariant = defaultVariant
        self.variants = variants
        self.help = help
        self.readCadence = readCadence
    }

    public var id: String { name }
    /// The tunable key: `variants.<name>`.
    public var key: String { Self.keyPrefix + name }

    /// The Debug Settings row: a choice in the Variants section.
    public var descriptor: TunableDescriptor {
        TunableDescriptor(key: key, section: .variants, label: name, help: help, kind: .choice(variants),
                          defaultSource: .fixed(.choice(defaultVariant)), readCadence: readCadence)
    }

    /// The variant in force: the override, else the default. Registers an Observation dependency on
    /// this switch only.
    public var current: String { current(in: .shared) }

    public func current(in store: TunableStore) -> String {
        store.override(key)?.choice ?? defaultVariant
    }

    /// ``current`` for a switch read once while the app starts (`readCadence: .launch`): it does not
    /// race the store's load of the override file (``TunableStore/settledOverride(_:)``).
    public var settledCurrent: String { settledCurrent(in: .shared) }

    public func settledCurrent(in store: TunableStore) -> String {
        store.settledOverride(key)?.choice ?? defaultVariant
    }
}

nonisolated extension VariantSwitch {
    /// What is wrong with `switches` as a registry, one sentence each; empty when nothing is. A name
    /// is dotted lower camel case parts (`motion.splitInset`) and unique; a switch has at least two
    /// variants, unique, non-empty values, and its default is one of them.
    public static func problems(in switches: [VariantSwitch]) -> [String] {
        var problems: [String] = []
        var seen: Set<String> = []
        for item in switches {
            if !seen.insert(item.name).inserted { problems.append("\(item.name) is declared twice") }
            if !isName(item.name) { problems.append("\(item.name) is not a dotted lowerCamel name such as motion.splitInset") }
            let values = item.variants.map(\.value)
            if values.count < 2 { problems.append("\(item.name) has fewer than two variants") }
            if Set(values).count != values.count { problems.append("\(item.name) lists a variant twice") }
            if values.contains(where: { $0.isEmpty || $0.contains(where: \.isWhitespace) }) {
                problems.append("\(item.name) has an empty variant or one with a space")
            }
            if !values.contains(item.defaultVariant) {
                problems.append("\(item.name)'s default \(item.defaultVariant) is not one of its variants")
            }
        }
        return problems
    }

    private static func isName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { part in
            guard let first = part.first, first.isASCII, first.isLowercase else { return false }
            return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
    }
}

nonisolated extension TunableSection {
    /// Debug Settings > Variants: every ``VariantSwitch``, first in the sidebar.
    public static let variants = TunableSection(id: "variants", title: "Variants", symbol: "arrow.triangle.branch", order: -1)
}
