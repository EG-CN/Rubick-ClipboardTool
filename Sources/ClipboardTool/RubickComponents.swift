import SwiftUI

// MARK: - 设置窗 v2 组件（WP11.1：玻璃分组行语言，spec §10）

/// 分组头：mono 9.5pt 大写 + 5.5pt 主色光点（"中文 · EN"）
struct RubickSectionHeader: View {
    let zh: String
    var en: String? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(RubickTheme.primary(scheme))
                .frame(width: 5.5, height: 5.5)
            Text(en == nil ? zh : "\(zh) · \(en!.uppercased())")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .kerning(1.0)
                .foregroundStyle(RubickTheme.muted(scheme))
        }
    }
}

/// 玻璃分组行容器：暗 white 3.5% 底 + white 6% 边；亮 white 65% 底 + black 6% 边；悬停提亮
struct RubickGroupRow<Content: View>: View {
    let content: Content
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    private var baseFill: Color {
        hovering ? (scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.04))
                 : (scheme == .dark ? Color.white.opacity(0.035) : Color.white.opacity(0.65))
    }
    private var baseBorder: Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.06)
    }

    var body: some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: RubickTheme.radiusXL).fill(baseFill))
            .overlay(RoundedRectangle(cornerRadius: RubickTheme.radiusXL)
                .strokeBorder(baseBorder, lineWidth: 1))
    }
}

/// 自绘分段（选中态同 featured 语言），替换全部 Picker(.segmented)
struct RubickSegmented: View {
    let titles: [String]
    @Binding var selection: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(titles.indices, id: \.self) { i in
                Button {
                    selection = i
                } label: {
                    Text(titles[i])
                        .font(.system(size: 11.5, weight: selection == i ? .semibold : .regular))
                        .foregroundStyle(selection == i ? RubickTheme.navFeaturedText(scheme) : RubickTheme.muted(scheme))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(selection == i ? featuredFill : Color.clear))
                        .overlay(RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(selection == i ? featuredBorder : Color.clear, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9).fill(RubickTheme.surfaceHigh(scheme)))
    }

    private var featuredFill: Color {
        Color(nsColor: RubickTheme.nsSolid(dark: scheme == .dark, alpha: scheme == .dark ? 0.20 : 0.13))
    }
    private var featuredBorder: Color {
        Color(nsColor: RubickTheme.nsAccent(dark: scheme == .dark, alpha: scheme == .dark ? 0.5 : 0.4))
    }
}
