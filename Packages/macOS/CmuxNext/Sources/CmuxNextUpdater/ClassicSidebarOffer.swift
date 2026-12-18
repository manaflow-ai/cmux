import CmuxUpdater
import Observation
public import Foundation

/// The first bottom-card offer for people running the NEXT build that replaced Classic.
@MainActor @Observable
public final class ClassicSidebarOffer {
    public static let dismissedKey = "cmux.next.classicSwitch.sidebarDismissed"

    @ObservationIgnored private let identity: UpdateBuildIdentity
    @ObservationIgnored private let defaults: UserDefaults
    public private(set) var dismissed: Bool

    public init(identity: UpdateBuildIdentity, defaults: UserDefaults) {
        self.identity = identity
        self.defaults = defaults
        dismissed = defaults.bool(forKey: Self.dismissedKey)
    }

    /// The offer is available only in the stable NEXT slot, where Classic was replaced in place.
    public var isOffered: Bool { ClassicRelease.offered(to: identity) != nil && !dismissed }
    public var title: String { UpdaterStrings.classicTitle }
    public var detail: String { UpdaterStrings.classicDetail(ClassicRelease.latest().version) }
    public var switchTitle: String { UpdaterStrings.classicAction }

    public func dismiss() {
        defaults.set(true, forKey: Self.dismissedKey)
        dismissed = true
    }
}

@MainActor private var classicSidebarOffers: [ObjectIdentifier: ClassicSidebarOffer] = [:]

/// Returns the stable offer object for one updater, keeping dismissal observable without growing the updater god file.
@MainActor public func classicSidebarOffer(for updater: UpdaterService) -> ClassicSidebarOffer {
    let key = ObjectIdentifier(updater)
    if let offer = classicSidebarOffers[key] { return offer }
    let offer = ClassicSidebarOffer(identity: updater.identity, defaults: updater.defaults)
    classicSidebarOffers[key] = offer
    return offer
}
