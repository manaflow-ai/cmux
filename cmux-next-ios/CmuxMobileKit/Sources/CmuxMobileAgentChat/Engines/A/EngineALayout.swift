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
    static func make(geometry: EngineAGeometry, columnWidth: @escaping @MainActor (CGFloat) -> CGFloat) -> UICollectionViewCompositionalLayout {
        let cache = SectionCache()
        let configuration = UICollectionViewCompositionalLayoutConfiguration()
        configuration.scrollDirection = .vertical
        configuration.interSectionSpacing = 0
        configuration.contentInsetsReference = .none
        let layout = UICollectionViewCompositionalLayout(sectionProvider: { [weak geometry] index, environment in
            MainActor.assumeIsolated {
                guard let geometry, index < geometry.sections.count else { return nil }
                let section = geometry.sections[index]
                let width = environment.container.effectiveContentSize.width
                let column = columnWidth(width)
                return cache.section(for: section, containerWidth: width, columnWidth: column)
            }
        }, configuration: configuration)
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
    }
}
#endif
