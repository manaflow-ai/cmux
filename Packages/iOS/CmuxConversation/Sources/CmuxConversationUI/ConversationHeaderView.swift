#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import UIKit

/// Messages header: glass back capsule (with unread count), a centered
/// avatar (or group cluster) above a glass name pill, and a trailing glass
/// circle action that becomes an X in select and reply modes.
final class ConversationHeaderView: UIView {
    enum TrailingMode {
        case action
        case close
        /// Select mode ("More…"): the same X, read as Cancel.
        case cancel
    }

    let backGlass = makeGlassView(cornerRadius: 22, interactive: true, clipsContent: false)
    let backButton = UIButton(type: .system)
    private let unreadLabel = UILabel()
    private let unreadPill = UIView()
    private var avatars: [ConversationAvatarView] = []
    /// The avatar or group cluster: the details zoom out of (and back into) it.
    let avatarContainer = UIView()
    /// Group chats seat their avatar cluster on a 60 pt glass disc.
    private let clusterDisc = makeGlassView(cornerRadius: 30, clipsContent: false)
    /// Measured on iOS 26 Messages: a 32.33 pt capsule 55 pt below the safe
    /// area top, bold 17 pt name inset 13 pt, then a heavy compact chevron
    /// 5.9 pt after the text and 10.9 pt from the trailing edge.
    static let namePillHeight: CGFloat = 97.0 / 3
    let namePillGlass = makeGlassView(cornerRadius: 97.0 / 6, interactive: true, clipsContent: false)
    let nameButton = UIButton(type: .system)
    private let nameLabel = UILabel()
    /// ChatKit's title chevron: `chevron.compact.forward` at the body size,
    /// heavy, small scale, in tertiary label color.
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.compact.forward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .heavy, scale: .small)))
    let trailingGlass = makeGlassView(cornerRadius: 22, interactive: true, clipsContent: false)
    let trailingButton = UIButton(type: .system)
    private let avatarTapButton = UIButton(type: .custom)
    let statusLabel = UILabel()
    /// iOS 27 sizes the soft top pocket from the elements inside its
    /// container: glass alone makes it the safe top + 120 pt (182 here),
    /// while a floating element (a label) ends it 60 pt below that element's
    /// top (at least the safe top + 60). Messages' pocket (its navigation
    /// bar's) ends 8 pt under the name capsule (157.33 at Large, 162.33 at
    /// AX3), so this empty label sits 52 pt above the capsule's bottom.
    private let pocketAnchor = UILabel()
    static let pocketBelowCapsule: CGFloat = 8
    /// Where the pocket ends under the avatar in iPhone Duo's leading header (``isLeading``).
    static let leadingPocketBelowAvatar: CGFloat = 48
    static let floatingElementPocketExtent: CGFloat = 60

    var onBack: (() -> Void)?
    var onInfo: (() -> Void)?
    var onTrailing: (() -> Void)?
    var trailingSymbol = "video"
    var presentation = ConversationHeaderPresentation() {
        didSet {
            if let label = presentation.avatarAccessibilityLabel { avatarTapButton.accessibilityLabel = label }
            if let hint = presentation.avatarAccessibilityHint { avatarTapButton.accessibilityHint = hint }
            if presentation.leading != oldValue.leading { applyLeading() }
            if presentation.systemBar != oldValue.systemBar { applySystemBar() }
        }
    }

    /// How far the header rises above its top safe area: under a host's navigation bar
    /// (``ConversationHeaderPresentation/systemBar``) the bar's height, so the avatar sits on the
    /// bar's row between its items, as it sat between the header's own circles.
    var topLift: CGFloat = 0 {
        didSet { if topLift != oldValue { setNeedsLayout() } }
    }

    /// The top the header lays out from: its safe area's, less ``topLift``.
    private var layoutTop: CGFloat { max(0, safeAreaInsets.top - topLift) }

    /// Under the host's navigation bar (``ConversationHeaderPresentation/systemBar``) the bar's items
    /// are Back and the trailing control: the header's own glass circles go.
    private func applySystemBar() {
        let bar = presentation.systemBar
        backGlass.isHidden = bar
        trailingGlass.isHidden = bar
        setNeedsLayout()
    }

    /// Back's chevron, or the host's own leading button (``ConversationHeaderPresentation/leading``).
    private func applyLeading() {
        let leading = presentation.leading
        let symbol = leading?.symbol ?? "chevron.left"
        // The chevron is Messages' semibold back glyph; a host's glyph is a bar button's (body, regular).
        let weight: UIImage.SymbolWeight = leading == nil ? .semibold : .regular
        backButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: weight)), for: .normal)
        backButton.accessibilityLabel = leading?.accessibilityLabel
            ?? String(localized: "conversation.header.back", defaultValue: "Back", bundle: .module)
        backButton.accessibilityIdentifier = leading?.accessibilityIdentifier
    }
    private(set) var trailingMode: TrailingMode = .action
    /// The host's page menu: the trailing control opens it in the normal
    /// state instead of `onTrailing`; the X of edit, reply and select still
    /// closes. nil keeps the plain button.
    var actionMenu: UIMenu? {
        didSet { applyTrailingMenu() }
    }
    /// Edit mode keeps the action glyph, but a tap there ends the edit.
    var suppressesActionMenu = false {
        didSet { applyTrailingMenu() }
    }

    private func applyTrailingMenu() {
        let menu = trailingMode == .action && !suppressesActionMenu ? actionMenu : nil
        trailingButton.menu = menu
        trailingButton.showsMenuAsPrimaryAction = menu != nil
    }

    static let contentHeight: CGFloat = 92
    /// Above the name capsule (z 0), so the avatar occludes it.
    static let avatarZPosition: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(backGlass)
        backGlass.contentView.addSubview(backButton)
        applyLeading()
        backButton.tintColor = .label
        backButton.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)
        // Dark: a near-white pill (243) under the count; light keeps the inverse.
        unreadPill.backgroundColor = UIColor.resolving { $0.userInterfaceStyle == .dark ? UIColor(white: 243.0 / 255, alpha: 1) : UIColor(white: 0.25, alpha: 1) }
        unreadLabel.font = .systemFont(ofSize: ConversationHeaderGeometry.unreadFontSize, weight: .medium)
        unreadLabel.textColor = UIColor.resolving { $0.userInterfaceStyle == .dark ? .black : .white }
        unreadLabel.textAlignment = .center
        backGlass.contentView.addSubview(unreadPill)
        unreadPill.addSubview(unreadLabel)
        unreadPill.isUserInteractionEnabled = false
        // No count until `configure` gives one: a header whose conversation is not known yet
        // (Chief before it answers) showed an empty pill beside its back glyph.
        unreadPill.isHidden = true
        // The count is spoken as the back button's value, not as a stray "349".
        unreadPill.isAccessibilityElement = false
        unreadPill.accessibilityElementsHidden = true

        clusterDisc.isUserInteractionEnabled = false
        clusterDisc.isHidden = true
        // Messages draws the avatar over the name capsule where they overlap
        // (iOS 26.5 and 27.0). The layer order does that; the subview order
        // keeps VoiceOver reading the photo before the name.
        avatarContainer.layer.zPosition = Self.avatarZPosition
        avatarContainer.isUserInteractionEnabled = false
        // The details zoom morphs out of this view; ChatKit's avatar button
        // shadow keeps the close free of UIKit's card platter and shadow.
        let shadow = ConversationHeaderGeometry.avatarShadow
        avatarContainer.layer.shadowOpacity = shadow.opacity
        avatarContainer.layer.shadowRadius = shadow.radius
        avatarContainer.layer.shadowOffset = shadow.offset
        setAvatarShadowScale(1)
        addSubview(avatarContainer)
        avatarContainer.addSubview(clusterDisc)
        addSubview(avatarTapButton)
        avatarTapButton.addAction(UIAction { [weak self] _ in self?.onInfo?() }, for: .touchUpInside)
        avatarTapButton.accessibilityLabel = String(localized: "conversation.ax.contactPhoto", defaultValue: "Contact photo", bundle: .module)
        avatarTapButton.accessibilityHint = String(localized: "conversation.ax.contactPhoto.hint", defaultValue: "Double-tap to view details", bundle: .module)

        addSubview(namePillGlass)
        namePillGlass.contentView.addSubview(nameButton)
        nameLabel.font = Self.nameFont
        nameLabel.textColor = .label
        namePillGlass.contentView.addSubview(nameLabel)
        // The pill's button speaks the name; the label is its visual only.
        nameLabel.isAccessibilityElement = false
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .center
        chevron.isAccessibilityElement = false
        namePillGlass.contentView.addSubview(chevron)
        nameButton.addAction(UIAction { [weak self] _ in self?.onInfo?() }, for: .touchUpInside)
        nameButton.accessibilityIdentifier = "conversation.header.name"

        // The buttons sit on the navigation bar's layout margin (16 or 20 pt).
        preservesSuperviewLayoutMargins = true
        addSubview(trailingGlass)
        if #available(iOS 26.0, *) {
            // The page menu grows out of the button and its glass and closes back into them, and that
            // morph shapes its glass by their corner configuration, not by `layer.cornerRadius` or a
            // menu preview: without one the menu closed into a 44 pt square that held until the morph
            // ended (Aziz, 2026-12-04, Chief's "…": "theres a brief moment where top right more button
            // becomes a square as it morphs back from becoming a menu").
            trailingGlass.cornerConfiguration = .capsule()
            trailingButton.cornerConfiguration = .capsule()
        }
        trailingGlass.contentView.addSubview(trailingButton)
        trailingButton.tintColor = .label
        trailingButton.addAction(UIAction { [weak self] _ in self?.onTrailing?() }, for: .touchUpInside)
        trailingButton.accessibilityIdentifier = "conversation.header.trailing"
        setTrailingMode(.action, animated: false)

        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.alpha = 0
        addSubview(statusLabel)
        if #available(iOS 27.0, *) {
            pocketAnchor.isAccessibilityElement = false
            pocketAnchor.isUserInteractionEnabled = false
            insertSubview(pocketAnchor, at: 0)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(info: ConversationInfo, meID: String?, unreadCount: Int) {
        nameLabel.text = info.title
        nameButton.accessibilityLabel = info.title
        let others = info.participants.filter { $0.id != meID }
        let shown = info.kind == .group ? Array(others.prefix(3)) : Array(others.prefix(1))
        avatars.forEach { $0.removeFromSuperview() }
        avatars = shown.map { participant in
            let view = ConversationAvatarView()
            view.configure(initials: participant.initials, colorHex: nil)
            view.layer.borderWidth = info.kind == .group ? ConversationHeaderGeometry.groupClusterRingWidth : 0
            avatarContainer.addSubview(view)
            return view
        }
        clusterDisc.isHidden = info.kind != .group
        unreadLabel.text = unreadCount > 0 ? "\(unreadCount)" : nil
        unreadPill.isHidden = unreadCount <= 0
        backButton.accessibilityValue = unreadCount > 0
            ? String(format: String(localized: "conversation.ax.backUnread", defaultValue: "%d unread", bundle: .module), unreadCount)
            : nil
        setNeedsLayout()
    }

    func setConnectionStatus(_ text: String?) {
        statusLabel.text = text
        // motion: allow crossfade, the Reduce Motion form
        UIView.animate(withDuration: 0.25) { self.statusLabel.alpha = text == nil ? 0 : 1 }
    }

    func setTrailingMode(_ mode: TrailingMode, animated: Bool, delay: TimeInterval = 0, duration: TimeInterval = 0.2) {
        trailingMode = mode
        applyTrailingMenu()
        let isX = mode != .action
        let symbol = isX ? "xmark" : trailingSymbol
        let apply = {
            // Both glyphs are a bar button's default symbol (body, 17 pt
            // regular): the video 26.7 x 17.7 pt ink, Cancel's xmark 17.33 x 15.33 pt.
            self.trailingButton.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
            self.trailingButton.accessibilityLabel = mode == .cancel
                ? String(localized: "conversation.select.cancel", defaultValue: "Cancel", bundle: .module)
                : mode == .close
                ? String(localized: "conversation.header.close", defaultValue: "Close", bundle: .module)
                : self.presentation.actionAccessibilityLabel ?? (self.trailingSymbol.hasPrefix("video")
                    ? String(localized: "conversation.ax.facetime", defaultValue: "FaceTime", bundle: .module)
                    : String(localized: "conversation.header.action", defaultValue: "Call", bundle: .module))
        }
        guard animated else { apply(); return }
        guard delay > 0 else {
            // motion: allow crossfade, the Reduce Motion form
            UIView.transition(with: trailingButton, duration: duration, options: .transitionCrossDissolve, animations: apply)
            return
        }
        // A delayed change fades the old glyph out and the new one in.
        // motion: allow crossfade, the Reduce Motion form
        UIView.animate(withDuration: 0.05, delay: delay, options: [.beginFromCurrentState]) {
            self.trailingButton.alpha = 0
        } completion: { _ in
            guard self.trailingMode == mode else { return }
            apply()
            // motion: allow crossfade, the Reduce Motion form
            UIView.animate(withDuration: duration) { self.trailingButton.alpha = 1 }
        }
    }

    /// The name follows Dynamic Type between Large and XXL and holds outside
    /// that range (`ConversationHeaderGeometry.namePointSize`). Bold, as
    /// measured in Messages' name capsule.
    static var nameFont: UIFont {
        let headline = ConversationTheme.scaled(17, .headline)
        return .systemFont(ofSize: ConversationHeaderGeometry.namePointSize(scaled: headline), weight: .bold)
    }
    static let largeNameFont = UIFont.systemFont(ofSize: 17, weight: .bold)

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.changesTextMetrics(from: previousTraitCollection) { applyScaledFonts() }
        if traitCollection.verticalSizeClass != previousTraitCollection?.verticalSizeClass { setNeedsLayout() }
        // The Duo's vertical bar came or went (a fold, a turn): the header changes layout and
        // height, and the conversation reads that height in its own layout.
        if isLeading != laidOutLeading {
            laidOutLeading = isLeading
            setNeedsLayout()
            superview?.setNeedsLayout()
        }
    }

    func applyScaledFonts() {
        nameLabel.font = Self.nameFont
        setNeedsLayout()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        // A Duo's side bar can appear or move with no size change.
        setNeedsLayout()
    }

    /// Back's and the trailing button's margins: the navigation bar's layout margin, and past the
    /// window controls' corner on iPad (an iPhone app in a window: close, minimize and arrange sit
    /// in the top-leading corner over the header), as a navigation bar's items move.
    private var sideMargins: (left: CGFloat, right: CGFloat) {
        var left = ConversationHeaderGeometry.sideMargin(layoutMargin: layoutMargins.left)
        var right = ConversationHeaderGeometry.sideMargin(layoutMargin: layoutMargins.right)
        if #available(iOS 26.0, *) {
            let adapted = edgeInsets(for: .margins(cornerAdaptation: .horizontal))
            left = max(left, adapted.left)
            right = max(right, adapted.right)
        }
        return (left, right)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let top = layoutTop
        let margins = sideMargins
        let margin = margins.left
        let hasUnread = !unreadPill.isHidden
        unreadLabel.sizeToFit()
        let unreadWidth = hasUnread ? unreadLabel.bounds.width : nil
        let backWidth = ConversationHeaderGeometry.backWidth(unreadTextWidth: unreadWidth)
        backGlass.frame = CGRect(x: margin, y: top, width: backWidth, height: 44)
        let chevronShift = hasUnread ? ConversationHeaderGeometry.unreadChevronShift : 0
        backButton.frame = CGRect(x: 2 + chevronShift, y: ConversationHeaderGeometry.backChevronDrop, width: 40, height: 44)
        if let unreadWidth {
            unreadPill.frame = ConversationHeaderGeometry.unreadPillFrame(textWidth: unreadWidth)
            unreadPill.layer.cornerRadius = unreadPill.bounds.height / 2
            unreadLabel.frame = unreadPill.bounds
        }

        trailingGlass.frame = CGRect(x: bounds.width - margins.right - 44, y: top, width: 44, height: 44)
        // In a host's bar (``ConversationHeaderPresentation/systemBar``) the bar places it.
        if trailingButton.superview === trailingGlass.contentView { trailingButton.frame = trailingGlass.bounds }

        if isLeading {
            layoutLeading()
            return
        }
        statusLabel.textAlignment = .center
        if isCompact {
            layoutCompact(margin: margin)
            return
        }
        restorePillGlass()
        setAvatarShadowScale(1)
        // The avatar, name and status centre on the safe band, clear of a
        // Duo's vertical system bar (its middle on an iPhone in portrait).
        let safe = ConversationSideInsets(left: safeAreaInsets.left, right: safeAreaInsets.right)
        let centerX = ConversationHeaderGeometry.centerX(midX: bounds.midX, safe: safe)
        avatarContainer.frame = CGRect(x: centerX - 30, y: top, width: 60, height: 60)
        if avatars.count <= 1 {
            avatars.first?.frame = avatarContainer.bounds
        } else {
            // Cluster: the first large, the rest small and offset.
            clusterDisc.frame = avatarContainer.bounds
            for (avatar, slot) in zip(avatars, ConversationHeaderGeometry.groupClusterSlots) { avatar.frame = slot }
        }
        let clusterBottom = avatars.isEmpty ? top + 60 : top + (avatars.map(\.frame.maxY).max() ?? 60)
        avatarTapButton.frame = CGRect(x: centerX - 40, y: top, width: 80, height: clusterBottom - top)

        nameLabel.sizeToFit()
        let chevronInk: CGFloat = 4.7
        let pillCap = ConversationHeaderGeometry.namePillCap(
            width: bounds.width, centerX: centerX,
            leftMargin: margin, rightMargin: margins.right
        )
        let pillWidth2 = min(pillCap, 13 + nameLabel.bounds.width + 5.9 + chevronInk + 10.9)
        // 32.33 pt at Large; grows with the (capped) Dynamic Type name.
        let pillHeight = Self.namePillHeight + max(0, ceil(nameLabel.font.lineHeight) - ceil(Self.largeNameFont.lineHeight))
        namePillGlass.layer.cornerRadius = pillHeight / 2
        let pillY = max(top + 55, clusterBottom - 5)
        namePillGlass.frame = CGRect(x: centerX - pillWidth2 / 2, y: pillY, width: pillWidth2, height: pillHeight)
        nameLabel.frame = CGRect(x: 13, y: 0, width: pillWidth2 - 13 - 5.9 - chevronInk - 10.9, height: pillHeight)
        let chevronSize = chevron.image?.size ?? CGSize(width: 8, height: 15)
        chevron.frame = CGRect(x: pillWidth2 - 10.9 - chevronInk / 2 - chevronSize.width / 2, y: (pillHeight - chevronSize.height) / 2, width: chevronSize.width, height: chevronSize.height)
        nameButton.frame = namePillGlass.bounds
        statusLabel.frame = CGRect(x: safe.left, y: namePillGlass.frame.maxY + 2, width: bounds.width - safe.left - safe.right, height: 14)
        let anchorTop = namePillGlass.frame.maxY + Self.pocketBelowCapsule - Self.floatingElementPocketExtent
        pocketAnchor.frame = CGRect(x: centerX, y: anchorTop, width: 1, height: 1)
    }

    /// Landscape iPhone: Messages' compact bar (see
    /// `ConversationHeaderGeometry.compactLayout`).
    var isCompact: Bool { traitCollection.verticalSizeClass == .compact && traitCollection.userInterfaceIdiom == .phone }

    /// iPhone Duo with the system's bars in its vertical bar (``ConversationHeaderGeometry/leadingLayout``):
    /// the avatar and name in the top-leading corner, as Messages seats them there. The trait says
    /// where the system puts that bar in this context, and is unspecified wherever it never does
    /// (every other iPhone, the Duo's inner display upright), so those keep the centred stack.
    var isLeading: Bool {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) { return traitCollection.verticalBarEdge != .unspecified }
        #endif
        return false
    }

    /// The avatar's and name's tap area in iPhone Duo's leading layout (``isLeading``), in this
    /// view's space; nil in the centred one. A host's navigation bar still spans the top row there
    /// (its items moved to the vertical bar) and takes those touches, so the host puts its own
    /// target over this area (``ConversationViewController/headerLeadingInfoFrame``).
    var leadingInfoTapFrame: CGRect? {
        isLeading ? avatarTapButton.frame.union(namePillGlass.frame) : nil
    }

    /// The header's height below the safe top: the 92 pt stack, or the
    /// compact bar's bottom, from the top it lays out from (``topLift``).
    var heightBelowSafeTop: CGFloat {
        if isLeading { return layoutTop + ConversationHeaderGeometry.leadingHeight - safeAreaInsets.top }
        guard isCompact else { return layoutTop + Self.contentHeight - safeAreaInsets.top }
        let bar = ConversationHeaderGeometry.compactBarTop
        return max(layoutTop, bar) + ConversationHeaderGeometry.compactBarHeight - safeAreaInsets.top
    }

    private var avatarShadowScale: CGFloat = 0

    /// ChatKit's avatar shadow path, scaled with the compact bar's 44 pt avatar.
    private func setAvatarShadowScale(_ scale: CGFloat) {
        guard avatarShadowScale != scale else { return }
        avatarShadowScale = scale
        let diameter = ConversationHeaderGeometry.avatarShadow.pathDiameter * scale
        avatarContainer.layer.shadowPath = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: diameter, height: diameter)).cgPath
    }

    private var pillGlassEffect: UIVisualEffect?
    private var pillGlassCleared = false

    /// The compact bar shows the name without its capsule.
    private func clearPillGlass() {
        guard !pillGlassCleared else { return }
        pillGlassCleared = true
        pillGlassEffect = namePillGlass.effect
        namePillGlass.effect = nil
    }

    private func restorePillGlass() {
        guard pillGlassCleared else { return }
        pillGlassCleared = false
        namePillGlass.effect = pillGlassEffect
    }

    private func layoutCompact(margin: CGFloat) {
        clearPillGlass()
        let chevronSize = chevron.image?.size ?? CGSize(width: 8, height: 15)
        nameLabel.sizeToFit()
        // Centred on the safe band, each side clear of its own button margin
        // (a Duo's vertical system bar is on one side only).
        let safe = ConversationSideInsets(left: safeAreaInsets.left, right: safeAreaInsets.right)
        let centerX = ConversationHeaderGeometry.centerX(midX: bounds.midX, safe: safe)
        let groupCap = ConversationHeaderGeometry.centeredCap(
            width: bounds.width, centerX: centerX, leftMargin: margin,
            rightMargin: sideMargins.right, clearance: 44 + 8
        )
        let maxName = max(0, groupCap - ConversationHeaderGeometry.compactAvatarSize - 24 - chevronSize.width)
        let nameSize = CGSize(width: min(nameLabel.bounds.width, maxName), height: ceil(nameLabel.font.lineHeight))
        let layout = ConversationHeaderGeometry.compactLayout(
            width: bounds.width, safeTop: layoutTop, nameSize: nameSize, chevronSize: chevronSize, centerX: centerX
        )
        backGlass.frame.origin.y = layout.barTop
        trailingGlass.frame.origin.y = layout.barTop
        avatarContainer.frame = layout.avatar
        let scale = layout.avatar.width / 60
        setAvatarShadowScale(scale)
        if avatars.count <= 1 {
            avatars.first?.frame = avatarContainer.bounds
        } else {
            clusterDisc.frame = avatarContainer.bounds
            for (avatar, slot) in zip(avatars, ConversationHeaderGeometry.groupClusterSlots(in: avatarContainer.bounds)) { avatar.frame = slot }
        }
        avatarTapButton.frame = layout.avatar
        let pill = CGRect(x: layout.name.minX - ConversationHeaderGeometry.compactNameGap, y: layout.barTop,
                          width: layout.chevron.maxX + ConversationHeaderGeometry.compactTrailingPadding - layout.name.minX + ConversationHeaderGeometry.compactNameGap,
                          height: ConversationHeaderGeometry.compactAvatarSize)
        namePillGlass.frame = pill
        nameLabel.frame = layout.name.offsetBy(dx: -pill.minX, dy: -pill.minY)
        chevron.frame = layout.chevron.offsetBy(dx: -pill.minX, dy: -pill.minY)
        nameButton.frame = namePillGlass.bounds
        statusLabel.frame = CGRect(x: safe.left, y: layout.avatar.maxY + 2, width: bounds.width - safe.left - safe.right, height: 14)
        let anchorTop = layout.barTop + layout.barHeight + Self.pocketBelowCapsule - Self.floatingElementPocketExtent
        pocketAnchor.frame = CGRect(x: centerX, y: anchorTop, width: 1, height: 1)
    }

    /// iPhone Duo's vertical bar (``isLeading``): the avatar on the leading margin, the bold name and
    /// chevron inline to its right, no capsule; under a host's bar Back is in the vertical bar, and
    /// the header's own Back (no host bar) comes first in the row.
    private var laidOutLeading = false

    private func layoutLeading() {
        clearPillGlass()
        let geometry = ConversationHeaderGeometry.self
        let top = layoutTop
        var leading = safeAreaInsets.left + geometry.leadingMargin
        if !presentation.systemBar {
            backGlass.frame.origin = CGPoint(x: leading, y: top + geometry.leadingAvatarTop)
            leading = backGlass.frame.maxX + geometry.leadingNameGap
        }
        let trailingLimit = bounds.width - safeAreaInsets.right - geometry.leadingMargin
            - (presentation.systemBar ? 0 : geometry.buttonSize + geometry.leadingNameGap)
        if !presentation.systemBar { trailingGlass.frame.origin.y = top + geometry.leadingAvatarTop }
        nameLabel.sizeToFit()
        let chevronSize = chevron.image?.size ?? CGSize(width: 8, height: 15)
        let layout = geometry.leadingLayout(
            top: top, leading: leading, trailingLimit: trailingLimit,
            nameSize: CGSize(width: nameLabel.bounds.width, height: ceil(nameLabel.font.lineHeight)), chevronSize: chevronSize
        )
        avatarContainer.frame = layout.avatar
        setAvatarShadowScale(layout.avatar.width / 60)
        if avatars.count <= 1 {
            avatars.first?.frame = avatarContainer.bounds
        } else {
            clusterDisc.frame = avatarContainer.bounds
            for (avatar, slot) in zip(avatars, geometry.groupClusterSlots(in: avatarContainer.bounds)) { avatar.frame = slot }
        }
        avatarTapButton.frame = layout.avatar
        // The name's tap target: the row from the name to past the chevron, as tall as the avatar.
        let pill = CGRect(x: layout.name.minX - geometry.compactNameGap / 2, y: layout.avatar.minY,
                          width: layout.chevron.maxX + geometry.compactTrailingPadding - layout.name.minX + geometry.compactNameGap / 2,
                          height: layout.avatar.height)
        namePillGlass.layer.cornerRadius = pill.height / 2
        namePillGlass.frame = pill
        nameLabel.frame = layout.name.offsetBy(dx: -pill.minX, dy: -pill.minY)
        chevron.frame = layout.chevron.offsetBy(dx: -pill.minX, dy: -pill.minY)
        nameButton.frame = namePillGlass.bounds
        // "Connecting…" under the name, on its leading edge.
        statusLabel.textAlignment = .natural
        statusLabel.frame = CGRect(x: layout.name.minX, y: layout.name.maxY + 1, width: max(0, trailingLimit - layout.name.minX), height: 14)
        // The soft pocket fades out over its last stretch: ending 8 pt under the avatar, as under the
        // centred capsule, left the transcript sharp behind the name, which has no capsule here. Ending
        // it ``leadingPocketBelowAvatar`` under the avatar puts the name on blur (measured on the
        // Duo cover display with the keyboard up, the transcript's newest rows behind the header).
        let anchorTop = layout.avatar.maxY + Self.leadingPocketBelowAvatar - Self.floatingElementPocketExtent
        pocketAnchor.frame = CGRect(x: layout.avatar.midX, y: anchorTop, width: 1, height: 1)
    }

    /// Select mode hides the back button; the trailing X (Cancel) is the way out.
    func setBackHidden(_ hidden: Bool, animated: Bool, delay: TimeInterval = 0, duration: TimeInterval = 0.2) {
        let apply = { self.backGlass.alpha = hidden ? 0 : 1 }
        backGlass.isUserInteractionEnabled = !hidden
        backGlass.accessibilityElementsHidden = hidden
        guard animated else { apply(); return }
        // motion: allow crossfade, the Reduce Motion form
        UIView.animate(withDuration: duration, delay: delay, options: [.beginFromCurrentState], animations: apply)
    }

    /// The details zoom out of the avatar (Messages' zoom source is its
    /// CKAvatarButton); UIKit hides it while the details cover it.
    var zoomSourceView: UIView { avatarContainer }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Pass touches through the empty header area to the transcript.
        let view = super.hitTest(point, with: event)
        return view === self ? nil : view
    }
}
#endif
