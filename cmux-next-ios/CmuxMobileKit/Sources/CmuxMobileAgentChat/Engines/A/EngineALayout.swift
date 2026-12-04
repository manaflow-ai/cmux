#if os(iOS)
import UIKit

/// Engine A's compositional layout: one section per turn, one custom group per section whose item
/// frames come straight from ``EngineAGeometry`` (each row's gap and its precomputed height). Nothing
/// sizes itself: a cell never measures, so a row on its way into view never changes the frames of the
/// rows around it, and the content height is the geometry's sum at all times.
///
/// The section objects are kept per (section id, version), so an invalidation re-solves only the
/// sections whose frames changed; the others hand back the section built for them before.
@MainActor
enum EngineALayout {
    static func make(geometry: EngineAGeometry, columnWidth: @escaping @MainActor (CGFloat) -> CGFloat) -> EngineACompositionalLayout {
        let cache = SectionCache()
        let configuration = UICollectionViewCompositionalLayoutConfiguration()
        configuration.scrollDirection = .vertical
        configuration.interSectionSpacing = 0
        configuration.contentInsetsReference = .none
        let layout = EngineACompositionalLayout(sectionProvider: { [weak geometry] index, environment in
            MainActor.assumeIsolated {
                let width = environment.container.effectiveContentSize.width
                guard let geometry else { return SectionCache.empty(width: width) }
                // Heights set since the last pass are summed now (dirty sections only).
                geometry.resolve()
                guard index < geometry.sections.count else { return SectionCache.empty(width: width) }
                return cache.section(for: geometry.sections[index], containerWidth: width, columnWidth: columnWidth(width))
            }
        }, configuration: configuration)
        layout.cache = cache
        return layout
    }

    /// The built `NSCollectionLayoutSection` of each section version, at one container width.
    @MainActor
    final class SectionCache {
        private struct Key: Hashable {
            var id: String
            var version: Int
            var width: CGFloat
            var column: CGFloat
        }
        private var built: [String: (key: Key, section: NSCollectionLayoutSection)] = [:]
        private var uses = 0

        func section(for section: EngineAGeometry.Section, containerWidth: CGFloat, columnWidth: CGFloat) -> NSCollectionLayoutSection {
            let key = Key(id: section.id, version: section.version, width: containerWidth, column: columnWidth)
            if let hit = built[section.id], hit.key == key { return hit.section }
            // The item frames inside the section, from its top.
            var frames: [CGRect] = []
            frames.reserveCapacity(section.rows.count)
            var y: CGFloat = 0
            for row in section.rows {
                y += row.gap
                frames.append(CGRect(x: 0, y: y, width: columnWidth, height: max(row.height, 0)))
                y += row.height
            }
            let height = max(section.height, 0.5)
            let group = NSCollectionLayoutGroup.custom(layoutSize: NSCollectionLayoutSize(
                widthDimension: .absolute(columnWidth), heightDimension: .absolute(height))) { _ in
                frames.map { NSCollectionLayoutGroupCustomItem(frame: $0) }
            }
            let made = NSCollectionLayoutSection(group: group)
            // A capped column sits in the middle of a wider screen.
            let side = max(0, ((containerWidth - columnWidth) / 2).rounded())
            made.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: side, bottom: 0, trailing: side)
            built[section.id] = (key, made)
            uses += 1
            // Sections that left the transcript go now and then (a page spilled to disk).
            if uses > 400, built.count > 600 {
                uses = 0
                built = built.filter { $0.value.key.width == containerWidth }
            }
            return made
        }

        func removeAll() { built = [:] }

        /// A section with no rows (a transient index past the geometry's sections).
        static func empty(width: CGFloat) -> NSCollectionLayoutSection {
            let group = NSCollectionLayoutGroup.custom(layoutSize: NSCollectionLayoutSize(
                widthDimension: .absolute(max(width, 1)), heightDimension: .absolute(0.5))) { _ in [] }
            return NSCollectionLayoutSection(group: group)
        }
    }
}

/// The compositional layout, plus where rows start from on a disclosure's spring: a row pulled on
/// screen as a body closes comes from its old place (not faded in where it lands), and a row pushed
/// off screen as a body opens goes to its new place (not left fading where it was drawn).
@MainActor
final class EngineACompositionalLayout: UICollectionViewCompositionalLayout {
    fileprivate(set) var cache: EngineALayout.SectionCache?
    /// Row tops (content y) before the spring, by row id; empty outside a spring.
    var springFrom: [String: CGFloat] = [:]
    /// The row id at an index path (the geometry's).
    var rowID: (IndexPath) -> String? = { _ in nil }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard !springFrom.isEmpty, let final = layoutAttributesForItem(at: itemIndexPath)?.copy() as? UICollectionViewLayoutAttributes else {
            return super.initialLayoutAttributesForAppearingItem(at: itemIndexPath)
        }
        if let id = rowID(itemIndexPath), let top = springFrom[id] { final.frame.origin.y = top }
        final.alpha = 1
        return final
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard !springFrom.isEmpty, let final = layoutAttributesForItem(at: itemIndexPath)?.copy() as? UICollectionViewLayoutAttributes else {
            return super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        }
        final.alpha = 1
        return final
    }
}
#endif
