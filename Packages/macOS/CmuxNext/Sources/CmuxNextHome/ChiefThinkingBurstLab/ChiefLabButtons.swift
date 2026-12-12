import SwiftUI

/// The lab's segmented control: the selection is a thumb that slides between segments.
struct LabSegmented<Value: Hashable>: View {
    let options: [Value]
    let selection: Value
    let title: (Value) -> String
    let onSelect: (Value) -> Void
    @Namespace private var thumb
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    onSelect(option)
                } label: {
                    Text(title(option))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0 : 0.08), radius: 1, y: 0.5)
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .fill(LabPalette.subtleSurface(for: colorScheme))
        )
        .animation(reduceMotion ? nil : LabMotion.snap, value: selection)
    }
}

/// A small trigger whose click area is larger than what it draws.
struct LabQuietButton<Label: View>: View {
    let accessibilityLabel: String
    let action: (CGRect?) -> Void
    @ViewBuilder let label: (Bool) -> Label
    @State private var hovered = false
    @State private var anchor = LabAnchorBox()

    var body: some View {
        Button {
            action(anchor.screenRect)
        } label: {
            label(hovered)
                .background(LabAnchorProbe(box: anchor).allowsHitTesting(false))
                .padding(5)
                .contentShape(Rectangle())
        }
        .buttonStyle(LabPressStyle())
        .focusEffectDisabled()
        .padding(-5)
        .onHover { hovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}
