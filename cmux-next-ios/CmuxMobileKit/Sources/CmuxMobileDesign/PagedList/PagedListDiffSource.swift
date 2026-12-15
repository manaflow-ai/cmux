import UIKit

/// The list's diffable data source, keyed by small integers that stand for its cell ids and
/// section keys.
///
/// UIKit keeps a snapshot's identifiers as Objective-C objects. A Swift enum (``PagedListCellID``,
/// ``PagedListSectionKey``) is boxed for that one by one, and the box hashes and compares through
/// Swift's generic witnesses. Every apply builds and diffs every row of the list that way: about
/// 6 ms an apply on the PagedList stress, up-medium-sections (20 applies a second, the main
/// thread's largest cost). An `Int` crosses as a tagged NSNumber, with no allocation and a native
/// hash. The tables here give each id an integer for as long as the list shows it.
@MainActor
final class PagedListDiffSource<ID: Hashable & Sendable> {
    typealias CellID = PagedListCellID<ID>

    let source: UICollectionViewDiffableDataSource<Int, Int>
    private var cells = PagedListInterned<CellID>()
    private var sections = PagedListInterned<PagedListSectionKey>()
    /// The sections of the last apply, in order.
    private(set) var sectionIdentifiers: [PagedListSectionKey] = []

    init(collectionView: UICollectionView,
         cell: @escaping (UICollectionView, IndexPath, CellID) -> UICollectionViewCell?) {
        let table = Box()
        source = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, indexPath, number in
            guard let id = table.owner?.cells.key(number) else { return nil }
            return cell(view, indexPath, id)
        }
        table.owner = self
    }

    private final class Box {
        weak var owner: PagedListDiffSource?
    }

    var supplementaryViewProvider: UICollectionViewDiffableDataSource<Int, Int>.SupplementaryViewProvider? {
        get { source.supplementaryViewProvider }
        set { source.supplementaryViewProvider = newValue }
    }

    func indexPath(for id: CellID) -> IndexPath? {
        cells.number(id).flatMap { source.indexPath(for: $0) }
    }

    func itemIdentifier(for indexPath: IndexPath) -> CellID? {
        source.itemIdentifier(for: indexPath).flatMap { cells.key($0) }
    }

    func sectionIdentifier(for index: Int) -> PagedListSectionKey? {
        sectionIdentifiers.indices.contains(index) ? sectionIdentifiers[index] : nil
    }

    /// Shows `keys` (each section's rows, in order), with the `reconfigure` rows drawn again.
    func apply(_ keys: [(key: PagedListSectionKey, ids: [CellID])], reconfigure: [CellID]) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        var shown = 0
        for (key, ids) in keys {
            let section = sections.intern(key)
            snapshot.appendSections([section])
            snapshot.appendItems(ids.map { cells.intern($0) }, toSection: section)
            shown += ids.count
        }
        if !reconfigure.isEmpty { snapshot.reconfigureItems(reconfigure.compactMap { cells.number($0) }) }
        // Before the apply: the layout reads the sections' keys inside it.
        sectionIdentifiers = keys.map(\.key)
        source.apply(snapshot, animatingDifferences: false)
        // Ids that left go once they outnumber those shown; their numbers are used again only
        // for ids not in this snapshot, so the data source never sees one number change meaning.
        if cells.count > 2 * max(64, shown) {
            cells.keep(Set(keys.lazy.flatMap(\.ids)))
        }
        if sections.count > 2 * max(16, keys.count) {
            sections.keep(Set(keys.lazy.map(\.key)))
        }
    }
}

/// Small integers for hashable keys: each key keeps its number until ``keep(_:)`` drops it.
struct PagedListInterned<Key: Hashable> {
    private var numbers: [Key: Int] = [:]
    private var keys: [Key?] = []
    private var free: [Int] = []

    var count: Int { numbers.count }

    func number(_ key: Key) -> Int? { numbers[key] }

    func key(_ number: Int) -> Key? { keys.indices.contains(number) ? keys[number] : nil }

    mutating func intern(_ key: Key) -> Int {
        if let number = numbers[key] { return number }
        let number: Int
        if let reused = free.popLast() {
            number = reused
            keys[number] = key
        } else {
            number = keys.count
            keys.append(key)
        }
        numbers[key] = number
        return number
    }

    /// Drops every key not in `live`.
    mutating func keep(_ live: Set<Key>) {
        for (key, number) in numbers where !live.contains(key) {
            numbers[key] = nil
            keys[number] = nil
            free.append(number)
        }
    }
}
