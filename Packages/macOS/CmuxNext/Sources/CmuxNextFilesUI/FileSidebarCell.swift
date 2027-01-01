import AppKit
import CmuxNextDesign
import CmuxNextFiles

/// A sidebar row's view: symbol and name, a bold title for headers, and an
/// Eject button for ejectable volumes.
final class FileSidebarCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("FileSidebarCell")
    private let symbol = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let ejectButton = NSButton()
    private static let ejectImage = NSImage(systemSymbolName: "eject", accessibilityDescription: FilesStrings.eject)
    private static let symbolCacheLimit = 32
    private var currentSymbolName: String?
    private var cachedSymbols: [String: NSImage] = [:]
    private var symbolOrder: [String] = []
    private var symbolOrderHead = 0
    private var onEject: (() -> Void)?
    var resolveSymbol: @MainActor (String) -> NSImage? = { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        label.lineBreakMode = .byTruncatingMiddle
        ejectButton.image = Self.ejectImage
        ejectButton.isBordered = false
        ejectButton.setAccessibilityLabel(FilesStrings.eject)
        ejectButton.target = self
        ejectButton.action = #selector(eject)
        let stack = NSStackView(views: [symbol, label, ejectButton])
        stack.spacing = Metrics.space2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbol.widthAnchor.constraint(equalToConstant: 16),
        ])
        imageView = symbol
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `row`; `eject` runs when its Eject button is clicked.
    func show(_ row: FileSidebarRow, eject: @escaping (SidebarVolume) -> Void) {
        ejectButton.isHidden = true
        onEject = nil
        switch row {
        case .header(let title):
            symbol.isHidden = true
            if label.stringValue != title { label.stringValue = title }
            let headerFont = Typography.system(size: TypeScale.caption, weight: .semibold)
            if label.font != headerFont { label.font = headerFont }
            label.textColor = .secondaryLabelColor
        case .favorite(_, let name, let symbolName):
            show(name, symbolName: symbolName)
        case .volume(let volume, let symbolName):
            show(volume.name, symbolName: symbolName)
            if volume.isEjectable {
                ejectButton.isHidden = false
                onEject = { eject(volume) }
            }
        }
    }

    private func cachedSymbol(_ name: String) -> NSImage? {
        if let cached = cachedSymbols[name] { return cached }
        guard let image = resolveSymbol(name) else { return nil }
        while cachedSymbols.count >= Self.symbolCacheLimit, symbolOrderHead < symbolOrder.count {
            cachedSymbols.removeValue(forKey: symbolOrder[symbolOrderHead])
            symbolOrderHead += 1
        }
        if symbolOrderHead >= Self.symbolCacheLimit {
            symbolOrder.removeFirst(symbolOrderHead)
            symbolOrderHead = 0
        }
        cachedSymbols[name] = image
        symbolOrder.append(name)
        return image
    }

    private func show(_ name: String, symbolName: String) {
        symbol.isHidden = false
        if currentSymbolName != symbolName {
            currentSymbolName = symbolName
            let nextImage = cachedSymbol(symbolName)
            symbol.image = nextImage
            if nextImage == nil { currentSymbolName = nil }
        }
        symbol.contentTintColor = .secondaryLabelColor
        if label.stringValue != name { label.stringValue = name }
        let bodyFont = Typography.system(size: TypeScale.body)
        if label.font != bodyFont { label.font = bodyFont }
        label.textColor = .labelColor
    }

    @objc private func eject() { onEject?() }
}
