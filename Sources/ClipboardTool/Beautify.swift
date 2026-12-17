import AppKit
import SwiftUI

// MARK: - 截图美化（导出加壳：圆角 + 柔和阴影 + 纯色/渐变背景）
// 单源渲染器：弹层预览与最终导出共用同一实现，避免“预览对、成品错”。

struct BeautifyOptions: Equatable {
    enum Background: String, CaseIterable, Identifiable {
        case none, white, black, aurora, dusk
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: return "无"
            case .white: return "白"
            case .black: return "黑"
            case .aurora: return "极光"
            case .dusk: return "暮色"
            }
        }
    }

    static let cornerRadii: [CGFloat] = [0, 12, 20]

    var cornerRadius: CGFloat = 0
    var shadow: Bool = false
    var background: Background = .none

    /// 有背景时留出画布边距；仅阴影时留出阴影空间。
    var padding: CGFloat {
        if background != .none { return shadow ? 36 : 28 }
        return shadow ? 36 : 0   // 26pt 模糊 + 10pt 下沉，边距过小会切掉阴影
    }

    var isIdentity: Bool { cornerRadius == 0 && !shadow && background == .none }
}

final class BeautifySettings: ObservableObject {
    static let shared = BeautifySettings()

    @Published var cornerRadius: CGFloat {
        didSet { UserDefaults.standard.set(Double(cornerRadius), forKey: "beautify.cornerRadius") }
    }
    @Published var shadow: Bool {
        didSet { UserDefaults.standard.set(shadow, forKey: "beautify.shadow") }
    }
    @Published var background: BeautifyOptions.Background {
        didSet { UserDefaults.standard.set(background.rawValue, forKey: "beautify.background") }
    }

    var options: BeautifyOptions {
        BeautifyOptions(cornerRadius: cornerRadius, shadow: shadow, background: background)
    }

    private init() {
        let d = UserDefaults.standard
        cornerRadius = CGFloat(d.object(forKey: "beautify.cornerRadius") as? Double ?? 0)
        shadow = d.object(forKey: "beautify.shadow") as? Bool ?? false
        background = BeautifyOptions.Background(rawValue: d.string(forKey: "beautify.background") ?? "") ?? .none
    }
}

enum BeautifyRenderer {
    static func render(_ image: NSImage, options: BeautifyOptions) -> NSImage {
        guard !options.isIdentity else { return image }
        let pad = options.padding
        let outSize = CGSize(width: image.size.width + pad * 2, height: image.size.height + pad * 2)
        guard outSize.width > 0, outSize.height > 0 else { return image }

        let scale = image.cgImage().map { CGFloat($0.width) / max(image.size.width, 1) } ?? 1
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: max(Int((outSize.width * scale).rounded()), 1),
                                   pixelsHigh: max(Int((outSize.height * scale).rounded()), 1),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep else { return image }
        rep.size = outSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return image }

        let canvas = CGRect(origin: .zero, size: outSize)
        drawBackground(options.background, in: canvas)

        let content = CGRect(x: pad, y: pad, width: image.size.width, height: image.size.height)
        let radius = min(options.cornerRadius, min(content.width, content.height) / 2)
        let path = CGPath(roundedRect: content, cornerWidth: radius, cornerHeight: radius, transform: nil)

        if let cg = image.cgImage() {
            ctx.saveGState()
            if options.shadow {
                ctx.setShadow(offset: CGSize(width: 0, height: -10),
                              blur: 26, color: CGColor(gray: 0, alpha: 0.38))
            }
            // 透明图层让阴影包住圆角裁切结果，而不是被裁切区域一起裁掉。
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.addPath(path)
            ctx.clip()
            ctx.draw(cg, in: content)
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        let out = NSImage(size: outSize)
        out.addRepresentation(rep)
        return out
    }

    private static func drawBackground(_ background: BeautifyOptions.Background, in rect: CGRect) {
        switch background {
        case .none:
            return
        case .white:
            NSColor.white.setFill()
            NSBezierPath(rect: rect).fill()
        case .black:
            NSColor(calibratedWhite: 0.035, alpha: 1).setFill()
            NSBezierPath(rect: rect).fill()
        case .aurora:
            NSGradient(colors: [
                NSColor(srgbRed: 0.04, green: 0.42, blue: 0.36, alpha: 1),
                NSColor(srgbRed: 0.06, green: 0.18, blue: 0.37, alpha: 1),
                NSColor(srgbRed: 0.36, green: 0.20, blue: 0.62, alpha: 1)
            ])?.draw(in: rect, angle: -38)
        case .dusk:
            NSGradient(colors: [
                NSColor(srgbRed: 0.96, green: 0.55, blue: 0.31, alpha: 1),
                NSColor(srgbRed: 0.55, green: 0.24, blue: 0.55, alpha: 1),
                NSColor(srgbRed: 0.13, green: 0.13, blue: 0.34, alpha: 1)
            ])?.draw(in: rect, angle: -38)
        }
    }
}

/// 两个标注编辑器共用的美化设置弹层：选项持久化，预览走最终导出渲染器。
struct BeautifyPopover: View {
    let sourceImage: NSImage
    @ObservedObject private var settings = BeautifySettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                Text("截图美化").font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            Image(nsImage: preview)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(maxWidth: 320, maxHeight: 210)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.25)))
            Picker("圆角", selection: $settings.cornerRadius) {
                ForEach(BeautifyOptions.cornerRadii, id: \.self) { radius in
                    Text(radius == 0 ? "无" : "半径 \(Int(radius))").tag(radius)
                }
            }
            .pickerStyle(.segmented)
            Toggle("柔和阴影", isOn: $settings.shadow)
            Picker("背景", selection: $settings.background) {
                ForEach(BeautifyOptions.Background.allCases) { background in
                    Text(background.title).tag(background)
                }
            }
            .pickerStyle(.segmented)
            Text("设置会记住；预览与导出使用同一渲染器。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 360)
    }

    private var preview: NSImage {
        BeautifyRenderer.render(sourceImage, options: settings.options)
    }
}
