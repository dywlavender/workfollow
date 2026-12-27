import AppKit
import SwiftUI

struct TipTapFormattingPaletteCard: View {
    let axis: TipTapFormattingColorAxis
    let selected: TipTapFormattingColor?
    let palette: [TipTapFormattingThemeColor]
    let onPick: (TipTapFormattingColor?) -> Void
    @ObservedObject private var recents = TipTapRecentFormattingColors.shared
    @State private var hoveredID: String?
    @State private var hoveredName: String?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 10)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let recent = recents.colors(for: axis)
            if !recent.isEmpty {
                section("最近使用", trailing: hoveredName) {
                    HStack(spacing: 4) {
                        ForEach(Array(recent.enumerated()), id: \.offset) { index, color in
                            swatch(color, name: Self.name(for: color, axis: axis, palette: palette), id: "recent.\(index)", width: 22)
                        }
                    }
                }
            }
            section("主题自适应", trailing: recent.isEmpty ? hoveredName : nil) {
                HStack(spacing: 4) {
                    swatch(nil, name: axis == .ink ? "恢复默认文字颜色" : "清除背景高亮", id: "default", width: 18)
                    ForEach(palette) { tone in
                        swatch(.init(tone: tone.id), name: tone.title, id: "tone." + tone.id, width: 18)
                    }
                }
            }
            section("调色板") {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
                    ForEach(DocumentColorPalette.swatches) { swatch in
                        self.swatch(.init(hex: swatch.hex), name: swatch.name, id: "hex.\(swatch.id)", width: 22)
                    }
                }
            }
        }
        .padding(12)
    }

    private func section<Content: View>(_ title: String, trailing: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title).font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
                Spacer(minLength: 4)
                if let trailing {
                    Text(trailing)
                        .font(WFType.caption)
                        .foregroundStyle(WFColors.accent)
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            content()
        }
    }

    private func swatch(_ choice: TipTapFormattingColor?, name: String, id: String, width: CGFloat) -> some View {
        let color = choice.flatMap { Self.color(for: $0, axis: axis, palette: palette) }
        let inkTone = axis == .ink && choice?.tone != nil
        let selected = self.selected == choice
        let hovered = hoveredID == id
        let anchor = "editor.format.palette.\(axis.rawValue).\(id)"
        return Button { onPick(choice) } label: {
            RoundedRectangle(cornerRadius: 4)
                .fill(inkTone || choice == nil ? WFColors.hover : color ?? .clear)
                .overlay {
                    if inkTone {
                        Text("A")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(color ?? WFColors.text)
                    } else if choice == nil {
                        Image(systemName: "nosign")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(WFColors.secondaryText)
                    } else if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Self.isLight(choice, axis: axis, palette: palette)
                                             ? Color(red: 0.11, green: 0.12, blue: 0.15) : Color.white)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(selected ? WFColors.accent : hovered ? WFColors.accent.opacity(0.85) : WFColors.border,
                                      lineWidth: (selected || hovered) ? 1.5 : 0.5)
                }
                .frame(width: width, height: 19)
                .scaleEffect(hovered ? 1.14 : 1.0)
                .shadow(color: hovered ? Color.black.opacity(0.16) : .clear, radius: 2.5, y: 1)
                .animation(.easeOut(duration: 0.1), value: hovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .zIndex(hovered ? 1 : 0)
        .onHover { inside in
            if inside {
                hoveredID = id
                hoveredName = name
            } else if hoveredID == id {
                hoveredID = nil
                hoveredName = nil
            }
        }
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(anchor)
        .hoverTip(name)
        .workflowActionAnchor(anchor)
    }

    static func name(for choice: TipTapFormattingColor, axis: TipTapFormattingColorAxis,
                     palette: [TipTapFormattingThemeColor]) -> String {
        if let tone = palette.first(where: { $0.id == choice.tone }) { return tone.title }
        return DocumentColorPalette.swatches.first { $0.hex == choice.hex }?.name ?? choice.hex ?? axis.title
    }

    static func color(for choice: TipTapFormattingColor, axis: TipTapFormattingColorAxis,
                      palette: [TipTapFormattingThemeColor]) -> Color? {
        let hex = choice.tone.flatMap { id in palette.first { $0.id == id }?.hex(for: axis) } ?? choice.hex
        guard let hex, let color = NSColor(documentHex: hex) else { return nil }
        return Color(nsColor: color)
    }

    private static func isLight(_ choice: TipTapFormattingColor?, axis: TipTapFormattingColorAxis,
                                palette: [TipTapFormattingThemeColor]) -> Bool {
        let hex = choice?.tone.flatMap { id in palette.first { $0.id == id }?.hex(for: axis) } ?? choice?.hex
        guard let hex, let color = NSColor(documentHex: hex)?.usingColorSpace(.sRGB) else { return true }
        return (0.299 * color.redComponent + 0.587 * color.greenComponent + 0.114 * color.blueComponent) > 0.65
    }
}
