import AppKit
import SwiftUI

/// SwiftUI Staff Flags section shown ONLY when `/v1/me/flags` returns `staff_eligible == true`.
public struct StaffFlagsSettingsView: View {
    public init(service: StaffFlagsService) { self.service = service }
    @Bindable var service: StaffFlagsService
    private enum Choice: Hashable { case `default`, value(StaffFlagValue) }
    public var body: some View {
        if service.isVisible {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Staff Flags").font(.headline)
                    if service.overrideCount > 0 { Text("\(service.overrideCount) overridden").font(.caption2.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 2).background(Color.accentColor.opacity(0.16), in: Capsule()).foregroundStyle(Color.accentColor).accessibilityIdentifier("cmux.staffFlags.overrideCount") }
                    Spacer(minLength: 0)
                    Button("Refresh") { Task { await service.refresh() } }.disabled(service.isLoading || service.isSaving)
                    Button("Reset all to defaults") { Task { await service.resetAll() } }.disabled(service.overrideCount == 0 || service.isSaving).accessibilityIdentifier("cmux.staffFlags.resetAll")
                }
                if let err = service.errorMessage { Text(err).font(.caption).foregroundStyle(.red).accessibilityIdentifier("cmux.staffFlags.error") }
                VStack(alignment: .leading, spacing: 10) { ForEach(service.definitions) { def in row(for: def); if def.id != service.definitions.last?.id { Divider() } } }
            }.padding(16).accessibilityIdentifier("cmux.staffFlags.section")
        }
    }
    @ViewBuilder private func row(for def: StaffFlagsSnapshot.Definition) -> some View {
        let src = service.source(for: def.key) ?? "default", killed = service.isKillSwitched(def.key), tint: Color = src == "personal_override" ? .accentColor : (killed ? .orange : .secondary)
        let opts: [StaffFlagValue] = def.type == .boolean ? [.bool(true), .bool(false)] : (def.allowedValues ?? []).map(StaffFlagValue.string)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(def.key).font(.system(.body, design: .monospaced).weight(.medium))
                Text(service.effectiveValue(for: def.key)?.displayText ?? "-").font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).background(Color.secondary.opacity(0.14), in: Capsule())
                Text(src).font(.caption2.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2).background(tint.opacity(0.16), in: Capsule()).foregroundStyle(tint)
                Spacer(minLength: 0)
                Picker(def.key, selection: binding(for: def.key)) { Text("Default").tag(Choice.default); ForEach(opts, id: \.self) { Text($0.displayText).tag(Choice.value($0)) } }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 220).disabled(killed || def.staffOverridable == false || service.isSaving)
            }
            if let d = def.description, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary) }
            if killed { Text("Operator kill-switch active — overrides are disabled").font(.caption2).foregroundStyle(.orange) }
        }
    }
    private func binding(for key: String) -> Binding<Choice> {
        Binding(get: { service.personalOverride(for: key).map(Choice.value) ?? .default }, set: { next in let v: StaffFlagValue? = switch next { case .default: nil; case let .value(x): x }; if v != service.personalOverride(for: key) { Task { await service.setOverride(key: key, value: v) } } })
    }
}

/// Hosts `StaffFlagsSettingsView` in a Settings utility window when verified staff opens Feature Flags.
@MainActor public final class StaffFlagsWindowPresenter {
    public init() {}
    private var window: NSWindow?
    public func present(service: StaffFlagsService) {
        guard service.isVisible else { return }
        if window == nil { let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 420), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false); w.title = "Staff Flags"; w.isReleasedWhenClosed = false; w.contentView = NSHostingView(rootView: ScrollView { StaffFlagsSettingsView(service: service) }); w.center(); window = w }
        window?.makeKeyAndOrderFront(nil)
    }
    public func refreshAndPresent(service: StaffFlagsService) { Task { @MainActor in await service.refresh(); if service.isVisible { present(service: service) } } }
    public func close() { window?.close() }
}
