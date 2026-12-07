public import AppKit
import CmuxNextDesign
import CmuxNextSidebar

/// Panel subclass that retains its ``CustomSnoozeSheet`` controller for the lifetime of the sheet
/// without any global mutable static storage.
@MainActor
private final class CustomSnoozePanel: NSPanel {
    var controller: CustomSnoozeSheet?
}

/// Native AppKit sheet for picking a custom snooze deadline (Date & Time or Duration).
/// Uses cmux's typography scale and `ThemedBezelButton` with explicit Return/Escape key hints.
@MainActor
public final class CustomSnoozeSheet: NSObject {
    private let onPick: (Date) -> Void
    private var panel: CustomSnoozePanel?
    var sheetWindow: NSPanel? { panel }
    private weak var hostWindow: NSWindow?
    private let modeControl = NSSegmentedControl()
    private let dateContainer = NSView()
    private let durationContainer = NSView()
    private let datePicker = NSDatePicker()
    private let amountField = NSTextField()
    private let amountStepper = NSStepper()
    private let unitPopup = NSPopUpButton()
    private let summaryLabel = NSTextField(labelWithString: "")

    public init(chatTitle: String, onPick: @escaping (Date) -> Void) {
        self.onPick = onPick
        super.init()
        let sheet = CustomSnoozePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 224),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheet.title = ChatTriageStrings.customSnoozeTitle
        sheet.isFloatingPanel = false
        sheet.hidesOnDeactivate = false
        sheet.controller = self
        buildContent(in: sheet, chatTitle: chatTitle)
        self.panel = sheet
    }

    public func present(in window: NSWindow?) {
        guard let panel else { return }
        if let window {
            hostWindow = window
            window.beginSheet(panel) { _ in }
        } else {
            panel.center()
            panel.orderFront(nil)
        }
    }

    private func close() {
        if let panel {
            panel.controller = nil
            if let hostWindow {
                hostWindow.endSheet(panel)
            } else {
                panel.close()
            }
        }
        panel = nil
    }

    private func buildContent(in sheet: NSPanel, chatTitle: String) {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 224))
        sheet.contentView = root

        let subtitle = NSTextField(labelWithString: chatTitle)
        subtitle.font = Typography.caption
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.frame = NSRect(x: 20, y: 192, width: 280, height: 16)
        root.addSubview(subtitle)

        modeControl.segmentCount = 2
        modeControl.setLabel(ChatTriageStrings.customSnoozeDateTab, forSegment: 0)
        modeControl.setLabel(ChatTriageStrings.customSnoozeDurationTab, forSegment: 1)
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.frame = NSRect(x: 20, y: 158, width: 280, height: 24)
        root.addSubview(modeControl)

        let bodyRect = NSRect(x: 20, y: 78, width: 280, height: 70)
        dateContainer.frame = bodyRect
        durationContainer.frame = bodyRect
        durationContainer.isHidden = true
        root.addSubview(dateContainer)
        root.addSubview(durationContainer)

        let defaultDate = SnoozeChoice.tomorrow.resolve(now: Date()).untilDate ?? Date().addingTimeInterval(2 * 3600)
        datePicker.datePickerStyle = .textFieldAndStepper
        datePicker.datePickerElements = [.yearMonthDay, .hourMinute]
        datePicker.minDate = Date().addingTimeInterval(60)
        datePicker.dateValue = defaultDate
        datePicker.target = self
        datePicker.action = #selector(valueChanged)
        datePicker.frame = NSRect(x: 0, y: 24, width: 280, height: 26)
        dateContainer.addSubview(datePicker)

        amountField.integerValue = 2
        amountField.font = Typography.body
        amountField.alignment = .right
        amountField.focusRingType = .none
        amountField.target = self
        amountField.action = #selector(fieldChanged)
        amountField.frame = NSRect(x: 0, y: 24, width: 64, height: 24)

        amountStepper.minValue = 1
        amountStepper.maxValue = 365
        amountStepper.integerValue = 2
        amountStepper.target = self
        amountStepper.action = #selector(stepperChanged)
        amountStepper.frame = NSRect(x: 68, y: 23, width: 19, height: 26)

        unitPopup.addItems(withTitles: [
            ChatTriageStrings.customSnoozeMinutes,
            ChatTriageStrings.customSnoozeHours,
            ChatTriageStrings.customSnoozeDays,
        ])
        unitPopup.selectItem(at: 1)
        unitPopup.target = self
        unitPopup.action = #selector(valueChanged)
        unitPopup.frame = NSRect(x: 96, y: 22, width: 120, height: 26)

        [amountField, amountStepper, unitPopup].forEach(durationContainer.addSubview)

        summaryLabel.font = Typography.caption
        summaryLabel.textColor = .tertiaryLabelColor
        summaryLabel.frame = NSRect(x: 20, y: 54, width: 280, height: 16)
        root.addSubview(summaryLabel)

        let cancel = ThemedBezelButton(frame: NSRect(x: 108, y: 16, width: 92, height: 28))
        cancel.title = ChatTriageStrings.customSnoozeCancel
        cancel.target = self
        cancel.action = #selector(cancelPressed)
        cancel.keyHint = .escape

        let confirm = ThemedDefaultButton(frame: NSRect(x: 208, y: 16, width: 92, height: 28))
        confirm.title = ChatTriageStrings.customSnoozeConfirm
        confirm.target = self
        confirm.action = #selector(confirmPressed)
        confirm.keyHint = .return

        root.addSubview(cancel)
        root.addSubview(confirm)
        updateSummary()
    }

    private func resolvedDate(now: Date = Date()) -> Date {
        if modeControl.selectedSegment == 0 {
            return max(datePicker.dateValue, now.addingTimeInterval(60))
        }
        let amount = max(1, amountField.integerValue)
        let seconds: TimeInterval = switch unitPopup.indexOfSelectedItem {
        case 0: TimeInterval(amount) * 60
        case 2: TimeInterval(amount) * 24 * 3600
        default: TimeInterval(amount) * 3600
        }
        return now.addingTimeInterval(seconds)
    }

    private func updateSummary() {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        summaryLabel.stringValue = formatter.string(from: resolvedDate())
    }

    @objc private func modeChanged() {
        let isDate = modeControl.selectedSegment == 0
        dateContainer.isHidden = !isDate
        durationContainer.isHidden = isDate
        updateSummary()
    }

    @objc private func stepperChanged() {
        amountField.integerValue = amountStepper.integerValue
        updateSummary()
    }

    @objc private func fieldChanged() {
        let clamped = min(365, max(1, amountField.integerValue))
        amountField.integerValue = clamped
        amountStepper.integerValue = clamped
        updateSummary()
    }

    @objc private func valueChanged() { updateSummary() }
    @objc private func cancelPressed() { close() }

    @objc private func confirmPressed() {
        let target = resolvedDate()
        close()
        onPick(target)
    }
}
