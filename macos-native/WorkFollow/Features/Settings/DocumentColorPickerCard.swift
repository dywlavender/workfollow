import AppKit
import SwiftUI

struct DocumentColorPickerCard: View {
    let title: String
    /// 清空这一行：文字颜色是恢复默认墨色，背景色才是真正的“无颜色”。
    var defaultTitle = "无颜色"
    let selectedHex: String?
    let onPick: (String?) -> Void
    @State private var hovering: Int?

    private let columns = Array(repeating: GridItem(.fixed(20), spacing: 4), count: 10)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(WFType.supporting)
                .foregroundStyle(WFColors.secondaryText)
            Button { onPick(nil) } label: {
                Text(defaultTitle)
                    .font(WFType.menu)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(selectedHex == nil ? WFColors.accent : WFColors.border,
                                    lineWidth: selectedHex == nil ? 1.5 : 1)
                    }
            }
            .buttonStyle(.plain)
            .foregroundStyle(WFColors.text)
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(DocumentColorPalette.swatches) { swatch in
                    Button { onPick(swatch.hex) } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(nsColor: NSColor(documentHex: swatch.hex) ?? .clear))
                            .frame(width: 20, height: 20)
                            .overlay {
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(WFColors.border.opacity(swatch.hex == "#ffffff" ? 1 : 0.25),
                                            lineWidth: 0.5)
                            }
                            .overlay {
                                if selectedHex == swatch.hex {
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(WFColors.accent, lineWidth: 1.5)
                                        .padding(-3)
                                } else if hovering == swatch.id {
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(WFColors.secondaryText.opacity(0.5), lineWidth: 1)
                                        .padding(-2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { hovering = swatch.id }
                        else if hovering == swatch.id { hovering = nil }
                    }
                    .hoverTip(swatch.hex)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(width: 260, height: 250,
               alignment: .top)
        .background {
            WFGlassSurface(shape: RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius),
                           fallback: WFColors.overlay)
        }
        .overlay {
            RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius)
                .stroke(WFColors.overlayBorder, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius))
    }
}
