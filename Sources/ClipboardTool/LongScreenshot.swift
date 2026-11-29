import AppKit
import CoreGraphics
import os
import ScreenCaptureKit

// MARK: - 长截图（⌘⇧L 手动 / 菜单「长截图（自动滚动）」）
// 手动模式：全局监听滚轮事件的精确像素增量（不靠图像匹配），用户自己控制滚动节奏；
// 自动模式：程序注入整数行滚动 + 剖面相关对齐。HUD 实时预览，单击完成，Esc 取消。

/// 文件落盘诊断：unified log 对 info/notice 级不可靠（不落盘），文件版一查一个准。
enum FileTrace {
    static let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rubick-trace.txt")
    static func log(_ line: String) {
        let stamped = Date().formatted(date: .omitted, time: .standard) + "  " + line + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            handle.write(stamped.data(using: .utf8)!)
        } else {
            try? stamped.data(using: .utf8)?.write(to: url)
        }
    }
}

/// 长截图进度 HUD：区域下方控制条 + 右侧实时拼接预览条。
/// 面板都在选区矩形之外，不会被拍进帧里；非激活、不拦截鼠标。
/// 滚动控制模式：手动 = 用户自己滚页面（默认，由人控制）；自动 = 程序按所选方向注入滚动（WP12 微信式）。
enum LongShotMode { case manual, auto }

// MARK: - 状态机（WP12.2 微信式方向控制；引擎接线在 12.3）
// idle → running(dir) ⇄ paused；running(dir) → edge(dir)（该方向到底/到顶自动停）。
// edge 只允许换向重启（另一方向）或完成；paused 的「继续」回 lastDirection。

enum LongShotState: Equatable {
    case idle
    case running(StitchDirection)
    case paused
    case edge(StitchDirection)
}

/// 控制条按钮动作（控制条 → LongScreenshot 控制器）
enum LongShotBarAction {
    case direction(StitchDirection)
    case pauseResume
    case finish
    case cancel
}

struct LongShotStateMachine {
    private(set) var state: LongShotState = .idle
    /// 暂停后「继续」回到的方向
    private(set) var lastDirection: StitchDirection = .down

    /// 方向按钮：idle / paused / edge(另一方向) 可启动；running 与 edge(同向) 拒绝
    mutating func start(_ d: StitchDirection) -> Bool {
        switch state {
        case .idle, .paused:
            state = .running(d); lastDirection = d; return true
        case .running:
            return false
        case .edge(let e):
            guard e != d else { return false }
            state = .running(d); lastDirection = d; return true
        }
    }

    /// 暂停 ⇄ 继续（继续回 lastDirection）
    mutating func togglePause() -> Bool {
        switch state {
        case .running(let d):
            lastDirection = d; state = .paused; return true
        case .paused:
            state = .running(lastDirection); return true
        case .idle, .edge:
            return false
        }
    }

    /// 反向 = 暂停后换向（running(d) → running(d')，d'≠d）
    mutating func reverse(_ d: StitchDirection) -> Bool {
        guard case .running(let cur) = state, cur != d else { return false }
        state = .running(d); lastDirection = d; return true
    }

    /// 对齐引擎判定该方向已到底/到顶 → 自动停止采集
    mutating func markEdge(_ d: StitchDirection) -> Bool {
        guard case .running(let cur) = state, cur == d else { return false }
        state = .edge(d); return true
    }

    /// 完成：任意态允许（idle = 仅首帧）
    mutating func finish() -> Bool { true }
}

final class LongShotHUD {
    static let shared = LongShotHUD()
    private var pillPanel: NSPanel?
    private var stripPanel: NSPanel?
    private var barView: LongShotControlBarView?
    private var stripView: LongShotStripView?
    private var tick: Timer?
    private(set) var mode: LongShotMode = .manual
    /// 控制条动作出口（LongScreenshot 控制器接线）
    var onBarAction: ((LongShotBarAction) -> Void)?

    private init() {}

    func show(rect: CGRect, screen: NSScreen) {
        hide()
        let screenFrame = screen.frame
        // 控制条：默认在区域下方 16pt，贴底时翻到区域上方；水平夹紧屏内。
        let pillSize = CGSize(width: 560, height: 46)
        let pillX = min(max(rect.midX - pillSize.width / 2, screenFrame.minX + 12), screenFrame.maxX - pillSize.width - 12)
        var pillY = rect.minY - pillSize.height - 18
        if pillY < screenFrame.minY + 8 { pillY = rect.maxY + 18 }
        let pillFrame = CGRect(x: pillX, y: pillY, width: pillSize.width, height: pillSize.height)
        let pv = LongShotControlBarView(frame: CGRect(origin: .zero, size: pillSize))
        pv.onAction = { [weak self] action in self?.onBarAction?(action) }
        let pp = Self.makePanel(frame: pillFrame)
        pp.acceptsMouseMovedEvents = true
        pp.contentView = pv
        pp.orderFrontRegardless()
        pillPanel = pp; barView = pv

        // 拼接预览条：区域右侧 22pt（放不下换左侧），高度贴合区域并钳到屏内。
        let stripWidth: CGFloat = 280
        let stripHeight = min(max(rect.height, 260), screen.visibleFrame.height - 60)
        var stripX = rect.maxX + 22
        if stripX + stripWidth > screenFrame.maxX - 12 { stripX = rect.minX - stripWidth - 22 }
        let stripY = min(max(screen.visibleFrame.minY + 20, rect.minY), screen.visibleFrame.maxY - stripHeight)
        let stripFrame = CGRect(x: stripX, y: stripY, width: stripWidth, height: stripHeight)
        let sv = LongShotStripView(frame: CGRect(origin: .zero, size: stripFrame.size))
        let sp = Self.makePanel(frame: stripFrame)
        sp.contentView = sv
        sp.orderFrontRegardless()
        stripPanel = sp; stripView = sv

        tick = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak pv] _ in pv?.phase += 1 }
        tick?.tolerance = 0.03
        RunLoop.main.add(tick!, forMode: .common)
        setMode(mode)
    }

    func setMode(_ m: LongShotMode) {
        mode = m
        barView?.mode = m
        stripView?.mode = m
    }

    /// 状态机状态推送到控制条 + 预览条（edge 徽章文案）
    func setState(_ s: LongShotState) {
        barView?.state = s
        stripView?.edgeText = Self.edgeLabel(s)
    }

    private static func edgeLabel(_ s: LongShotState) -> String? {
        switch s {
        case .edge(.down): return "已到底"
        case .edge(.up): return "已到顶"
        default: return nil
        }
    }

    private static func makePanel(frame: CGRect) -> NSPanel {
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.level = .floating; p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        return p
    }

    func update(frames: Int, totalPx: Int, percent: Double, preview: CGImage?) {
        barView?.stitchedCount = frames
        stripView?.update(preview: preview, percent: percent, totalPx: totalPx)
    }

    func hide() {
        tick?.invalidate(); tick = nil
        pillPanel?.orderOut(nil); stripPanel?.orderOut(nil)
        pillPanel = nil; stripPanel = nil; barView = nil; stripView = nil
    }
}

/// 控制条（WP12.2 微信式方向控制）：玻璃底 + 签名缘光 + 状态驱动按钮（mouseDown 命中 + hover 提亮）。
/// idle=选方向 / running=反向·暂停·完成 / paused=方向·继续·完成 / edge=徽章+另一方向·完成；
/// 手动模式=提示+完成/Esc（滚动节奏归用户）。面板 nonactivating，不抢焦点。
final class LongShotControlBarView: NSView {
    var state: LongShotState = .idle { didSet { needsDisplay = true } }
    var mode: LongShotMode = .manual { didSet { needsDisplay = true } }
    var stitchedCount = 0 { didSet { needsDisplay = true } }
    var phase: CGFloat = 0 { didSet { needsDisplay = true } }
    var onAction: ((LongShotBarAction) -> Void)?

    override var isFlipped: Bool { true }

    private static let btnFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    private struct BarButton {
        let action: LongShotBarAction
        let label: String
        let enabled: Bool
        let featured: Bool   // 完成 = featured 语言（主操作）
    }
    private struct LaidButton { let button: BarButton; let rect: NSRect }

    private var buttons: [BarButton] {
        if mode == .manual {
            // 手动滚轮为主（用户裁决 2026-11-29）；方向按钮 = 切自动注入
            return [BarButton(action: .direction(.up), label: "▲ 自动上滚", enabled: true, featured: false),
                    BarButton(action: .direction(.down), label: "▼ 自动下滚", enabled: true, featured: false),
                    BarButton(action: .finish, label: "✓ 完成 ⏎", enabled: true, featured: true),
                    BarButton(action: .cancel, label: "✕ Esc", enabled: true, featured: false)]
        }
        switch state {
        case .idle:
            return [BarButton(action: .direction(.up), label: "▲ 上滚", enabled: true, featured: false),
                    BarButton(action: .direction(.down), label: "▼ 下滚", enabled: true, featured: false),
                    BarButton(action: .finish, label: "✓ 完成 ⏎", enabled: true, featured: true),
                    BarButton(action: .cancel, label: "✕ Esc", enabled: true, featured: false)]
        case .running(let d):
            let other: StitchDirection = d == .down ? .up : .down
            return [BarButton(action: .direction(other), label: other == .up ? "反向 ▲" : "反向 ▼", enabled: true, featured: false),
                    BarButton(action: .pauseResume, label: "‖ 暂停", enabled: true, featured: false),
                    BarButton(action: .finish, label: "✓ 完成 ⏎", enabled: true, featured: true)]
        case .paused:
            return [BarButton(action: .direction(.up), label: "▲ 上滚", enabled: true, featured: false),
                    BarButton(action: .direction(.down), label: "▼ 下滚", enabled: true, featured: false),
                    BarButton(action: .pauseResume, label: "▶ 继续", enabled: true, featured: false),
                    BarButton(action: .finish, label: "✓ 完成 ⏎", enabled: true, featured: true)]
        case .edge(let d):
            let other: StitchDirection = d == .down ? .up : .down
            return [BarButton(action: .direction(other), label: other == .up ? "▲ 上滚" : "▼ 下滚", enabled: true, featured: false),
                    BarButton(action: .finish, label: "✓ 完成 ⏎", enabled: true, featured: true)]
        }
    }

    private var edgeBadge: String? {
        switch state {
        case .edge(.down): return "已到底"
        case .edge(.up): return "已到顶"
        default: return nil
        }
    }

    private var statusText: String {
        if mode == .manual {
            return stitchedCount == 0 ? "滚动滚轮开始拼接 · 或点方向自动滚动"
                                      : "滚动滚轮拼接中 · 已拼 \(stitchedCount) 屏"
        }
        switch state {
        case .idle: return "选择滚动方向开始拼接"
        case .running: return "自动滚动中 · 已拼 \(stitchedCount) 屏"
        case .paused: return "已暂停 · 已拼 \(stitchedCount) 屏"
        case .edge: return "已拼 \(stitchedCount) 屏"
        }
    }

    private var isSpinning: Bool {
        if case .running = state, mode == .auto { return true }
        return false
    }

    private var hoveredRect: NSRect?
    private var tracking: NSTrackingArea?

    // ── 布局：按钮从右往左排；edge 徽章再往左（非交互）──
    private func layoutButtons() -> (buttons: [LaidButton], badgeRect: NSRect?) {
        var laid: [LaidButton] = []
        var edge = bounds.maxX - 16
        for b in buttons.reversed() {
            let tw = (b.label as NSString).size(withAttributes: [.font: Self.btnFont]).width
            let rect = CGRect(x: edge - tw - 22, y: (bounds.height - 27) / 2, width: tw + 22, height: 27)
            laid.append(LaidButton(button: b, rect: rect))
            edge = rect.minX - 8
        }
        var badgeRect: NSRect? = nil
        if let badge = edgeBadge {
            let tw = (badge as NSString).size(withAttributes: [.font: Self.btnFont]).width
            badgeRect = CGRect(x: edge - tw - 18, y: (bounds.height - 24) / 2, width: tw + 18, height: 24)
        }
        return (laid.reversed(), badgeRect)
    }

    override func draw(_ dirtyRect: NSRect) {
        // 玻璃底 + 签名缘光
        let path = NSBezierPath(roundedRect: bounds, xRadius: 13, yRadius: 13)
        RubickTheme.nsGlassFill(dark: true).setFill(); path.fill()
        RubickTheme.nsGlassBorder(dark: true).setStroke(); path.lineWidth = 1; path.stroke()
        RimSignatureNS.draw(in: bounds, dark: true)

        // running 小转弧（自动采集中）
        if isSpinning {
            let center = CGPoint(x: 26, y: bounds.height / 2)
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: 7, startAngle: phase * 240, endAngle: phase * 240 + 270, clockwise: false)
            RubickTheme.nsAccent(dark: true).setStroke()
            arc.lineWidth = 2.2; arc.lineCapStyle = .round; arc.stroke()
        }
        // 状态文字
        let textX: CGFloat = isSpinning ? 42 : 18
        (statusText as NSString).draw(at: CGPoint(x: textX, y: bounds.height / 2 - 8), withAttributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 1)
        ])

        let (laid, badgeRect) = layoutButtons()
        for item in laid {
            drawButton(item.button, rect: item.rect, hovered: item.rect == hoveredRect)
        }
        if let br = badgeRect, let badge = edgeBadge {
            let p = NSBezierPath(roundedRect: br, xRadius: 12, yRadius: 12)
            RubickTheme.nsSolid(dark: true, alpha: 0.18).setFill(); p.fill()
            RubickTheme.nsAccent(dark: true, alpha: 0.45).setStroke(); p.lineWidth = 1; p.stroke()
            let size = (badge as NSString).size(withAttributes: [.font: Self.btnFont])
            (badge as NSString).draw(at: CGPoint(x: br.midX - size.width / 2, y: br.midY - size.height / 2 + 1),
                                     withAttributes: [.font: Self.btnFont, .foregroundColor: RubickTheme.nsAccentBright(dark: true)])
        }
    }

    private func drawButton(_ b: BarButton, rect: NSRect, hovered: Bool) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        if b.featured {
            RubickTheme.nsSolid(dark: true, alpha: hovered ? 0.30 : 0.20).setFill(); path.fill()
            RubickTheme.nsAccent(dark: true, alpha: hovered ? 0.7 : 0.5).setStroke(); path.lineWidth = 1; path.stroke()
        } else {
            NSColor(calibratedWhite: 1, alpha: hovered ? 0.11 : 0.08).setFill(); path.fill()
            NSColor(calibratedWhite: 1, alpha: hovered ? 0.18 : 0.13).setStroke(); path.lineWidth = 1; path.stroke()
        }
        let size = (b.label as NSString).size(withAttributes: [.font: Self.btnFont])
        let textColor = b.featured ? RubickTheme.nsAccentBright(dark: true)
                                   : NSColor(calibratedWhite: b.enabled ? 0.9 : 0.45, alpha: 1)
        (b.label as NSString).draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2 + 1),
                                   withAttributes: [.font: Self.btnFont, .foregroundColor: textColor])
    }

    // ── 交互：hover 提亮 + mouseDown 命中（点击只落在按钮上，不再有单击任意处完成）──
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let hit = layoutButtons().buttons.first { $0.rect.contains(p) && $0.button.enabled }?.rect
        if hit != hoveredRect {
            hoveredRect = hit
            needsDisplay = true
            NSCursor.pointingHand.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredRect != nil { hoveredRect = nil; needsDisplay = true }
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let hit = layoutButtons().buttons.first(where: { $0.rect.contains(p) }),
              hit.button.enabled else { return }
        FileTrace.log("控制条点击：\(hit.button.label)")
        onAction?(hit.button.action)
    }
}

/// 拼接预览条：实时缩略图 + 进度条 + 像素总高。
final class LongShotStripView: NSView {
    private var preview: CGImage?
    private var percent: Double = 0
    private var totalPx = 0
    var mode: LongShotMode = .manual { didSet { needsDisplay = true } }
    /// edge 徽章文案（"已到底"/"已到顶"；nil = 无）
    var edgeText: String? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    func update(preview: CGImage?, percent: Double, totalPx: Int) {
        self.preview = preview
        self.percent = percent
        self.totalPx = totalPx
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let panel = bounds
        let path = NSBezierPath(roundedRect: panel, xRadius: 13, yRadius: 13)
        RubickTheme.nsGlassFill(dark: true).setFill(); path.fill()
        RubickTheme.nsGlassBorder(dark: true).setStroke(); path.lineWidth = 1; path.stroke()
        RimSignatureNS.draw(in: panel, dark: true)
        let title = (mode == .auto ? "长截图预览 · 自动" : "长截图预览 · 手动") as NSString
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: RubickTheme.nsAccent(dark: true, alpha: 1)]
        title.draw(at: CGPoint(x: panel.midX - title.size(withAttributes: titleAttrs).width / 2, y: 12), withAttributes: titleAttrs)
        // 预览图（保持宽高比，贴宽绘制；CG 原点在左下，预览从顶端铺起）
        let box = CGRect(x: 12, y: 34, width: panel.width - 24, height: panel.height - 106)
        if let preview {
            let ratio = CGFloat(preview.height) / max(CGFloat(preview.width), 1)
            let drawH = min(box.height, box.width * ratio)
            let drawW = min(box.width, drawH / max(ratio, 0.0001))
            let ctx = NSGraphicsContext.current!.cgContext
            ctx.saveGState()
            NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).addClip()
            ctx.setFillColor(NSColor(calibratedWhite: 0.09, alpha: 1).cgColor)
            ctx.fill(box)
            let drawRect = CGRect(x: box.midX - drawW / 2, y: box.maxY - drawH, width: drawW, height: drawH)
            ctx.draw(preview, in: drawRect)
            ctx.restoreGState()
        } else {
            NSColor(calibratedWhite: 1, alpha: 0.05).setFill()
            NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        }
        // 进度条 + 数据
        let bar = CGRect(x: 12, y: panel.height - 58, width: panel.width - 24, height: 5)
        NSColor(calibratedWhite: 1, alpha: 0.1).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2.5, yRadius: 2.5).fill()
        RubickTheme.nsAccent(dark: true, alpha: 1).setFill()
        NSBezierPath(roundedRect: CGRect(x: bar.minX, y: bar.minY, width: max(4, bar.width * CGFloat(percent)), height: 5), xRadius: 2.5, yRadius: 2.5).fill()
        let info = ("\(Int(percent * 100))% · \(totalPx) px" + (edgeText.map { " · " + $0 } ?? "")) as NSString
        let infoAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: RubickTheme.nsAccent(dark: true, alpha: 1)]
        info.draw(at: CGPoint(x: panel.midX - info.size(withAttributes: infoAttrs).width / 2, y: panel.height - 44), withAttributes: infoAttrs)
    }
}

/// 滚动方向（WP12.1 双向化）：down = 页面向下滚（内容上移，偏移为正）；up = 向上滚（内容下移，偏移为负）
enum StitchDirection { case down, up }

/// 拼接纯函数引擎：在相邻两帧之间做行对齐（可单测）
enum StitchEngine {

    struct Sampler {
        var data: [UInt8]
        let width: Int
        let height: Int
        let bytesPerRow: Int

    init?(image: CGImage) {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let buf = ctx.data else { return nil }
        let ptr = buf.assumingMemoryBound(to: UInt8.self)
        // 实测确认：CGBitmapContext 内存自顶向下（row 0 = 视觉顶行），无需翻转
        self.data = Array(UnsafeBufferPointer(start: ptr, count: w * h * 4))
        self.width = w
        self.height = h
        self.bytesPerRow = w * 4
    }

        /// 取色：hexAt(x,y) 读 RGB（行序自顶向下，见 Sampler 说明）
    func hexAt(_ x: Int, _ y: Int) -> String? {
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let o = y * bytesPerRow + x * 4
        guard o + 2 < data.count else { return nil }
        return String(format: "#%02X%02X%02X", data[o], data[o + 1], data[o + 2])
    }

    /// 位图内存自顶向下：row 0 = 视觉顶行。比对 RG 两通道（灰阶 UI 单通道易误匹配）
        func rowEquals(_ rowA: Int, in a: Sampler, _ rowB: Int, tolerance: Int = 3, step: Int = 11) -> Bool {
            let offA = rowA * bytesPerRow
            let offB = rowB * a.bytesPerRow
            var mismatches = 0
            var x = 0
            while x + 2 < min(bytesPerRow, a.bytesPerRow) {
                if data[offA + x] != a.data[offB + x] || data[offA + x + 1] != a.data[offB + x + 1] {
                    mismatches += 1
                    if mismatches > tolerance { return false }
                }
                x += step * 4
            }
            return true
        }
    }

    /// 返回 next 相对 prev 的滚动行数（带符号）。向下滚 s 行 ⟺ 内容上移，next[r] == prev[r + s]（s>0）；
    /// 向上滚 s 行 ⟺ 内容下移，同式成立且 s<0。0 = 无滚动；nil = 对齐失败。
    /// 锚行镜像：向下避开吸顶条（图顶下方起采）；向上避开吸底条（图底上方止采）。
    /// 限定单方向搜索可避免周期性内容在同余位移上的假对齐。
    static func scrollOffset(prev: Sampler, next: Sampler, maxSearch: Int = 600,
                             stickyHeight: Int = 0, direction: StitchDirection = .down) -> Int? {
        let anchorRows = 30
        let anchorBase = max(40, stickyHeight + 8)
        // 锚行（索引 next 帧行号，步长 3 采 10 行）：down 自图顶 anchorBase 起；up 镜像至图底上方止
        let rows: [Int]
        switch direction {
        case .down:
            rows = Array(stride(from: anchorBase, to: anchorBase + anchorRows, by: 3))
        case .up:
            let bottomEdge = prev.height - anchorBase
            rows = Array(stride(from: max(0, bottomEdge - anchorRows), to: max(0, bottomEdge), by: 3))
        }
        guard let firstAnchor = rows.first, firstAnchor < next.height else { return nil }
        for i in 0...maxSearch {
            let s = direction == .down ? i : -i
            // 越界即停：更大 |s| 同样无效（down 撞图底 / up 撞图顶）
            switch direction {
            case .down:
                guard anchorBase + s + anchorRows < next.height,
                      anchorBase + s + anchorRows < prev.height else { return nil }
            case .up:
                guard firstAnchor + s >= 0 else { return nil }
            }
            var matched = 0
            for r in rows where next.rowEquals(r, in: prev, r + s) { matched += 1 }
            // 10 个锚行里 ≥7 吻合即认为对齐（容忍滚动期间的小动画）
            if matched >= 7 { return s }
        }
        return nil
    }

}

/// 拼接画布几何（WP12.3 双向纯函数，可单测）：positions 带符号（向下正/向上负），
/// 画布覆盖页坐标 [minPos, maxPos + frameH]，y 按 minPos 平移。
enum StitchLayout {

    /// 画布总高：maxPos + frameH − minPos（钳到 ≥ frameH）
    static func totalHeight(positions: [Int], frameH: Int) -> Int {
        guard !positions.isEmpty else { return frameH }
        return max((positions.max() ?? 0) + frameH - (positions.min() ?? 0), frameH)
    }

    /// 帧 i 可见块的 CG 画布 y（bottom-left 原点）：块顶页坐标 = pos + skipTop，
    /// 距画布顶 = (pos + skipTop) − minPos；向下单向时与旧公式 totalH − pos − skip − drawH 逐值相等。
    static func canvasY(pos: Int, minPos: Int, totalH: Int, frameH: Int, skipTop: Int, skipBottom: Int) -> Int {
        totalH - (pos - minPos + skipTop) - (frameH - skipTop - skipBottom)
    }
}


final class LongScreenshot {
    static let shared = LongScreenshot()

    private var running = false
    private var cancelled = false
    private var finishNow = false
    private var clampedToSingleScreen = false
    private var escMonitor: Any?
    private var scrollMonitor: Any?
    private var tapPort: CFMachPort?
    private var tapSource: CFRunLoopSource?
    /// 滚轮回调（静态持有供 C 回调取用；同时只会有一场长截图）
    private static var activeScrollHandler: ((_ deltaY: Double, _ continuous: Bool) -> Void)?
    private static var activeTapPort: CFMachPort?
    private static var scrollEventCount = 0
    private let maxFramesManual = 60
    private let maxFramesAuto = 25
    private var stickyHeight = 0
    /// 吸底区高度（WP12.3：向上方向第 2 帧检测，镜像吸顶）
    private var stickyBottomHeight = 0
    private var mode: LongShotMode = .manual
    /// 手动模式：滚动事件累计的页面滚动位置（px，向下为正 / 向上为负）
    private var manualScrollPx = 0
    /// ±20000 px 保险钳制（WP12.3 双向）
    private var clampedManualPx: Int { max(-20000, min(manualScrollPx, 20000)) }
    /// 已采集帧的滚动位置
    private var framePositions: [Int] = []
    private var captureAnchor = 0
    private var captureScale: CGFloat = 2

    // MARK: - 状态机（WP12.2：控制条 ⇄ 状态机；引擎接线 12.3 收口）
    private var machine = LongShotStateMachine()
    private let stateLock = NSLock()

    private func machineState() -> LongShotState {
        stateLock.lock(); defer { stateLock.unlock() }
        return machine.state
    }

    /// 持锁变更状态机；状态快照在锁内取出、推送在锁外做（NSLock 非重入，
    /// 锁内调 pushState→machineState 会同线程二次加锁自死锁，2026-11-29 用户实测必现）
    @discardableResult
    private func mutateMachine(_ fn: (inout LongShotStateMachine) -> Bool) -> Bool {
        stateLock.lock()
        let ok = fn(&machine)
        let snapshot = machine.state
        stateLock.unlock()
        if ok { pushState(snapshot) }
        return ok
    }

    private func pushState(_ snapshot: LongShotState? = nil) {
        let st = snapshot ?? machineState()
        Task { @MainActor in LongShotHUD.shared.setState(st) }
    }

    /// 控制条动作入口（主线程回调）
    private func handleBarAction(_ action: LongShotBarAction) {
        switch action {
        case .direction(let d):
            // 手动态点方向 = 切自动注入（引擎随 mode 分支；滚轮管线随降级链路回装）
            if mode == .manual {
                mode = .auto
                LongShotHUD.shared.setMode(.auto)
                FileTrace.log("控制条：手动 → 自动，方向 \(d == .down ? "下" : "上")")
            }
            if mutateMachine({ $0.start(d) }) {
                FileTrace.log("控制条：启动方向 \(d == .down ? "下" : "上")")
            }
        case .pauseResume:
            if mutateMachine({ $0.togglePause() }) { FileTrace.log("控制条：暂停/继续") }
        case .finish:
            FileTrace.log("控制条：完成")
            finishNow = true
        case .cancel:
            FileTrace.log("控制条：取消")
            cancelled = true
        }
    }

    private init() {}

    /// 与设置侧 @AppStorage("capture.longShot") 默认值保持一致：未落盘时不得判"关"，
    /// 否则设置里开关显示为开、功能却弹"未开启"（2026-11-28 用户实测踩中）
    var enabled: Bool { UserDefaults.standard.object(forKey: "capture.longShot") as? Bool ?? true }

    /// rect：AppKit 全局坐标（左下原点）的框选区域；mode 本次采集的滚动控制模式
    func start(rect: CGRect, mode requested: LongShotMode = .manual) {
        // 进行中再触发不静默吞掉（此前无声返回，用户感知为"框选出不来"）
        guard !running else {
            Toast.shared.showImportant("已有长截图进行中：⏎ 完成 / Esc 取消后再试")
            return
        }
        defer { if !running { ClotheslineController.shared.resumeAfterCapture() } }
        guard enabled else {
            Toast.shared.showImportant("长截图未开启：设置 → 截图与钉图")
            return
        }
        var rect = rect
        let spanning = NSScreen.screens.filter { $0.frame.intersects(rect) }
        if spanning.count > 1 {
            let c = NSPoint(x: rect.midX, y: rect.midY)
            guard let center = screenContaining(c) else {
                Toast.shared.showImportant("长截图：无法定位所在屏幕")
                return
            }
            rect = rect.intersection(center.frame)
            clampedToSingleScreen = true
        }
        guard let screen = screenContaining(NSPoint(x: rect.midX, y: rect.midY)),
              let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            Toast.shared.showImportant("长截图：无法定位所在屏幕")
            return
        }
        running = true
        mode = requested
        cancelled = false; finishNow = false
        manualScrollPx = 0; captureAnchor = 0; framePositions = []; stickyHeight = 0; stickyBottomHeight = 0
        captureScale = screen.backingScaleFactor
        let displayID = CGDirectDisplayID(num.uint32Value)

        machine = LongShotStateMachine()   // WP12.3：自动模式开局 idle，等控制条选向

        Toast.shared.hide()
        Toast.shared.showLoading("长截图采集中…")
        LongShotHUD.shared.onBarAction = { [weak self] in self?.handleBarAction($0) }
        LongShotHUD.shared.show(rect: rect, screen: screen)
        LongShotHUD.shared.setMode(mode)
        FileTrace.log("start rect=\(NSStringFromRect(rect)) mode=\(mode == .auto ? "auto" : "manual")")

        // ⎋ 取消 / ⏎ 完成（全局监听：采集期间本应用非激活）。
        // WP12.2：单击任意处完成废除（误触灾难），只认【完成】按钮 / ⏎。
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return }
            if event.keyCode == 53 { FileTrace.log("keydown: Esc → 取消"); self.cancelled = true }
            else if event.keyCode == 36 || event.keyCode == 76 { FileTrace.log("keydown: Return → 完成"); self.finishNow = true }
        }
        // 手动模式：滚轮事件精确像素增量——滚动偏移直接度量，零图像匹配
        if mode == .manual { installScrollCapture(rect: rect) }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let result = await self.run(rect: rect, displayID: displayID)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.running = false
                LongShotHUD.shared.hide()
                self.removeScrollCapture()
                ClotheslineController.shared.resumeAfterCapture()
                if let m = self.escMonitor { NSEvent.removeMonitor(m); self.escMonitor = nil }
                switch result {
                case .success(let image):
                    writeImageToPasteboard(image)
                    HistoryStore.shared.addImage(image)
                    let note = self.clampedToSingleScreen ? "（已限制单屏）" : ""
                    Toast.shared.showImportant("长截图完成\(note)（\(Int(image.size.width))×\(Int(image.size.height))）已进剪贴板")
                case .failure(let msg):
                    Toast.shared.showFailure("长截图失败：\(msg)")
                case .cancelled:
                    break
                }
            }
        }
    }

    // MARK: - 滚轮捕获：CGEventTap（listen-only）为主，NSEvent 全局监听为备
    // NSEvent 全局监听在本机收不到滚轮事件（Esc 等 keyDown 正常），Mos/BTT 等滚轮工具均走 EventTap。
    private static let scrollTapCallback: CGEventTapCallBack = { _, type, event, _ in
        switch type {
        case .scrollWheel:
            if let h = activeScrollHandler {
                h(event.getDoubleValueField(.scrollWheelEventDeltaAxis1),
                  event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0)
            }
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port = activeTapPort { CGEvent.tapEnable(tap: port, enable: true) }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    private func installScrollCapture(rect: CGRect) {
        Self.scrollEventCount = 0
        Self.activeScrollHandler = { [weak self] deltaY, continuous in
            guard let self, self.mode == .manual, !self.cancelled, !self.finishNow else { return }
            let loc = NSEvent.mouseLocation
            let inside = rect.insetBy(dx: -40, dy: -40).contains(loc)
            Self.scrollEventCount += 1
            if Self.scrollEventCount <= 6 || Self.scrollEventCount % 40 == 0 {
                FileTrace.log("scroll#\(Self.scrollEventCount) dy=\(deltaY) cont=\(continuous) inside=\(inside) loc=(\(Int(loc.x)),\(Int(loc.y)))")
            }
            guard inside else { return }
            let delta = continuous ? Int(-deltaY * self.captureScale) : Int(-deltaY * 16)
            guard delta != 0 else { return }
            self.manualScrollPx = self.manualScrollPx + delta   // WP12.3 去非负钳制：向上滚为负
        }
        if let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                        options: .listenOnly,
                                        eventsOfInterest: CGEventMask(1 << CGEventType.scrollWheel.rawValue),
                                        callback: Self.scrollTapCallback, userInfo: nil) {
            tapPort = port
            Self.activeTapPort = port
            if let src = CFMachPortCreateRunLoopSource(nil, port, 0) {
                tapSource = src
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            }
            CGEvent.tapEnable(tap: port, enable: true)
            FileTrace.log("滚轮监听：CGEventTap 已装")
        } else {
            FileTrace.log("滚轮监听：CGEventTap 创建失败，退回 NSEvent 全局监听")
            scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                Self.activeScrollHandler?(event.scrollingDeltaY, event.hasPreciseScrollingDeltas)
            }
        }
    }

    private func removeScrollCapture() {
        Self.activeScrollHandler = nil
        Self.activeTapPort = nil
        if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes); tapSource = nil }
        if let port = tapPort { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port); tapPort = nil }
        if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
    }

    private enum Outcome { case success(NSImage); case failure(String); case cancelled }

    private func cropToRect(_ display: CGImage, rect: CGRect, screen: NSScreen) -> CGImage? {
        let scale = CGFloat(display.width) / max(screen.frame.width, 1)
        let localX = rect.minX - screen.frame.minX
        let topDist = screen.frame.maxY - rect.maxY
        let px = (localX * scale).rounded()
        let py = (topDist * scale).rounded()
        let pw = (rect.width * scale).rounded()
        let ph = (rect.height * scale).rounded()
        return display.cropping(to: CGRect(x: px, y: py, width: pw, height: ph))
    }

    private func screenContaining(_ p: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(p) }
    }

    /// 注入一行滚轮（WP12.3 方向化）：down = 负增量（内容上移），up = 正增量（内容下移）。
    /// at：CG 全局坐标（主屏左上原点）——滚轮事件路由给光标所在窗口，光标若停在控制条上
    /// 注入就会打到错误目标（2026-11-29 实测根因），故锚定到选区中心。
    private static func injectWheel(direction: StitchDirection, step: Int, at point: CGPoint) {
        let wheel: Int32 = direction == .down ? -Int32(step) : Int32(step)
        let src = CGEventSource(stateID: .combinedSessionState)
        if let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1,
                            wheel1: wheel, wheel2: 0, wheel3: 0) {
            ev.location = point
            CGWarpMouseCursorPosition(point)
            ev.post(tap: .cghidEventTap)
        }
    }

    /// WP12.3 兜底：注入无进展 → 降手动滚轮模式 + Toast 引导（滚轮回调管线原样复用）
    private func degradeToManual(rect: CGRect, iteration: Int) async {
        mode = .manual
        FileTrace.log("iter \(iteration): 注入无进展 → 降级手动模式")
        await MainActor.run { [weak self] in
            guard let self else { return }
            self.installScrollCapture(rect: rect)
            LongShotHUD.shared.setMode(.manual)
            Toast.shared.showImportant("该应用不响应程序滚动，已切换手动模式：请自行滚动页面")
        }
    }

    private func run(rect: CGRect, displayID: CGDirectDisplayID) async -> Outcome {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map({ CGDirectDisplayID($0.uint32Value) }) == displayID
        }) else { return .failure("找不到目标屏幕") }

        var frames: [(image: CGImage, sampler: StitchEngine.Sampler)] = []
        var positions: [Int] = []
        var lastOffset: Int?
        var alignFailures = 0
        var noProgressTicks = 0    // WP12.3 兜底：首帧后连续无进展计数（6 拍降手动）
        var zeroOffsetRounds = 0   // WP12.3：多帧零偏移试探计数（暂停恢复/注入延迟/真到底）
        var lastHUDUpdate: TimeInterval = 0
        let cap = mode == .auto ? maxFramesAuto : maxFramesManual
        let regionPxH = Int((rect.height * captureScale).rounded())
        // 注入锚点：选区中心（AppKit 左下原点 → CG 主屏左上原点），保证滚轮事件命中目标窗口
        let injectPoint = CGPoint(x: rect.midX,
                                  y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.midY)

        var iteration = 0
        var lastSeenPx = -1
        var idleLogs = 0
        while frames.count < cap {
            iteration += 1
            if cancelled { FileTrace.log("run: 取消"); return .cancelled }

            // ── 手动模式：位置没推进就不采集（省 GPU；首帧必采；WP12.3 双向：位置可负，双向均判推进）──
            if mode == .manual, !frames.isEmpty {
                let posNow = clampedManualPx
                if abs(posNow - captureAnchor) <= 8 {
                    if finishNow { break }
                    idleLogs += 1
                    if idleLogs % 5 == 1 {
                        FileTrace.log("iter \(iteration): 等待滚动 pos=\(posNow) anchor=\(captureAnchor)")
                    }
                    try? await Task.sleep(nanoseconds: posNow == lastSeenPx ? 400_000_000 : 100_000_000)
                    lastSeenPx = posNow
                    continue
                }
            }

            // ── 自动模式状态闸（WP12.3）：首帧无条件采集（基准帧）；后续帧须 running 态。
            //    idle/paused/edge 空转等待——换向或继续后自动恢复采集 ──
            var dir: StitchDirection = .down
            if mode == .auto, !frames.isEmpty {
                guard case .running(let d) = machineState() else {
                    if finishNow { FileTrace.log("run: 完成，共 \(frames.count) 帧"); break }
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    continue
                }
                dir = d
            }

            // ── 采集一帧 ──
            var full = CGDisplayCreateImage(displayID)
            if full == nil {
                full = try? await Self.screenKitCapture(displayID: displayID)
            }
            guard let full,
                  let cropped = cropToRect(full, rect: rect, screen: screen),
                  let sampler = StitchEngine.Sampler(image: cropped) else {
                FileTrace.log("iter \(iteration): 采集失败")
                return .failure("截屏失败（第 \(iteration) 轮）")
            }

            var pos = 0
            if mode == .manual {
                pos = clampedManualPx
            } else if let last = frames.last {
                // ── 对齐（WP12.3 双向：方向由状态机给出；吸顶/吸底按方向取用）──
                let sticky = dir == .down ? stickyHeight : stickyBottomHeight
                guard let offset = StitchEngine.scrollOffset(prev: last.sampler, next: sampler, maxSearch: 600,
                                                             stickyHeight: sticky, direction: dir) else {
                    if frames.count == 1 {
                        // WP12.3 兜底：首帧后对齐失败 = 注入大概率未生效；连续 6 拍无进展降手动
                        noProgressTicks += 1
                        FileTrace.log("iter \(iteration): 首帧后对齐失败（兜底 \(noProgressTicks)/6）")
                        if noProgressTicks >= 6 {
                            await degradeToManual(rect: rect, iteration: iteration)
                            noProgressTicks = 0
                            continue
                        }
                        Self.injectWheel(direction: dir, step: 12, at: injectPoint)
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        continue
                    }
                    alignFailures += 1
                    FileTrace.log("iter \(iteration): 对齐失败（连续 \(alignFailures) 次）")
                    if alignFailures >= 3 { break }
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    continue
                }
                alignFailures = 0
                if offset == 0 {
                    if frames.count == 1 {
                        // WP12.3 兜底：首帧后零偏移同上（应用不响应合成滚轮）
                        noProgressTicks += 1
                        FileTrace.log("iter \(iteration): 首帧后零偏移（兜底 \(noProgressTicks)/6）")
                        if noProgressTicks >= 6 {
                            await degradeToManual(rect: rect, iteration: iteration)
                            noProgressTicks = 0
                            continue
                        }
                        Self.injectWheel(direction: dir, step: 12, at: injectPoint)
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        continue
                    }
                    // 多帧零偏移：暂停刚恢复 / 注入延迟 / 真到底——注入试探 3 拍后才判 edge
                    zeroOffsetRounds += 1
                    if zeroOffsetRounds >= 3 {
                        _ = mutateMachine { $0.markEdge(dir) }
                        FileTrace.log("iter \(iteration): \(dir == .down ? "页面到底" : "页面到顶")")
                        continue
                    }
                    FileTrace.log("iter \(iteration): 零偏移试探 \(zeroOffsetRounds)/3")
                    Self.injectWheel(direction: dir, step: 12, at: injectPoint)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    continue
                }
                zeroOffsetRounds = 0
                lastOffset = offset
                pos = (positions.last ?? 0) + offset
            }

            // ── 吸顶检测（第 2 帧、确认有滚动时）──
            if frames.count == 1 {
                let f1 = frames[0].sampler
                var sticky = 0
                while sticky < min(f1.height, sampler.height, 300),
                      sampler.rowEquals(sticky, in: f1, sticky, tolerance: 3) { sticky += 1 }
                if sticky > 4 {
                    stickyHeight = sticky
                    FileTrace.log("吸顶区检测：\(sticky) px（拼接时跳过）")
                }
            }

            // ── 吸底检测（WP12.3 镜像：向上方向的第 2 帧）──
            if frames.count == 1, dir == .up {
                let f1 = frames[0].sampler
                var sticky = 0
                while sticky < min(f1.height, sampler.height, 300),
                      sampler.rowEquals(sampler.height - 1 - sticky, in: f1, f1.height - 1 - sticky, tolerance: 3) { sticky += 1 }
                if sticky > 4 {
                    stickyBottomHeight = sticky
                    FileTrace.log("吸底区检测：\(sticky) px（拼接时跳过底部）")
                }
            }

            let advanced = pos - captureAnchor
            frames.append((cropped, sampler))
            positions.append(pos)
            captureAnchor = pos   // 关键：记录已采集位置，否则没滚动也会重复采集
            if frames.count > 1, mode == .auto { frames[frames.count - 2].sampler.data = [] }

            // ── 进度 HUD（WP12.3 双向：总高按 min/max 页坐标差）──
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastHUDUpdate > 0.35 || frames.count == 1 {
                lastHUDUpdate = now
                let totalPx = (positions.max() ?? pos) + regionPxH - (positions.min() ?? 0)
                let percent = min(1, Double(frames.count) / Double(cap))
                let preview = Self.makePreview(frames: frames, positions: positions,
                                               stickyTop: stickyHeight, stickyBottom: stickyBottomHeight)
                await MainActor.run {
                    LongShotHUD.shared.update(frames: frames.count, totalPx: totalPx, percent: percent, preview: preview)
                    Toast.shared.update("长截图采集中 \(Int(percent * 100))%")
                }
            }

            if finishNow { FileTrace.log("run: 完成，共 \(frames.count) 帧"); break }

            // ── 自动模式注入滚动（WP12.3 方向化；running 态才注入）；手动模式等用户 ──
            if mode == .auto, case .running = machineState() {
                let step = lastOffset.map { min(24, max(10, abs($0) / 8)) } ?? 12
                Self.injectWheel(direction: dir, step: step, at: injectPoint)
                lastOffset = nil   // 注入后由匹配器重新度量
            }
            // 快速滚动（重叠余量不足）时缩短节拍，避免拼接出空洞
            let fast = mode == .manual && advanced > regionPxH * 3 / 5
            try? await Task.sleep(nanoseconds: fast ? 30_000_000 : 450_000_000)
        }

        if cancelled { return .cancelled }
        guard let first = frames.first else { return .failure("未采集到帧") }
        let pw = first.image.width
        let ph = first.image.height
        // WP12.3 双向：画布覆盖页坐标 [minPos, maxPos + ph]（positions 可负），y 按 minPos 平移
        let minPos = positions.min() ?? 0
        let maxPos = positions.max() ?? 0
        let totalH = StitchLayout.totalHeight(positions: positions, frameH: ph)
        guard frames.count > 1 || (mode == .auto) else {
            let scale = CGFloat(pw) / max(rect.width, 1)
            return .success(NSImage(cgImage: first.image,
                                    size: CGSize(width: CGFloat(pw) / scale,
                                                 height: CGFloat(ph) / scale)))
        }
        guard let ctx = CGContext(data: nil, width: pw, height: totalH,
                                  bitsPerComponent: 8, bytesPerRow: pw * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return .failure("拼接画布创建失败")
        }
        ctx.interpolationQuality = .none
        for (i, f) in frames.enumerated() {
            // WP12.3 吸顶/吸底 provider 规则：画布顶行由最上帧（pos=minPos）提供、底行由最下帧（pos=maxPos）提供，
            // 其余帧跳过各自的吸顶/吸底行（down 单向时与旧行为逐值等价）
            let skTop = positions[i] == minPos ? 0 : min(stickyHeight, ph - 8)
            let skBottom = positions[i] == maxPos ? 0 : min(stickyBottomHeight, ph - 8)
            let drawH = ph - skTop - skBottom
            guard drawH > 0,
                  let sub = f.image.cropping(to: CGRect(x: 0, y: skTop, width: pw, height: drawH)) else { continue }
            let y = CGFloat(StitchLayout.canvasY(pos: positions[i], minPos: minPos, totalH: totalH,
                                                 frameH: ph, skipTop: skTop, skipBottom: skBottom))
            ctx.draw(sub, in: CGRect(x: 0, y: y, width: CGFloat(pw), height: CGFloat(drawH)))
        }
        guard let out = ctx.makeImage() else { return .failure("拼接输出失败") }
        let scale = CGFloat(pw) / max(rect.width, 1)
        return .success(NSImage(cgImage: out, size: CGSize(width: CGFloat(pw) / scale, height: CGFloat(totalH) / scale)))
    }

    /// 拼接进度预览：把已采集帧按各自滚动位置缩到 160pt 宽画布（WP12.3 双向：minPos 平移，可单测）
    static func makePreview(frames: [(image: CGImage, sampler: StitchEngine.Sampler)], positions: [Int],
                            stickyTop: Int, stickyBottom: Int, width: Int = 160) -> CGImage? {
        guard let first = frames.first, !positions.isEmpty else { return nil }
        let scale = Double(width) / Double(max(first.image.width, 1))
        let frameH = Double(first.image.height)
        let minPos = Double(positions.min() ?? 0)
        let totalH = Double(StitchLayout.totalHeight(positions: positions, frameH: first.image.height))
        let outH = Int(max(1, totalH * scale))
        guard let ctx = CGContext(data: nil, width: width, height: outH,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        for (i, f) in frames.enumerated() {
            let skTop = positions[i] == (positions.min() ?? 0) ? 0 : min(stickyTop, first.image.height - 8)
            // 底上坐标：块顶距画布顶 = (pos_i + skTop) − minPos（与正片拼接同向）
            let y = (totalH - (Double(positions[i]) - minPos + Double(skTop)) - frameH) * scale
            ctx.draw(f.image, in: CGRect(x: 0, y: y, width: Double(width), height: frameH * scale))
        }
        return ctx.makeImage()
    }

    /// ScreenCaptureKit 兜底采集
    private static func screenKitCapture(displayID: CGDirectDisplayID) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return nil }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = max(CGDisplayPixelsWide(displayID), 1)
        config.height = max(CGDisplayPixelsHigh(displayID), 1)
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}
