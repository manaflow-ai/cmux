public import AppKit
public import CmuxNextHomeModel

extension HomeSidebarView: HomeFilterPlaygroundView {
    public func filterPlaygroundParts() -> (toggle: CGRect, chip: CGRect?, emptyList: CGRect) {
        filterParts()
    }
}
