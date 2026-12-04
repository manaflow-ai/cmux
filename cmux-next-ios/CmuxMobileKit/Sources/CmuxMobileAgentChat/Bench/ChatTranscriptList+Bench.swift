// The current engine's view for the chat engines bench (ChatBenchProbe).
#if os(iOS)
import UIKit

extension ChatTranscriptList: ChatBenchProbe {
    var benchScrollView: UIScrollView? { collectionView }

    func benchVisibleRows(in window: UIWindow) -> [ChatBenchRow] {
        guard let source = collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, String> else { return [] }
        var rows: [ChatBenchRow] = []
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let id = source.itemIdentifier(for: indexPath), let cell = collectionView.cellForItem(at: indexPath) else { continue }
            rows.append(ChatBenchRow(id: id, frame: ChatBenchRows.drawnFrame(cell, in: window)))
        }
        return rows.sorted { $0.frame.minY < $1.frame.minY }
    }
}
#endif
