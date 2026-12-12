#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import Photos
import UIKit

/// The Photos sheet's grid at its keyboard detent, as Messages' picker draws
/// it there: three columns of recent library photos and videos with hairline
/// gutters (a video marked with its length); selected items lighten and show
/// a blue count badge.
@MainActor
final class ConversationPhotoGridView: UIView, UICollectionViewDataSource, UICollectionViewDelegate, PHPhotoLibraryChangeObserver {
    /// The selection changed: picked asset identifiers in selection order.
    var onSelection: (([String]) -> Void)?
    private var assets: PHFetchResult<PHAsset>?
    private var selection: [String] = []
    private let imageManager = PHCachingImageManager()
    private lazy var grid: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .clear
        view.dataSource = self
        view.delegate = self
        view.register(Cell.self, forCellWithReuseIdentifier: "p")
        view.alwaysBounceVertical = true
        view.accessibilityIdentifier = "conversation.photoGrid"
        return view
    }()
    private let message = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(grid)
        message.textAlignment = .center
        message.numberOfLines = 0
        message.textColor = .secondaryLabel
        message.font = .systemFont(ofSize: 15)
        addSubview(message)
        load()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        grid.frame = bounds
        // The columns (and the message) stay inside each side's safe area
        // (an iPhone Duo's vertical system bar is on one side only; 0 on an
        // iPhone in portrait); the card's background still spans the sheet.
        let safe = ConversationSideInsets(left: safeAreaInsets.left, right: safeAreaInsets.right)
        message.frame = bounds.inset(by: UIEdgeInsets(top: 0, left: 32 + safe.left, bottom: 0, right: 32 + safe.right))
        if let layout = grid.collectionViewLayout as? UICollectionViewFlowLayout {
            // Messages: three square columns with a 5 px (1.67 pt at 3x) gutter
            // and no slack, so the outer columns run to the card's edges.
            let scale = window?.screen.scale ?? traitCollection.displayScale
            let gutter = round(1.67 * scale) / scale
            let side = (bounds.width - safe.left - safe.right - 2 * gutter) / 3 - 0.001
            layout.minimumInteritemSpacing = gutter
            layout.minimumLineSpacing = gutter
            let sectionInset = UIEdgeInsets(top: 0, left: safe.left, bottom: 0, right: safe.right)
            if layout.sectionInset != sectionInset { layout.sectionInset = sectionInset }
            layout.itemSize = CGSize(width: side, height: side)
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func load() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard status == .authorized || status == .limited else {
                    self.message.text = String(localized: "conversation.photos.denied", defaultValue: "Allow access to Photos in Settings to attach photos.", bundle: .module)
                    return
                }
                self.fetch()
                // A photo or video saved while the drawer is up (or added to a limited selection)
                // joins the grid, as in Messages.
                if !self.observesLibrary {
                    self.observesLibrary = true
                    PHPhotoLibrary.shared().register(self)
                }
            }
        }
    }

    private var observesLibrary = false

    private func fetch() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        assets = PHAsset.fetchAssets(with: options)
        grid.reloadData()
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        assets?.count ?? 0
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "p", for: indexPath) as! Cell
        guard let asset = assets?.object(at: indexPath.item) else { return cell }
        cell.assetID = asset.localIdentifier
        let scale = window?.screen.scale ?? 3
        let side = (collectionView.collectionViewLayout as? UICollectionViewFlowLayout)?.itemSize.width ?? 120
        imageManager.requestImage(for: asset, targetSize: CGSize(width: side * scale, height: side * scale), contentMode: .aspectFill, options: nil) { image, _ in
            guard cell.assetID == asset.localIdentifier else { return }
            cell.imageView.image = image
        }
        cell.setBadge(selection.firstIndex(of: asset.localIdentifier).map { $0 + 1 })
        cell.setVideo(clock: asset.mediaType == .video ? ConversationVideoInfo.clock(ms: Int((asset.duration * 1000).rounded())) : nil)
        cell.accessibilityIdentifier = "conversation.photo.\(indexPath.item)"
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let asset = assets?.object(at: indexPath.item) else { return }
        if let index = selection.firstIndex(of: asset.localIdentifier) {
            selection.remove(at: index)
        } else if selection.count < PhotoDrawerGeometry.selectionLimit(iOS27: ConversationComposerView.isIOS27) {
            selection.append(asset.localIdentifier)
        }
        UISelectionFeedbackGenerator().selectionChanged()
        refreshBadges()
        onSelection?(selection)
    }

    var selectedAssetIDs: [String] { selection }

    /// Takes a selection made elsewhere (the full picker, a removed card
    /// preview), renumbering the badges as Messages does.
    func setSelection(_ ids: [String]) {
        selection = ids
        refreshBadges()
    }

    private func refreshBadges() {
        for case let cell as Cell in grid.visibleCells {
            // Messages shows and hides the badge and the lightening at once.
            cell.setBadge(cell.assetID.flatMap { selection.firstIndex(of: $0) }.map { $0 + 1 })
        }
    }

    /// After a send: badges drop in place. Reloading the grid blanked every
    /// thumbnail for a frame while images re-requested.
    func clearSelection() {
        selection = []
        for case let cell as Cell in grid.visibleCells { cell.setBadge(nil, animated: true) }
    }

    /// The library changed (called off the main thread): the grid fetches again. Changes are rare
    /// while the drawer is up (a screenshot, a saved video, a wider limited selection).
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self, self.assets != nil else { return }
            self.fetch()
            self.refreshBadges()
        }
    }

    private final class Cell: UICollectionViewCell {
        let imageView = UIImageView()
        private let badge = UILabel()
        /// A video's length at the bottom leading corner, as the photo picker marks one.
        private let length = UILabel()
        var assetID: String?

        override init(frame: CGRect) {
            super.init(frame: frame)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            contentView.addSubview(imageView)
            badge.backgroundColor = UIColor(red: 0, green: 136 / 255, blue: 1, alpha: 1)
            badge.textColor = .white
            badge.font = .systemFont(ofSize: 13, weight: .semibold)
            badge.textAlignment = .center
            badge.layer.cornerRadius = 11
            badge.layer.borderWidth = 1
            badge.layer.borderColor = UIColor.white.cgColor
            badge.clipsToBounds = true
            contentView.addSubview(badge)
            length.font = .systemFont(ofSize: 12, weight: .semibold)
            length.textColor = .white
            length.layer.shadowColor = UIColor.black.cgColor
            length.layer.shadowOpacity = 0.6
            length.layer.shadowRadius = 2
            length.layer.shadowOffset = .zero
            length.isHidden = true
            contentView.addSubview(length)
            isAccessibilityElement = true
            accessibilityTraits = .button
        }

        /// Marks the cell as a video of length `clock` (nil: a photo).
        func setVideo(clock: String?) {
            length.text = clock
            length.isHidden = clock == nil
            accessibilityLabel = clock.map(ConversationVideoStrings.video(clock:))
            setNeedsLayout()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func prepareForReuse() {
            super.prepareForReuse()
            imageView.image = nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            imageView.frame = contentView.bounds
            // Messages: a 22 pt badge centered 15 pt in from the bottom-right corner.
            let b = contentView.bounds
            badge.frame = CGRect(x: b.width - 15 - 11, y: b.height - 15 - 11, width: 22, height: 22)
            let size = length.sizeThatFits(b.size)
            length.frame = CGRect(x: 6, y: b.height - 5 - size.height, width: min(size.width, b.width - 12), height: size.height)
        }

        func setBadge(_ number: Int?, animated: Bool = false) {
            badge.text = number.map(String.init)
            let show = number != nil
            guard animated, badge.isHidden == show else {
                badge.isHidden = !show
                imageView.alpha = show ? 0.75 : 1
                return
            }
            badge.isHidden = false
            badge.transform = show ? CGAffineTransform(scaleX: 0.3, y: 0.3) : .identity
            UIView.animateUnlessReduceMotion(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.6, initialSpringVelocity: 0) {
                self.badge.transform = show ? .identity : CGAffineTransform(scaleX: 0.3, y: 0.3)
                self.imageView.alpha = show ? 0.75 : 1
            } completion: { _ in
                self.badge.isHidden = !show
                self.badge.transform = .identity
            }
        }
    }
}
#endif
