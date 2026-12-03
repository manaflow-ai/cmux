import Foundation
import XCTest

/// The accessibility tree of an app as flat rows: one per element that has a frame on screen.
enum Frames {
    static func typeName(_ type: XCUIElement.ElementType) -> String {
        switch type {
        case .any: return "Any"
        case .other: return "Other"
        case .application: return "Application"
        case .group: return "Group"
        case .window: return "Window"
        case .sheet: return "Sheet"
        case .drawer: return "Drawer"
        case .alert: return "Alert"
        case .dialog: return "Dialog"
        case .button: return "Button"
        case .radioButton: return "RadioButton"
        case .radioGroup: return "RadioGroup"
        case .checkBox: return "CheckBox"
        case .disclosureTriangle: return "DisclosureTriangle"
        case .popUpButton: return "PopUpButton"
        case .comboBox: return "ComboBox"
        case .menuButton: return "MenuButton"
        case .toolbarButton: return "ToolbarButton"
        case .popover: return "Popover"
        case .keyboard: return "Keyboard"
        case .key: return "Key"
        case .navigationBar: return "NavigationBar"
        case .tabBar: return "TabBar"
        case .tabGroup: return "TabGroup"
        case .toolbar: return "Toolbar"
        case .statusBar: return "StatusBar"
        case .table: return "Table"
        case .tableRow: return "TableRow"
        case .tableColumn: return "TableColumn"
        case .outline: return "Outline"
        case .outlineRow: return "OutlineRow"
        case .browser: return "Browser"
        case .collectionView: return "CollectionView"
        case .slider: return "Slider"
        case .pageIndicator: return "PageIndicator"
        case .progressIndicator: return "ProgressIndicator"
        case .activityIndicator: return "ActivityIndicator"
        case .segmentedControl: return "SegmentedControl"
        case .picker: return "Picker"
        case .pickerWheel: return "PickerWheel"
        case .switch: return "Switch"
        case .toggle: return "Toggle"
        case .link: return "Link"
        case .image: return "Image"
        case .icon: return "Icon"
        case .searchField: return "SearchField"
        case .scrollView: return "ScrollView"
        case .scrollBar: return "ScrollBar"
        case .staticText: return "StaticText"
        case .textField: return "TextField"
        case .secureTextField: return "SecureTextField"
        case .datePicker: return "DatePicker"
        case .textView: return "TextView"
        case .menu: return "Menu"
        case .menuItem: return "MenuItem"
        case .menuBar: return "MenuBar"
        case .menuBarItem: return "MenuBarItem"
        case .map: return "Map"
        case .webView: return "WebView"
        case .incrementArrow: return "IncrementArrow"
        case .decrementArrow: return "DecrementArrow"
        case .timeline: return "Timeline"
        case .ratingIndicator: return "RatingIndicator"
        case .valueIndicator: return "ValueIndicator"
        case .splitGroup: return "SplitGroup"
        case .splitter: return "Splitter"
        case .relevanceIndicator: return "RelevanceIndicator"
        case .colorWell: return "ColorWell"
        case .helpTag: return "HelpTag"
        case .matte: return "Matte"
        case .dockItem: return "DockItem"
        case .ruler: return "Ruler"
        case .rulerMarker: return "RulerMarker"
        case .grid: return "Grid"
        case .levelIndicator: return "LevelIndicator"
        case .cell: return "Cell"
        case .layoutArea: return "LayoutArea"
        case .layoutItem: return "LayoutItem"
        case .handle: return "Handle"
        case .stepper: return "Stepper"
        case .tab: return "Tab"
        case .touchBar: return "TouchBar"
        case .statusItem: return "StatusItem"
        @unknown default: return "Type\(type.rawValue)"
        }
    }

    /// Rows for every element whose frame is not empty and touches the screen, in tree order.
    static func rows(of root: XCUIElementSnapshot, screen: CGRect) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        func visit(_ node: XCUIElementSnapshot, depth: Int, path: String) {
            let frame = node.frame
            if !frame.isEmpty, !frame.isInfinite, !frame.isNull, frame.intersects(screen) {
                var row: [String: Any] = [
                    "type": typeName(node.elementType),
                    "id": node.identifier,
                    "label": node.label,
                    "x": round2(frame.minX), "y": round2(frame.minY),
                    "w": round2(frame.width), "h": round2(frame.height),
                    "depth": depth,
                    "path": path,
                    "enabled": node.isEnabled,
                    "selected": node.isSelected,
                ]
                if let value = node.value { row["value"] = String(describing: value) }
                if let placeholder = node.placeholderValue, !placeholder.isEmpty { row["placeholder"] = placeholder }
                if !node.title.isEmpty { row["title"] = node.title }
                rows.append(row)
            }
            for (index, child) in node.children.enumerated() {
                visit(child, depth: depth + 1, path: "\(path)/\(typeName(child.elementType))[\(index)]")
            }
        }
        visit(root, depth: 0, path: typeName(root.elementType))
        return rows
    }

    private static func round2(_ value: CGFloat) -> Double { (Double(value) * 100).rounded() / 100 }
}
