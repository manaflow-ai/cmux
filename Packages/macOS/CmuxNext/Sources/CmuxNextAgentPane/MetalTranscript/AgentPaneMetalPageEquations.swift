import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextCompat
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The equations the pages typeset (webviews metalRows, `{math}`), by their TeX, and the fonts they draw with: a row sent again,
/// a chat opened again and the same equation elsewhere have theirs at once.
nonisolated final class AgentPaneMetalPageEquations: Sendable {
    private struct State {
        var kept: [Equation: MacPageEquation] = [:]
        /// The equations, the one kept longest first.
        var order: [Equation] = []
        var layouts: [Equation: EquationLayout] = [:]
        var fonts: [String: (file: MacPageFont, face: MacPageFace)] = [:]
    }

    static let most = 4096
    // concurrency-allow: layouts by their TeX; no I/O under it.
    private let state = Mutex(State())

    init() {}

    func clear() { state.withLock { $0 = State() } }

    /// All that can be drawn.
    var layouts: [Equation: EquationLayout] { state.withLock { $0.layouts } }

    /// Whether the page answered for `equation`, if only that it cannot be typeset.
    func knows(_ equation: Equation) -> Bool { state.withLock { $0.kept[equation] != nil } }

    /// Keeps `answers`, and gives back the layouts among them.
    @discardableResult
    func take(_ answers: [MacPageEquation], fonts files: [MacPageFont]) -> [Equation: EquationLayout] {
        guard !answers.isEmpty || !files.isEmpty else { return [:] }
        let known = state.withLock { Set($0.fonts.keys) }
        let fonts = files.filter { !known.contains($0.name) }.compactMap { file in file.face.map { (file, $0) } }
        let faces = state.withLock { state in
            for (file, face) in fonts { state.fonts[file.name] = (file, face) }
            return state.fonts.mapValues { $0.face }
        }
        let layouts = Dictionary(answers.compactMap { answer in answer.layout(faces).map { (answer.equation, $0) } }) { $1 }
        state.withLock { state in
            for answer in answers where state.kept.updateValue(answer, forKey: answer.equation) == nil { state.order.append(answer.equation) }
            state.layouts.merge(layouts) { $1 }
            for old in state.order.prefix(max(0, state.order.count - Self.most)) { (state.kept[old], state.layouts[old]) = (nil, nil) }
            state.order.removeFirst(max(0, state.order.count - Self.most))
        }
        return layouts
    }

    /// The equations in blocks `near` whose source is drawn and which no page answered for, the nearest to `middle` first.
    @MainActor static func wanted(_ viewport: TranscriptViewport, _ near: ClosedRange<Int>, _ middle: Int) -> [Equation] {
        let known = AgentPaneTailCache.shared.metalRows.equations
        return viewport.document.equationsWaiting(in: near.sorted { abs($0 - middle) < abs($1 - middle) }).filter { !known.knows($0) }
    }

    /// The answers for the equations in `rows`, with their fonts, to keep with them.
    func kept(for rows: [AgentPaneMetalPageRow]) -> (math: [MacPageEquation], fonts: [MacPageFont]) {
        guard state.withLock({ !$0.kept.isEmpty }) else { return ([], []) }
        let used = rows.reduce(into: Set<Equation>()) { used, row in if let md = row.md { used.formUnion(md.rich.equations) } }
        guard !used.isEmpty else { return ([], []) }
        return state.withLock { state in
            let math = used.compactMap { state.kept[$0] }
            return (math, Set(math.flatMap { $0.families }).sorted().compactMap { state.fonts[$0]?.file })
        }
    }
}
#endif
