import SwiftUI
import AppKit

// MARK: - RubickBoard 主题 v2（「秘黑奥术」Arcane Obsidian · 2026-11-28 单源化）
// 设计语言：✦ 星徽 + 衬线品牌字 + 机械键帽 + 祖母绿三阶荧光；
// 暗色=秘黑奥术，亮色=晨雾纸墨（v2 起全界面认真适配）。
// 规则：任何文件不得写字面色值，一律取用本文件（见 docs/交互规范-2026-11-28.md「颜色单源」）。
// 完整规格见 docs/UI方向-ArcaneObsidian-设计系统.md

enum RubickTheme {
    // ── 主色三阶（祖母绿）──
    /// 浅色环境主色（纸面墨绿）
    static let emerald = Color(hex: 0x23845B)
    /// 暗色环境主色（Arcane Phosphor 荧光）
    static let emeraldBright = Color(hex: 0x34D399)
    /// 实心填充/徽章（双模式通用）
    static let emeraldSolid = Color(hex: 0x10B981)

    // ── 暗色表面 ──
    static let darkBackground = Color(hex: 0x101419)
    static let darkSurfaceContainer = Color(hex: 0x181C21)
    static let darkSurfaceHigh = Color(hex: 0x262A30)
    static let darkOnSurface = Color(hex: 0xE0E2EA)
    static let darkOnSurfaceVariant = Color(hex: 0x94A3B8)
    static let darkOutline = Color(hex: 0x2E343C)

    // ── 亮色表面（晨雾纸墨）──
    static let lightText = Color(hex: 0x23281F)
    static let lightMuted = Color(hex: 0x8A9188)
    static let lightBackground = Color(hex: 0xFBFCFA)
    static let lightSidebar = Color(hex: 0xF1F4EF)
    static let lightOutline = Color(hex: 0xD8DED6)

    // ── scheme-aware 取用 ──

    static func primary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? emeraldBright : emerald
    }
    static func success(_ scheme: ColorScheme) -> Color { primary(scheme) }
    static func warning(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFBBF24) : Color(hex: 0xB45309)
    }
    static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xF87171) : Color(hex: 0xB91C1C)
    }
    static func info(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x60A5FA) : Color(hex: 0x2563EB)
    }
    static func onSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? darkOnSurface : lightText
    }
    static func muted(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? darkOnSurfaceVariant : lightMuted
    }
    static func surfaceContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? darkSurfaceContainer : Color.black.opacity(0.035)
    }
    static func surfaceHigh(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? darkSurfaceHigh : Color.black.opacity(0.05)
    }
    /// 发丝线描边
    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? darkOutline : Color.black.opacity(0.08)
    }
    /// 设置窗/大面板基底
    static func panelBase(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x101116) : lightBackground
    }
    /// 设置窗侧栏
    static func panelSidebar(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x0A0B0E) : lightSidebar
    }
    /// 浮层玻璃底（状态菜单/Toast/Dock 托盘）
    static func glassFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x14161F).opacity(0.94) : Color.white.opacity(0.93)
    }
    /// 浮层玻璃描边
    static func glassBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.1) : Color.black.opacity(0.1)
    }

    /// 面板底衬（奥术夜幕/黎明：顶部极光渐变 + 基底色，垫在材质后透出）
    static func panelAurora(_ scheme: ColorScheme) -> some View {
        let base = scheme == .dark ? Color(hex: 0x101419) : lightBackground
        let glowTop = scheme == .dark ? Color(hex: 0x17362B) : Color(hex: 0xD9EBDB)
        return ZStack {
            base
            LinearGradient(colors: [glowTop.opacity(scheme == .dark ? 0.85 : 0.65),
                                    base.opacity(0)],
                           startPoint: UnitPoint(x: 0.5, y: 0),
                           endPoint: UnitPoint(x: 0.5, y: 0.5))
        }
    }

    /// 渐变发丝描边（顶部祖母绿 → 底部近乎透明）
    static func panelGradientBorder(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: [primary(scheme).opacity(0.35), primary(scheme).opacity(0.04)],
                       startPoint: .top, endPoint: .bottom)
    }

    // ── 字体（品牌=衬线 New York；正文=SF；数据/键帽=mono。自定义字体落地时只改此处）──

    static func brandFont(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    // ── 圆角/间距 token（新代码使用；存量按触碰渐进收敛）──
    static let radiusS: CGFloat = 5
    static let radiusM: CGFloat = 8
    static let radiusL: CGFloat = 12
    static let radiusXL: CGFloat = 16

    // ── AppKit 手绘取用（状态菜单/晾衣绳/长截图等 NSView 场景）──

    /// 当前是否暗色外观（跟随系统与设置里的外观选择）
    static func currentIsDark() -> Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// 荧光强调色（描边/文字点缀）
    static func nsAccent(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor(calibratedRed: 0.31, green: 0.87, blue: 0.64, alpha: alpha)
             : NSColor(srgbRed: 0.137, green: 0.518, blue: 0.357, alpha: alpha)   // #23845B
    }
    /// 荧光弱化文字（比强调色更亮一档，用于暗底上的绿字）
    static func nsAccentBright(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor(calibratedRed: 0.45, green: 0.93, blue: 0.71, alpha: alpha)
             : NSColor(srgbRed: 0.02, green: 0.588, blue: 0.412, alpha: alpha)    // #059669
    }
    /// 实心填充（徽章/开关/选中胶囊）
    static func nsSolid(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: alpha)          // #10B981
    }
    /// 危险/破坏性
    static func nsDanger(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor(srgbRed: 1, green: 0.55, blue: 0.5, alpha: alpha)
             : NSColor(srgbRed: 0.737, green: 0.11, blue: 0.11, alpha: alpha)     // #BC1C1C
    }
    /// 主文字
    static func nsTitle(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor(calibratedWhite: 0.9, alpha: alpha)
             : NSColor(srgbRed: 0.137, green: 0.157, blue: 0.122, alpha: alpha)   // #23281F
    }
    /// 弱文字
    static func nsMuted(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor(calibratedWhite: 0.45, alpha: alpha)
             : NSColor(srgbRed: 0.54, green: 0.57, blue: 0.53, alpha: alpha)      // #8A9188
    }
    /// 玻璃底
    static func nsGlassFill(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor(calibratedRed: 0.078, green: 0.086, blue: 0.122, alpha: 0.94 * alpha)
             : NSColor.white.withAlphaComponent(0.93 * alpha)
    }
    /// WP11.1 设置窗 featured 导航选中文字色（spec §10：暗 #8CF0CB / 亮 #0C5B3C）
    static func navFeaturedText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x8CF0CB) : Color(hex: 0x0C5B3C)
    }
    /// 玻璃描边（AppKit 手绘侧镜像 glassBorder(scheme)：dark=white10% / light=black12%）
    static func nsGlassBorder(dark: Bool, alpha: CGFloat = 1) -> NSColor {
        dark ? NSColor.white.withAlphaComponent(0.10 * alpha)
             : NSColor.black.withAlphaComponent(0.12 * alpha)
    }
}

// MARK: - 物理件色板（拍立得相纸/夹子/麻绳/木钉：纯装饰实物，恒定不随亮暗翻转）
// NSColor 常量为真值；SwiftUI 侧 Color(nsColor:) 派生（calibrated 与 sRGB 的极轻微
// 色变是修正不是回归）。ShellDock / SettingsController 预览 / Clothesline 三处同源。

enum RubickPhysical {
    // ── NSColor 真值 ──
    static let nsPolaroidPaper = NSColor(calibratedRed: 0.984, green: 0.976, blue: 0.961, alpha: 1)
    static let nsPolaroidPaperStroke = NSColor.black.withAlphaComponent(0.18)
    static let nsPolaroidEdge = NSColor(calibratedRed: 0.918, green: 0.898, blue: 0.867, alpha: 1)
    static let nsCaptionText = NSColor(calibratedRed: 0.1, green: 0.1, blue: 0.1, alpha: 1)
    static let nsCaptionMeta = NSColor(calibratedRed: 0.4, green: 0.4, blue: 0.4, alpha: 1)
    /// 黄铜夹三段基色（Clothesline 的 dim 罩减算式在调用侧：r/g +0.04 提亮、b 不提）
    static let nsClipBrassBody = NSColor(calibratedRed: 0.93, green: 0.80, blue: 0.42, alpha: 1)
    static let nsClipBrassMid = NSColor(calibratedRed: 0.72, green: 0.55, blue: 0.17, alpha: 1)
    static let nsClipBrassBase = NSColor(calibratedRed: 0.40, green: 0.29, blue: 0.08, alpha: 1)
    /// 麻绳三股 + 捻痕
    static let nsHempRope = NSColor(calibratedRed: 0.56, green: 0.48, blue: 0.34, alpha: 1)
    static let nsHempRopeDark = NSColor(calibratedRed: 0.38, green: 0.30, blue: 0.18, alpha: 1)
    static let nsHempRopeLight = NSColor(calibratedRed: 0.79, green: 0.71, blue: 0.55, alpha: 1)
    static let nsHempTick = NSColor(calibratedRed: 0.30, green: 0.23, blue: 0.13, alpha: 1)
    /// 木钉系（钉顶渐变 / 钉底 / 预览钉体 / 预览圈边）
    static let nsPegWoodTop = NSColor(calibratedRed: 0.88, green: 0.74, blue: 0.34, alpha: 1)
    static let nsPegWoodBase = NSColor(calibratedRed: 0.42, green: 0.31, blue: 0.08, alpha: 1)
    static let nsPegWood = NSColor(calibratedRed: 0.55, green: 0.33, blue: 0.12, alpha: 1)
    static let nsPegWoodRim = NSColor(calibratedRed: 0.85, green: 0.64, blue: 0.25, alpha: 1)

    // ── SwiftUI 派生（值随 NSColor 真值）──
    static var polaroidPaper: Color { Color(nsColor: nsPolaroidPaper) }
    static var polaroidPaperStroke: Color { Color(nsColor: nsPolaroidPaperStroke) }
    static var captionText: Color { Color(nsColor: nsCaptionText) }
    static var captionMeta: Color { Color(nsColor: nsCaptionMeta) }
    /// 夹子渐变（铬为中性白系不走 NSColor；祖母绿珐琅与黄铜以 NSColor 真值派生）
    static var clipChrome: LinearGradient {
        LinearGradient(colors: [Color(white: 0.88), Color(white: 0.6)], startPoint: .top, endPoint: .bottom)
    }
    static var clipEmerald: LinearGradient {
        LinearGradient(colors: [Color(nsColor: RubickTheme.nsSolid(dark: true)),
                                Color(nsColor: RubickTheme.nsSolid(dark: true)).opacity(0.55)],
                       startPoint: .top, endPoint: .bottom)
    }
    static var clipBrass: LinearGradient {
        LinearGradient(colors: [Color(nsColor: nsPegWoodTop), Color(nsColor: nsClipBrassMid)],
                       startPoint: .top, endPoint: .bottom)
    }
    static var hempRope: Color { Color(nsColor: nsHempRope) }
    static var hempRopeDark: Color { Color(nsColor: nsHempRopeDark) }
    static var hempRopeLight: Color { Color(nsColor: nsHempRopeLight) }
    static var pegWood: Color { Color(nsColor: nsPegWood) }
    static var pegWoodRim: Color { Color(nsColor: nsPegWoodRim) }
}

// MARK: - 签名缘光（WP11.1：一条光线贯穿——顶部缘光 hairline + 底部环境辉光）

struct RimSignatureModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                // 顶部缘光 hairline：左右 inset 14、中心主色 0.5 渐变
                LinearGradient(colors: [.clear,
                                        Color(nsColor: RubickTheme.nsAccent(dark: scheme == .dark, alpha: 0.5)),
                                        .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(height: 1)
                    .padding(.horizontal, 14)
            }
            .overlay(alignment: .bottom) {
                // 底部环境辉光：26px、主色 7%
                LinearGradient(colors: [Color(nsColor: RubickTheme.nsAccent(dark: scheme == .dark, alpha: 0.07)), .clear],
                               startPoint: .bottom, endPoint: .top)
                    .frame(height: 26)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    /// 签名缘光（WP11.1）：面板类界面统一使用（主面板除外，已有渐变描边）
    func rimSignature() -> some View { modifier(RimSignatureModifier()) }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255.0,
                  green: Double((hex >> 8) & 0xFF) / 255.0,
                  blue: Double(hex & 0xFF) / 255.0,
                  opacity: 1.0)
    }
}

// MARK: - 法术槽卡片（列表行：空闲全透明，悬停浅洗底，选中=左缘祖母绿渐变条 + 淡绿洗底）

struct SpellSlotModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var hovering: Bool
    var selected: Bool
    var cornerRadius: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(slotFill)
            )
            .overlay(alignment: .leading) {
                if selected {
                    // 法术槽：左缘渐变细条（唯一强识别符号）
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(LinearGradient(colors: [RubickTheme.primary(scheme),
                                                      RubickTheme.primary(scheme).opacity(0.12)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: 3)
                        .padding(.vertical, 7)
                        .padding(.leading, 2)
                }
            }
    }

    private var slotFill: Color {
        if selected { return RubickTheme.primary(scheme).opacity(scheme == .dark ? 0.10 : 0.05) }
        if hovering { return RubickTheme.surfaceHigh(scheme).opacity(0.55) }
        return .clear
    }
}

extension View {
    /// 面板列表行专用（v4 奥术纸墨选中语言）
    func spellSlot(hovering: Bool, selected: Bool, cornerRadius: CGFloat = 8) -> some View {
        modifier(SpellSlotModifier(hovering: hovering, selected: selected, cornerRadius: cornerRadius))
    }

}

// MARK: - 机械键帽（Arcane Obsidian 特征件：快捷键真实按键质感）

struct Keycap: View {
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(RubickTheme.onSurface(scheme).opacity(0.9))
            .padding(.horizontal, 6)
            .frame(minHeight: 20)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(keyFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(keyBorder, lineWidth: 1)
            )
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.black.opacity(0.4)).frame(height: 1).blur(radius: 0.5)
            }
    }

    private var keyFill: Color {
        scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.05)
    }
    private var keyBorder: Color {
        scheme == .dark ? Color.white.opacity(0.12) : RubickTheme.hairline(scheme)
    }
}
