import AppKit
import CoreGraphics
import os
import ScreenCaptureKit

// MARK: - 长截图（⌘⇧L 手动 / 菜单「长截图（自动滚动）」）
// 手动模式：用户滚轮控制节奏并触发采样，位移优先用画面匹配（上下回滚不重影），亚像素渲染导致匹配失败时用滚轮账本兜底；
// 自动模式：程序注入整数行滚动 + 剖面相关对齐。HUD 实时预览，⏎ 完成，Esc 取消。
// 微信式画布：已拼区域回滚时保持不动，只有越过已拼范围的新内容才入册并刷新预览。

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

    /// 注入降级手动：清掉运行态，避免后台继续注入
    mutating func reset() { state = .idle }
}

final class LongShotHUD {
    static let shared = LongShotHUD()
    static let stripWidth: CGFloat = 240
    static let stripInset: CGFloat = 24
    static let stripChromeHeight: CGFloat = 106
    /// 选区外框与真实截取区域之间留出的安全边距，保证边框永远不会被拍进截图。
    static let regionFramePadding: CGFloat = 14
    static func stripHeight(rect: CGRect, screen: NSScreen) -> CGFloat {
        min(max(rect.height * 0.5, 260), min(420, screen.visibleFrame.height - 60))
    }
    /// 预览按它在 HUD 中实际显示的物理像素生成，避免小图被放大发糊
    static func previewPixelWidth(totalPx: Int, imageWidth: Int, rect: CGRect, screen: NSScreen) -> Int {
        let stripH = stripHeight(rect: rect, screen: screen)
        let boxW = stripWidth - stripInset
        let boxH = max(1, stripH - stripChromeHeight)
        let aspect = CGFloat(totalPx) / CGFloat(max(imageWidth, 1))
        let fitH = min(boxH, boxW * aspect)
        let fitW = min(boxW, fitH / max(aspect, 0.0001))
        return max(1, Int((fitW * screen.backingScaleFactor).rounded(.up)))
    }
    private var pillPanel: NSPanel?
    private var stripPanel: NSPanel?
    private var framePanel: NSPanel?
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
        // 选区外框：把正在采集的范围一直留在屏幕上，让用户知道长截图仍在这一块里进行。
        // 边框画在截取矩形之外 4pt+，不会落进 CGDisplayCreateImage 的裁切范围。
        let frameRect = rect.insetBy(dx: -Self.regionFramePadding, dy: -Self.regionFramePadding)
        let frameView = LongShotRegionFrameView(frame: CGRect(origin: .zero, size: frameRect.size))
        let framePanel = Self.makePanel(frame: frameRect)
        framePanel.ignoresMouseEvents = true
        framePanel.contentView = frameView
        framePanel.orderFrontRegardless()
        self.framePanel = framePanel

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

        // 拼接预览条：优先放在区域右侧 10pt（更宽的选区也能留在屏内），放不下换左侧。
        let stripWidth = Self.stripWidth
        let stripHeight = Self.stripHeight(rect: rect, screen: screen)
        var stripX = rect.maxX + 10
        if stripX + stripWidth > screenFrame.maxX - 8 { stripX = rect.minX - stripWidth - 10 }
        let stripY = min(max(screen.visibleFrame.minY + 20, rect.minY), screen.visibleFrame.maxY - stripHeight)
        // 不把预览框挤出屏幕。用户仍可拖动它；初始位置贴着选区外侧，放不下时钳回可见区。
        stripX = min(max(stripX, screen.visibleFrame.minX + 8),
                     max(screen.visibleFrame.minX + 8, screen.visibleFrame.maxX - stripWidth - 8))
        let clampedStripY = min(max(stripY, screen.visibleFrame.minY + 8),
                                max(screen.visibleFrame.minY + 8, screen.visibleFrame.maxY - stripHeight - 8))
        let stripFrame = CGRect(x: stripX, y: clampedStripY, width: stripWidth, height: stripHeight)
        let sv = LongShotStripView(frame: CGRect(origin: .zero, size: stripFrame.size))
        sv.toolTip = "拖动可移动预览框"
        let sp = Self.makePanel(frame: stripFrame)
        sp.contentView = sv
        stripPanel = sp; stripView = sv
        // 预览条先亮起来（哪怕首帧还没回来显示空槽），保证用户立刻能看到预览框。
        sp.orderFrontRegardless()

        tick = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak pv] _ in
            if pv?.isSpinning == true { pv?.phase += 1 }   // WP13：非 running 不重绘（常驻 11fps 重绘卡顿治理④）
        }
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
        // HUD 不属于被截内容。用户把预览框拖进选区时，它也不能出现在采集帧里。
        p.sharingType = .none
        return p
    }

    func update(frames: Int, totalPx: Int, percent: Double, preview: CGImage?) {
        barView?.stitchedCount = frames
        stripView?.update(preview: preview, percent: percent, totalPx: totalPx)
        if preview != nil, stripPanel?.isVisible != true {
            stripPanel?.orderFrontRegardless()
        }
    }

    func hide() {
        tick?.invalidate(); tick = nil
        pillPanel?.orderOut(nil); stripPanel?.orderOut(nil); framePanel?.orderOut(nil)
        pillPanel = nil; stripPanel = nil; framePanel = nil; barView = nil; stripView = nil
    }
}

/// 长截图选区外框：无交互的透明窗，只在选区外侧描一圈提示线，防止采集过程中用户丢失范围。
final class LongShotRegionFrameView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = 8
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: 7, yRadius: 7)
        NSColor.black.withAlphaComponent(0.48).setStroke()
        path.lineWidth = 3.5
        path.stroke()
        RubickTheme.nsAccent(dark: true, alpha: 0.95).setStroke()
        path.lineWidth = 1.5
        path.stroke()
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
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

    var isSpinning: Bool {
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
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    var mode: LongShotMode = .manual { didSet { needsDisplay = true } }
    /// edge 徽章文案（"已到底"/"已到顶"；nil = 无）
    var edgeText: String? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window.frame.origin
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
        let current = NSEvent.mouseLocation
        var origin = NSPoint(x: startOrigin.x + current.x - startMouse.x,
                             y: startOrigin.y + current.y - startMouse.y)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(current) }) ?? window.screen {
            let visible = screen.visibleFrame
            let size = window.frame.size
            origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
            origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
        }
        window.setFrameOrigin(origin)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouse = nil
        dragStartOrigin = nil
        NSCursor.openHand.set()
    }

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
        let box = CGRect(x: 12, y: 34, width: panel.width - LongShotHUD.stripInset,
                         height: panel.height - LongShotHUD.stripChromeHeight)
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
            ctx.interpolationQuality = .high
            // 预览条是 flipped NSView；CGImage 直接 draw 会上下颠倒（向上滚的内容会跑到下方），
            // 这里绕图片矩形再翻转一次恢复 CGImage 的正向。
            ctx.saveGState()
            ctx.translateBy(x: 0, y: drawRect.minY + drawRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(preview, in: drawRect)
            ctx.restoreGState()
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

    /// 对齐用的逐行容差：Retina 截图的少数抗锯齿像素不应当影响匹配
    static func alignmentTolerance(width: Int) -> Int {
        max(4, max(1, width / 11) / 15)
    }

    /// 顶部/底部连续不变的行数（吸顶/吸底区域），用相邻两帧比较，失败可重试
    static func fixedRows(prev: Sampler, current: Sampler, fromTop: Bool, maxRows: Int = 600) -> Int {
        let limit = min(prev.height, current.height, maxRows)
        guard limit > 0 else { return 0 }
        let tolerance = alignmentTolerance(width: min(prev.width, current.width))
        var count = 0
        while count < limit {
            let rPrev = fromTop ? count : prev.height - 1 - count
            let rCur = fromTop ? count : current.height - 1 - count
            if !current.rowEquals(rCur, in: prev, rPrev, tolerance: tolerance) { break }
            count += 1
        }
        return count
    }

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
    ///
    /// 关键：固定吸顶/吸底栏会让顶部锚行永远“对齐到 0”，所以不能拿固定行做锚点。
    /// 这里先挑出两帧之间**发生变化**的行，再从这些行里均匀取锚点，按最佳吻合比例选偏移。
    /// 首帧不需要预先知道吸顶高度；固定栏不参与匹配，长截图才能开始拼接。
    static func scrollOffset(prev: Sampler, next: Sampler, maxSearch: Int = 600,
                             stickyHeight: Int = 0, direction: StitchDirection = .down) -> Int? {
        let h = min(prev.height, next.height)
        guard h > 0 else { return nil }
        let rowStep = max(1, h / 700)
        // Retina 截图经颜色空间转换后有少量像素差，容差按采样点数自适应（约 6%）
        let tolerance = alignmentTolerance(width: min(prev.width, next.width))
        var changedRows: [Int] = []
        var totalRows = 0
        for r in stride(from: 0, to: h, by: rowStep) {
            totalRows += 1
            if !next.rowEquals(r, in: prev, r, tolerance: tolerance) { changedRows.append(r) }
        }
        // 手动滚轮逐帧通常只有 2~10px 位移，旧阈值（5% 行变化）会把真实滚动误判成 0。
        // 只把「几乎没有行变化」当静止；小幅位移继续交给锚点对齐，避免手动模式一滚就停。
        if totalRows == 0 || changedRows.count < max(4, totalRows / 200) { return 0 }
        let maxAnchors = min(48, changedRows.count)
        var anchors: [Int] = []
        if changedRows.count <= maxAnchors {
            anchors = changedRows
        } else {
            for i in 0..<maxAnchors {
                anchors.append(changedRows[i * (changedRows.count - 1) / (maxAnchors - 1)])
            }
        }
        if stickyHeight > 0 {
            let filtered = anchors.filter { r in
                direction == .down ? r >= stickyHeight + 8 : r < h - stickyHeight - 8
            }
            if filtered.count >= 8 { anchors = filtered }
        }
        let searchMax = min(maxSearch, h - 1)
        let minValid = min(anchors.count, max(6, anchors.count / 5))
        var best: (offset: Int, ratio: Double, matched: Int)?
        for i in 1...max(1, searchMax) {
            let s = direction == .down ? i : -i
            var valid = 0, matched = 0
            for r in anchors {
                let pr = r + s
                if pr < 0 || pr >= prev.height { continue }
                valid += 1
                if next.rowEquals(r, in: prev, pr, tolerance: tolerance) { matched += 1 }
            }
            if valid < minValid { break }
            let needed = max(3, Int((Double(valid) * 0.6).rounded(.up)))
            guard matched >= needed else { continue }
            let ratio = Double(matched) / Double(valid)
            if best == nil || ratio > best!.ratio + 0.001
                || (abs(ratio - best!.ratio) <= 0.001 && matched > best!.matched) {
                best = (s, ratio, matched)
            }
        }
        return best?.offset
    }

}

/// 长截图拼贴：只保留每帧真正新增的正文条带 + 最新顶部/底部固定栏，
/// 不再为每一帧保存整张图，内存随最终长图高度增长而不是随帧数增长。
struct LongShotMosaic {
    private struct Piece {
        let start: Int
        let end: Int
        let image: CGImage
    }

    let width: Int
    let stickyTop: Int
    let stickyBottom: Int
    private(set) var minPos: Int?
    private(set) var maxPos: Int?
    private var topHeader: CGImage?
    private var bottomFooter: CGImage?
    private var pieces: [Piece] = []

    init(width: Int, stickyTop: Int, stickyBottom: Int) {
        self.width = width
        self.stickyTop = max(0, stickyTop)
        self.stickyBottom = max(0, stickyBottom)
    }

    var totalHeight: Int {
        (topHeader?.height ?? 0)
            + pieces.reduce(0) { $0 + ($1.end - $1.start) }
            + (bottomFooter?.height ?? 0)
    }

    mutating func addFrame(image: CGImage, position: Int) {
        let ph = image.height
        if minPos == nil || position < minPos! {
            minPos = position
            topHeader = stickyTop > 0
                ? image.cropping(to: CGRect(x: 0, y: 0, width: width, height: min(stickyTop, ph)))
                : nil
        }
        if maxPos == nil || position > maxPos! {
            maxPos = position
            let footerH = min(stickyBottom, ph)
            bottomFooter = footerH > 0
                ? image.cropping(to: CGRect(x: 0, y: ph - footerH, width: width, height: footerH))
                : nil
        }
        let bodyStart = position + stickyTop
        let bodyEnd = position + ph - stickyBottom
        guard bodyEnd > bodyStart else { return }
        var uncovered = [bodyStart..<bodyEnd]
        for piece in pieces {
            uncovered = subtract(uncovered, piece.start..<piece.end)
            if uncovered.isEmpty { break }
        }
        for range in uncovered {
            let y = range.lowerBound - position
            let h = range.count
            guard y >= 0, y + h <= ph,
                  let crop = image.cropping(to: CGRect(x: 0, y: y, width: width, height: h)) else { continue }
            pieces.append(Piece(start: range.lowerBound, end: range.upperBound, image: crop))
        }
        pieces.sort { $0.start < $1.start }
    }

    private func subtract(_ ranges: [Range<Int>], _ cut: Range<Int>) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for range in ranges {
            if range.upperBound <= cut.lowerBound || range.lowerBound >= cut.upperBound {
                result.append(range)
                continue
            }
            if range.lowerBound < cut.lowerBound {
                result.append(range.lowerBound..<cut.lowerBound)
            }
            if range.upperBound > cut.upperBound {
                result.append(cut.upperBound..<range.upperBound)
            }
        }
        return result
    }

    func compose() -> CGImage? {
        let height = totalHeight
        guard height > 0,
              let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        var y = CGFloat(height)
        func draw(_ image: CGImage) {
            let h = CGFloat(image.height)
            y -= h
            ctx.draw(image, in: CGRect(x: 0, y: y, width: CGFloat(width), height: h))
        }
        if let topHeader { draw(topHeader) }
        for piece in pieces { draw(piece.image) }
        if let bottomFooter { draw(bottomFooter) }
        return ctx.makeImage()
    }

    func makePreview(width previewWidth: Int) -> CGImage? {
        let height = totalHeight
        guard height > 0, previewWidth > 0 else { return nil }
        let scale = Double(previewWidth) / Double(max(width, 1))
        let outH = max(1, Int((Double(height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: previewWidth, height: outH,
                                  bitsPerComponent: 8, bytesPerRow: previewWidth * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        var y = Double(outH)
        func draw(_ image: CGImage) {
            let h = Double(image.height) * scale
            y -= h
            ctx.draw(image, in: CGRect(x: 0, y: y, width: Double(previewWidth), height: h))
        }
        if let topHeader { draw(topHeader) }
        for piece in pieces { draw(piece.image) }
        if let bottomFooter { draw(bottomFooter) }
        return ctx.makeImage()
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
    /// 注入事件标记：listen-only tap 会看到自家注入的滚轮，必须过滤，否则回声进账本。
    private static let injectedScrollMarker: Int64 = 0x5255_424B
    private static let injectionLock = NSLock()
    private static var injectionQuietUntil: TimeInterval = 0

    private static func noteInjection() {
        injectionLock.lock()
        injectionQuietUntil = ProcessInfo.processInfo.systemUptime + 0.08
        injectionLock.unlock()
    }

    private static func isInjectionQuiet() -> Bool {
        injectionLock.lock(); defer { injectionLock.unlock() }
        return ProcessInfo.processInfo.systemUptime < injectionQuietUntil
    }
    private var stickyHeight = 0
    /// 吸底区高度（WP12.3：向上方向第 2 帧检测，镜像吸顶）
    private var stickyBottomHeight = 0
    private var mode: LongShotMode = .manual
    /// 手动模式：滚动事件累计的页面滚动位置（px，向下为正 / 向上为负）
    private var manualScrollPx = 0
    /// 滚轮账本保险钳制（实际长度上限由拼贴像素预算控制）
    private var clampedManualPx: Int { max(-1_000_000, min(manualScrollPx, 1_000_000)) }
    /// 已被采样消费到的滚轮账本位置（手动/滚轮的采样触发游标）
    private var wheelConsumedPx = 0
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

    /// 手动模式位移决策：视觉对齐优先；只有视觉完全失败（nil）且滚轮账本有位移时才兜底。
    /// 视觉明确返回 0 说明画面确实没动，不能拿滚轮账本硬推进（否则到底后还会重复追加）。
    static func resolveManualOffset(visual: Int?, expected: Int?) -> Int? {
        if let visual { return visual }
        if let expected, expected != 0 { return expected }
        return nil
    }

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
        manualScrollPx = 0; wheelConsumedPx = 0; stickyHeight = 0; stickyBottomHeight = 0
        captureScale = screen.backingScaleFactor
        let displayID = CGDirectDisplayID(num.uint32Value)

        machine = LongShotStateMachine()   // WP12.3：自动模式开局 idle，等控制条选向

        Toast.shared.hide()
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
        // 滚轮事件常驻监听：手动/自动非 running 用于触发采样，位移优先画面匹配、失败时账本兜底
        installScrollCapture(rect: rect)

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let result = await self.run(rect: rect, displayID: displayID)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.running = false
                LongShotHUD.shared.hide()
                Toast.shared.hide()   // WP13：取消/完成全路径清 loading Toast（"采集中 4%"残留根因）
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
            if event.getIntegerValueField(.eventSourceUserData) == LongScreenshot.injectedScrollMarker
                || LongScreenshot.isInjectionQuiet() { break }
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
            guard let self, !self.cancelled, !self.finishNow else { return }   // WP13：全模式累计（注入回声靠入册消费对冲）
            let loc = NSEvent.mouseLocation
            let inside = rect.insetBy(dx: -40, dy: -40).contains(loc)
            Self.scrollEventCount += 1
            if Self.scrollEventCount <= 6 || Self.scrollEventCount % 40 == 0 {
                FileTrace.log("scroll#\(Self.scrollEventCount) dy=\(deltaY) cont=\(continuous) inside=\(inside) loc=(\(Int(loc.x)),\(Int(loc.y)))")
            }
            guard inside else { return }
            // 连续触控板：delta 为点；普通滚轮：delta 为行（按 16pt/行估算）。两者都要换算成截图物理像素。
            let delta = continuous ? Int(-deltaY * self.captureScale) : Int(-deltaY * 16 * self.captureScale)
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
            scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { event in
                guard !Self.isInjectionQuiet() else { return }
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
        let pw = max((rect.width * scale).rounded(), 1)
        let ph = max((rect.height * scale).rounded(), 1)
        // WP13 独立位图：cropping 可能与整屏图共享 data provider（每帧隐式钳住一整屏内存），
        // 重画进独立上下文彻底解耦（卡顿治理③）
        guard let base = display.cropping(to: CGRect(x: px, y: py, width: pw, height: ph)),
              let ctx = CGContext(data: nil, width: Int(pw), height: Int(ph),
                                  bitsPerComponent: 8, bytesPerRow: Int(pw) * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        return ctx.makeImage()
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
            ev.setIntegerValueField(.eventSourceUserData, value: Self.injectedScrollMarker)
            ev.location = point
            CGWarpMouseCursorPosition(point)
            noteInjection()
            ev.post(tap: .cghidEventTap)
        }
    }

    /// 兜底：注入无进展 → 手动滚轮模式 + Toast 引导（WP13：滚轮管线已全模式常驻，此处只切状态不再重装监听）
    private func degradeToManual(iteration: Int) async {
        mode = .manual
        mutateMachine { $0.reset(); return true }
        // 注入回声/账本可能有未消费位移：消费到当前台账，等待用户下一段新滚动再采样。
        wheelConsumedPx = clampedManualPx
        FileTrace.log("iter \(iteration): 注入无进展 → 降级手动模式")
        await MainActor.run {
            LongShotHUD.shared.setMode(.manual)
            Toast.shared.showImportant("该应用不响应程序滚动，已切换手动模式：请自行滚动页面")
        }
    }

    private func run(rect: CGRect, displayID: CGDirectDisplayID) async -> Outcome {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map({ CGDirectDisplayID($0.uint32Value) }) == displayID
        }) else { return .failure("找不到目标屏幕") }

        // 吸顶/吸底确认前保留少量原始帧用于初始化拼贴；确认后只保存新增条带
        var rawFrames: [CGImage] = []
        var rawPositions: [Int] = []
        var mosaic: LongShotMosaic?
        var committedFrames = 0
        var captureMin = 0
        var captureMax = 0
        var referenceSampler: StitchEngine.Sampler?   // 最近一次真实画面（含回滚在已拼区域内、未入册的帧）
        var referencePos = 0
        var stickyTopFound = false
        var stickyBottomFound = false
        var stickyAttempts = 0
        var alignFailures = 0
        var noProgressTicks = 0    // 兜底：首帧后连续无进展计数（6 拍降手动）
        var zeroOffsetRounds = 0   // 多帧零偏移试探计数（暂停恢复/注入延迟/真到底）
        var atLimit = false
        var lastHUDUpdate: TimeInterval = 0
        let maxTotalPixels: Int64 = 64_000_000
        let maxTotalHeightCap = 60_000
        var maxAllowedHeight = maxTotalHeightCap
        let regionPxH = Int((rect.height * captureScale).rounded())
        // 注入锚点：选区中心（AppKit 左下原点 → CG 主屏左上原点），保证滚轮事件命中目标窗口
        let injectPoint = CGPoint(x: rect.midX,
                                  y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.midY)

        var iteration = 0
        var idleLogs = 0
        while true {
            iteration += 1
            if cancelled { FileTrace.log("run: 取消"); return .cancelled }
            if atLimit {
                if finishNow { FileTrace.log("run: 达到上限后完成，共 \(committedFrames) 帧"); break }
                try? await Task.sleep(nanoseconds: 120_000_000)
                continue
            }

            // ── 触发本次采样：手动/滚轮只负责触发，真实位移用画面匹配；自动模式由状态机驱动 ──
            var dir: StitchDirection = .down
            var wheelDriven = false
            /// 滚轮账本给出的期望位移（截图像素）。视觉匹配不可用时作为手动模式的兜底。
            var expectedOffset: Int?

            if referenceSampler == nil {
                // 首帧：无条件采集基准帧
            } else if mode == .manual {
                if finishNow { FileTrace.log("run: 完成，共 \(committedFrames) 帧"); break }
                let wheelDelta = clampedManualPx - wheelConsumedPx
                guard abs(wheelDelta) > 8 else {
                    idleLogs += 1
                    if idleLogs % 20 == 1 {
                        FileTrace.log("iter \(iteration): 等待滚动 ledger=\(clampedManualPx)")
                    }
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    continue
                }
                wheelConsumedPx = clampedManualPx
                expectedOffset = wheelDelta
                dir = wheelDelta > 0 ? .down : .up
                wheelDriven = true
            } else if case .running(let d) = machineState() {
                // running：注入 + 对齐度量真实位移
                dir = d
            } else {
                // 自动非 running：滚轮触发采样
                if finishNow { FileTrace.log("run: 完成，共 \(committedFrames) 帧"); break }
                let wheelDelta = clampedManualPx - wheelConsumedPx
                guard abs(wheelDelta) > 8 else {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                wheelConsumedPx = clampedManualPx
                expectedOffset = wheelDelta
                dir = wheelDelta > 0 ? .down : .up
                wheelDriven = true
            }

            // ── 采集一帧 ──
            var full = CGDisplayCreateImage(displayID)
            if full == nil {
                full = try? await Self.screenKitCapture(displayID: displayID)
            }
            guard let full,
                  let cropped = cropToRect(full, rect: rect, screen: screen) else {
                FileTrace.log("iter \(iteration): 采集失败")
                return .failure("截屏失败（第 \(iteration) 轮）")
            }

            // ── 采样器：首帧作基准，后续每帧用于对齐 ──
            guard let currentSampler = StitchEngine.Sampler(image: cropped) else {
                FileTrace.log("iter \(iteration): 采样器创建失败")
                try? await Task.sleep(nanoseconds: 30_000_000)
                continue
            }

            // ── 首帧：入册并作为后续对齐基准 ──
            if referenceSampler == nil {
                rawFrames.append(cropped)
                rawPositions.append(0)
                committedFrames = 1
                captureMin = 0
                captureMax = 0
                referenceSampler = currentSampler
                referencePos = 0
                maxAllowedHeight = max(1, min(maxTotalHeightCap,
                                               Int(maxTotalPixels / Int64(max(cropped.width, 1)))))
                FileTrace.log("iter \(iteration): 首帧入册")
                let percent = min(1, Double(cropped.height) / Double(maxAllowedHeight))
                let previewWidth = LongShotHUD.previewPixelWidth(
                    totalPx: cropped.height, imageWidth: cropped.width, rect: rect, screen: screen)
                let firstPreview = Self.makePreview(images: rawFrames, positions: rawPositions,
                                                    stickyTop: stickyHeight, stickyBottom: stickyBottomHeight,
                                                    width: previewWidth)
                await MainActor.run {
                    LongShotHUD.shared.update(frames: 1, totalPx: cropped.height, percent: percent, preview: firstPreview)
                }
                if mode == .auto, case .running(let d) = machineState() {
                    Self.injectWheel(direction: d, step: 12, at: injectPoint)
                }
                try? await Task.sleep(nanoseconds: mode == .manual ? 30_000_000 : 250_000_000)
                continue
            }

            guard let prev = referenceSampler else { continue }
            let maxSearch = wheelDriven ? 1600 : 600
            func alignedOffset(_ direction: StitchDirection) -> Int? {
                StitchEngine.scrollOffset(prev: prev, next: currentSampler, maxSearch: maxSearch,
                                          stickyHeight: direction == .down ? stickyHeight : stickyBottomHeight,
                                          direction: direction)
            }
            var aligned = alignedOffset(dir)
            if wheelDriven, aligned == nil || aligned == 0 {
                let opposite: StitchDirection = dir == .down ? .up : .down
                if let alt = alignedOffset(opposite), alt != 0 {
                    aligned = alt
                    dir = opposite
                }
            }
            // Chrome / Safari 的平滑滚动是亚像素渲染；同一内容在相邻帧里会出现行像素微小差异，
            // 视觉对齐可能整帧失败。手动模式以滚轮账本作为兜底，保证预览与拼接继续推进。
            if wheelDriven, let resolved = Self.resolveManualOffset(visual: aligned, expected: expectedOffset),
               resolved != aligned {
                aligned = resolved
                FileTrace.log("iter \(iteration): 视觉对齐失败，按滚轮位移 \(resolved) px 入册")
            }
            guard let offset = aligned else {
                if wheelDriven {
                    FileTrace.log("iter \(iteration): 手动对齐失败，跳过本帧")
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    continue
                }
                if committedFrames == 1 {
                    noProgressTicks += 1
                    FileTrace.log("iter \(iteration): 首帧后对齐失败（兜底 \(noProgressTicks)/6）")
                    if noProgressTicks >= 6 {
                        await degradeToManual(iteration: iteration)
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
                Self.injectWheel(direction: dir, step: 12, at: injectPoint)
                try? await Task.sleep(nanoseconds: 450_000_000)
                continue
            }
            alignFailures = 0
            if offset == 0 {
                if wheelDriven {
                    FileTrace.log("iter \(iteration): 手动滚动无画面位移（已到边或未滚动）")
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    continue
                }
                if committedFrames == 1 {
                    noProgressTicks += 1
                    FileTrace.log("iter \(iteration): 首帧后零位移（兜底 \(noProgressTicks)/6）")
                    if noProgressTicks >= 6 {
                        await degradeToManual(iteration: iteration)
                        noProgressTicks = 0
                        continue
                    }
                    Self.injectWheel(direction: dir, step: 12, at: injectPoint)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    continue
                }
                zeroOffsetRounds += 1
                if zeroOffsetRounds >= 3 {
                    _ = mutateMachine { $0.markEdge(dir) }
                    FileTrace.log("iter \(iteration): \(dir == .down ? "页面到底" : "页面到顶")")
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    continue
                }
                FileTrace.log("iter \(iteration): 零偏移试探 \(zeroOffsetRounds)/3")
                Self.injectWheel(direction: dir, step: 12, at: injectPoint)
                try? await Task.sleep(nanoseconds: 450_000_000)
                continue
            }
            zeroOffsetRounds = 0

            // ── 吸顶/吸底检测：用相邻两帧反复尝试（首帧可能处于窗口焦点切换瞬间）──
            if !(stickyTopFound && stickyBottomFound), stickyAttempts < 4, let prevRef = referenceSampler {
                stickyAttempts += 1
                if !stickyTopFound {
                    let h = StitchEngine.fixedRows(prev: prevRef, current: currentSampler, fromTop: true)
                    if h > 4 {
                        stickyHeight = h
                        stickyTopFound = true
                        FileTrace.log("吸顶区检测：\(h) px（第 \(stickyAttempts) 次尝试）")
                    }
                }
                if !stickyBottomFound {
                    let h = StitchEngine.fixedRows(prev: prevRef, current: currentSampler, fromTop: false)
                    if h > 4 {
                        stickyBottomHeight = h
                        stickyBottomFound = true
                        FileTrace.log("吸底区检测：\(h) px（第 \(stickyAttempts) 次尝试）")
                    }
                }
            }

            // ── 基准前移：即使本帧位于已拼范围内，后续对齐仍从当前位置继续 ──
            let newPos = referencePos + offset
            referenceSampler = currentSampler
            referencePos = newPos

            // ── 只在越过已拼范围时扩展画布；回滚在已拼区域内时画面保持不动 ──
            let newMin = min(captureMin, newPos)
            let newMax = max(captureMax, newPos)
            let extends = newPos < captureMin || newPos > captureMax
            FileTrace.log("iter \(iteration): 对齐 offset=\(offset) pos=\(newPos) \(extends ? "扩展入册" : "回滚不重绘")")
            if extends {
                let candidateHeight = newMax + cropped.height - newMin
                if candidateHeight > maxAllowedHeight {
                    atLimit = true
                    FileTrace.log("已达最大长度 \(maxAllowedHeight) px，停止追加但不关闭")
                    if mode == .auto, case .running = machineState() {
                        _ = mutateMachine { $0.togglePause() }
                    }
                    await MainActor.run {
                        Toast.shared.showImportant("已达到长截图最大长度，按 ↵ / 完成 保存")
                    }
                } else {
                    captureMin = newMin
                    captureMax = newMax
                    committedFrames += 1
                    if var m = mosaic {
                        m.addFrame(image: cropped, position: newPos)
                        mosaic = m
                    } else {
                        rawFrames.append(cropped)
                        rawPositions.append(newPos)
                    }

                    // 吸顶/吸底确认后，把前期原始帧压成只含新增条带的拼贴
                    let stickyReady = (stickyTopFound && stickyBottomFound) || stickyAttempts >= 4
                    if mosaic == nil, stickyReady, !rawFrames.isEmpty {
                        var m = LongShotMosaic(width: rawFrames[0].width,
                                               stickyTop: stickyHeight, stickyBottom: stickyBottomHeight)
                        for (image, position) in zip(rawFrames, rawPositions) {
                            m.addFrame(image: image, position: position)
                        }
                        mosaic = m
                        rawFrames.removeAll(keepingCapacity: false)
                        rawPositions.removeAll(keepingCapacity: false)
                        FileTrace.log("拼贴初始化：stickyTop=\(stickyHeight) stickyBottom=\(stickyBottomHeight) total=\(m.totalHeight)")
                    }

                    // ── 进度 HUD：回滚不刷新已拼预览 ──
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastHUDUpdate > 0.12 {
                        lastHUDUpdate = now
                        let totalPx = mosaic?.totalHeight ?? (newMax + cropped.height - newMin)
                        let percent = min(1, Double(totalPx) / Double(maxAllowedHeight))
                        let previewWidth = LongShotHUD.previewPixelWidth(
                            totalPx: totalPx, imageWidth: cropped.width, rect: rect, screen: screen)
                        let preview: CGImage?
                        if let m = mosaic {
                            preview = m.makePreview(width: previewWidth)
                        } else {
                            preview = Self.makePreview(images: rawFrames, positions: rawPositions,
                                                       stickyTop: stickyHeight, stickyBottom: stickyBottomHeight,
                                                       width: previewWidth)
                        }
                        let frameCount = committedFrames
                        await MainActor.run {
                            LongShotHUD.shared.update(frames: frameCount, totalPx: totalPx, percent: percent, preview: preview)
                        }
                    }
                }
            } else {
                FileTrace.log("iter \(iteration): 回滚在已拼范围内 pos=\(newPos) range=\(captureMin)...\(captureMax)，画面保持不动")
            }

            if finishNow { FileTrace.log("run: 完成，共 \(committedFrames) 帧"); break }

            // ── 注入与节拍 ──
            if mode == .auto, case .running(let d) = machineState() {
                let step = min(24, max(10, abs(offset) / 8))
                Self.injectWheel(direction: d, step: step, at: injectPoint)
            }
            let fast = mode == .manual || wheelDriven || abs(offset) > regionPxH * 3 / 5
            try? await Task.sleep(nanoseconds: fast ? 30_000_000 : 250_000_000)
        }

        if cancelled { return .cancelled }
        if let m = mosaic {
            guard let out = m.compose() else { return .failure("拼接输出失败") }
            let scale = CGFloat(out.width) / max(rect.width, 1)
            return .success(NSImage(cgImage: out,
                                    size: CGSize(width: CGFloat(out.width) / scale,
                                                 height: CGFloat(m.totalHeight) / scale)))
        }
        guard let first = rawFrames.first else { return .failure("未采集到帧") }
        let pw = first.width
        let ph = first.height
        // WP12.3 双向：画布覆盖页坐标 [minPos, maxPos + ph]（positions 可负），y 按 minPos 平移
        let totalH = StitchLayout.totalHeight(positions: rawPositions, frameH: ph)
        guard rawFrames.count > 1 || (mode == .auto) else {
            let scale = CGFloat(pw) / max(rect.width, 1)
            return .success(NSImage(cgImage: first,
                                    size: CGSize(width: CGFloat(pw) / scale,
                                                 height: CGFloat(ph) / scale)))
        }
        guard let out = Self.compose(images: rawFrames, positions: rawPositions,
                                     stickyTop: stickyHeight, stickyBottom: stickyBottomHeight) else {
            return .failure("拼接输出失败")
        }
        let scale = CGFloat(pw) / max(rect.width, 1)
        return .success(NSImage(cgImage: out, size: CGSize(width: CGFloat(pw) / scale, height: CGFloat(totalH) / scale)))
    }

    /// 回滚到已拼区域内时不再扩展画布（保持已拼内容稳定）。
    static func extendsCapturedRange(_ pos: Int, positions: [Int]) -> Bool {
        guard let minPos = positions.min(), let maxPos = positions.max() else { return true }
        return pos < minPos || pos > maxPos
    }

    /// 最终长图合成：positions 向下为正/向上为负，画布覆盖 [minPos, maxPos+frameH]。
    /// 逆序绘制，避免回滚时后来的帧覆盖先前的已拼内容。
    static func compose(images: [CGImage], positions: [Int],
                        stickyTop: Int, stickyBottom: Int) -> CGImage? {
        guard let first = images.first, images.count == positions.count else { return nil }
        let pw = first.width, ph = first.height
        let minPos = positions.min() ?? 0
        let maxPos = positions.max() ?? 0
        let totalH = StitchLayout.totalHeight(positions: positions, frameH: ph)
        guard let ctx = CGContext(data: nil, width: pw, height: totalH,
                                  bitsPerComponent: 8, bytesPerRow: pw * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        for i in images.indices.reversed() {
            let f = images[i]
            let skTop = positions[i] == minPos ? 0 : min(stickyTop, ph - 8)
            let skBottom = positions[i] == maxPos ? 0 : min(stickyBottom, ph - 8)
            let drawH = ph - skTop - skBottom
            guard drawH > 0,
                  let sub = f.cropping(to: CGRect(x: 0, y: skTop, width: pw, height: drawH)) else { continue }
            let y = CGFloat(StitchLayout.canvasY(pos: positions[i], minPos: minPos, totalH: totalH,
                                                 frameH: ph, skipTop: skTop, skipBottom: skBottom))
            ctx.draw(sub, in: CGRect(x: 0, y: y, width: CGFloat(pw), height: CGFloat(drawH)))
        }
        return ctx.makeImage()
    }

    /// 拼接进度预览：把已采集帧按各自滚动位置缩到 160pt 宽画布（WP12.3 双向：minPos 平移，可单测）
    static func makePreview(images: [CGImage], positions: [Int],
                            stickyTop: Int, stickyBottom: Int, width: Int = 160) -> CGImage? {
        guard let first = images.first, !positions.isEmpty else { return nil }
        let scale = Double(width) / Double(max(first.width, 1))
        let minPos = Double(positions.min() ?? 0)
        let totalH = Double(StitchLayout.totalHeight(positions: positions, frameH: first.height))
        let outH = Int(max(1, totalH * scale))
        guard let ctx = CGContext(data: nil, width: width, height: outH,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        let minPosInt = positions.min() ?? 0
        let maxPosInt = positions.max() ?? 0
        for i in images.indices.reversed() {
            let image = images[i]
            let skTop = positions[i] == minPosInt ? 0 : min(stickyTop, first.height - 8)
            let skBottom = positions[i] == maxPosInt ? 0 : min(stickyBottom, first.height - 8)
            let drawH = first.height - skTop - skBottom
            guard drawH > 0,
                  let sub = image.cropping(to: CGRect(x: 0, y: skTop, width: first.width, height: drawH)) else { continue }
            // 底上坐标：块顶距画布顶 = (pos_i + skTop) − minPos（与正片拼接同向）
            let y = (totalH - (Double(positions[i]) - minPos + Double(skTop)) - Double(drawH)) * scale
            ctx.draw(sub, in: CGRect(x: 0, y: y, width: Double(width), height: Double(drawH) * scale))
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
