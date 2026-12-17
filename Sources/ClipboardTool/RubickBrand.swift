import AppKit
import SwiftUI

/// One line emblem shared by the menu bar, settings and packaged app icon.
enum RubickBrand {
    /// 展示版本号：Bundle 取值失败回落“开发版”（全项目唯一版本文案来源）
    static var displayVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "开发版"
    }

    private static let appLogo: NSImage? = {
        Bundle.main.url(forResource: "AppIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:))
            ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
    }()

    private static let menuLogo: NSImage? = {
        Bundle.main.url(forResource: "menuGlyph", withExtension: "png").flatMap(NSImage.init(contentsOf:))
            ?? appLogo
    }()

    static func image(size: CGFloat, appIcon: Bool = false) -> NSImage {
        if let logo = appLogo {
            return resized(logo, to: size)
        }
        return fallback(size: size)
    }

    /// 菜单栏用单独裁好的 18pt/2x 品牌图；找不到资源时退回应用大图
    static func menuBarImage(size: CGFloat) -> NSImage {
        if let logo = menuLogo {
            return resized(logo, to: size)
        }
        return fallback(size: size)
    }

    private static func resized(_ source: NSImage, to size: CGFloat) -> NSImage {
        let copy = (source.copy() as? NSImage) ?? source
        copy.size = NSSize(width: size, height: size)
        copy.isTemplate = false
        copy.accessibilityDescription = "拉比克"
        return copy
    }

    /// 脱离 app bundle（测试/裸 swift run）时的兜底，不让品牌入口空白
    private static func fallback(size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { bounds in
            let rect = bounds.insetBy(dx: bounds.width * 0.04, dy: bounds.height * 0.04)
            NSColor(srgbRed: 0.06, green: 0.34, blue: 0.24, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.22, yRadius: rect.width * 0.22).fill()
            if let symbol = NSImage(systemSymbolName: "eye.fill", accessibilityDescription: "拉比克") {
                let side = bounds.width * 0.34
                let tr = NSAffineTransform()
                tr.translateX(by: (bounds.width - side) / 2, yBy: (bounds.height - side) / 2)
                tr.concat()
                symbol.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "拉比克"
        return image
    }
}

struct RubickEmblem: View {
    var size: CGFloat = 28
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Image(nsImage: RubickBrand.image(size: max(size * 2, 64)))
            .resizable().frame(width: size, height: size)
            .foregroundStyle(RubickTheme.primary(scheme))
            .accessibilityLabel("拉比克")
    }
}

/// A real behind-window material, so the desktop remains visible through settings.
struct SettingsBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
