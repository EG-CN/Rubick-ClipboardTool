import AppKit
import SwiftUI
import ScreenCaptureKit
import CoreGraphics

// MARK: - 截图管线 v2.0：ScreenCaptureKit 自绘选框 + 窗口吸附（功能清单 12.6）
// 未授权屏幕录制时回退系统 screencapture（12.6.4）；截图确认后进入标注编辑器（12.1.1）

/// 无边框面板也能成为键盘焦点（Esc/↵ 等按键必需）
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// 非激活覆盖层的第一下鼠标也必须直接交给 SwiftUI 手势，否则会被 AppKit 当成激活点击吞掉
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 单屏截图素材（AppKit 全局坐标，左下原点）
struct ScreenShot {
    let frame: CGRect
    let image: CGImage
}

/// 选框会话状态（悬停高亮的窗口，视图坐标）
final class CaptureSessionState: ObservableObject {
    /// 光标下取色（HEX，悬停实时刷新；⌥+单击复制）
    @Published var cursorColorHex: String?
    /// 光标位置（视图坐标，供取色气泡定位）
    @Published var cursorViewPoint: CGPoint?
    @Published var hoverWindowViewFrame: CGRect?
}

/// 合成 / 裁剪（纯函数，可单元测试）
enum ImageCompose {
    /// 物理像素合成：按分片真实像素密度建位图（Retina 2x 全程不降采样）
    static func composite(_ shots: [ScreenShot], union: CGRect) -> NSImage? {
        let scale = shots.map { CGFloat($0.image.width) / max($0.frame.width, 1) }.max() ?? 1
        let pw = max(Int((union.width * scale).rounded()), 1)
        let ph = max(Int((union.height * scale).rounded()), 1)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = union.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for d in shots {
            let dest = CGRect(x: d.frame.minX - union.minX,
                              y: d.frame.minY - union.minY,
                              width: d.frame.width, height: d.frame.height)
            NSImage(cgImage: d.image, size: d.frame.size).draw(in: dest)
        }
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: union.size)
        img.addRepresentation(rep)
        return img
    }

    static func crop(_ composite: NSImage, rectInUnion: CGRect, union: CGRect) -> NSImage? {
        // 继承合成图像素密度（Retina 2x），rep.size 仍为点尺寸
        let scale = composite.cgImage().map { CGFloat($0.width) / max(composite.size.width, 1) } ?? 1
        let pw = max(Int((rectInUnion.width * scale).rounded()), 1)
        let ph = max(Int((rectInUnion.height * scale).rounded()), 1)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = rectInUnion.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let from = NSRect(x: rectInUnion.minX - union.minX,
                          y: rectInUnion.minY - union.minY,
                          width: rectInUnion.width, height: rectInUnion.height)
        composite.draw(in: NSRect(origin: .zero, size: rectInUnion.size),
                       from: from, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: rectInUnion.size)
        out.addRepresentation(rep)
        return out
    }

    /// 多窗口拼接：取所选窗口包围盒，深色背景填缝，再按各自位置叠加窗口画面。
    /// 图像坐标系与 InlineScreenshotCanvas 一致（左下原点、点单位）。
    static func stitchWindows(image: NSImage, rects: [CGRect],
                              background: NSColor = NSColor(calibratedWhite: 0.06, alpha: 1)) -> NSImage? {
        guard let first = rects.first else { return nil }
        let union = rects.dropFirst().reduce(first) { $0.union($1) }.intersection(CGRect(origin: .zero, size: image.size)).integral
        guard union.width >= 1, union.height >= 1 else { return nil }
        let scale = image.cgImage().map { CGFloat($0.width) / max(image.size.width, 1) } ?? 1
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: max(Int((union.width * scale).rounded()), 1),
                                         pixelsHigh: max(Int((union.height * scale).rounded()), 1),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = union.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        background.setFill()
        NSBezierPath(rect: CGRect(origin: .zero, size: union.size)).fill()
        for raw in rects {
            let r = raw.intersection(CGRect(origin: .zero, size: image.size)).integral
            guard r.width >= 1, r.height >= 1 else { continue }
            image.draw(in: r.offsetBy(dx: -union.minX, dy: -union.minY),
                       from: r, operation: .copy, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: union.size)
        out.addRepresentation(rep)
        return out
    }
}

final class CaptureController {
    static let shared = CaptureController()

    var onCaptured: ((NSImage) -> Void)?

    private var captureRequestID = UUID()
    private var overlayWindows: [NSWindow] = []
    private var colorSampler: StitchEngine.Sampler?
    private var delayTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var hoverMonitor: Any?
    private var capturedDisplays: [ScreenShot] = []
    private var previousApp: NSRunningApplication?

    private init() {}

    // MARK: 配置

    var snapEnabled: Bool { UserDefaults.standard.object(forKey: "capture.snap") as? Bool ?? true }
    var snapThreshold: CGFloat { CGFloat(UserDefaults.standard.object(forKey: "capture.snapThreshold") as? Double ?? 8) }
    var mode: String { UserDefaults.standard.string(forKey: "capture.mode") ?? "auto" }   // auto / custom / system

    static func screenRecordingAllowed() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    // MARK: 入口

    enum CapturePurpose {
        case normal      // 普通截图（→ 标注编辑器）
        case translate   // 划图翻译（→ OCR + 自动翻译）
        case ocr         // 划图取字（→ OCR + 复制到剪贴板，Easydict 静默模式）
        case long        // 长截图（→ 滚动采集 + 拼接）
        case record      // 录屏（→ 区域录制 MP4，导出 GIF/MP4）
    }

    private var pendingPurpose: CapturePurpose = .normal

    func captureInteractive() {
        FileTrace.log("captureInteractive triggered (normal)")
        if RecordingController.shared.isRecording {
            FileTrace.log("blocked: 录屏进行中")
            Toast.shared.showImportant("录屏进行中 · ⌘⌥R 停止后再截图")
            return
        }
        captureRequestID = UUID()
        if InlineScreenshotController.shared.isVisible {
            InlineScreenshotController.shared.close(restoreFocus: true)
            return
        }
        pendingPurpose = .normal
        beginCapture()
    }

    private var pendingLongMode: LongShotMode = .manual

    /// 长截图：框选区域 → 默认滚轮手动拼接（用户裁决 2026-11-29：滚轮驱动为主）；
    /// 控制条方向按钮可切自动注入；注入不响应时引擎自动降手动。
    func captureForLong(auto: Bool = false) {
        FileTrace.log("captureForLong triggered auto=\(auto)")
        if RecordingController.shared.isRecording {
            FileTrace.log("blocked: 录屏进行中")
            Toast.shared.showImportant("录屏进行中 · ⌘⌥R 停止后再长截图")
            return
        }
        pendingLongMode = auto ? .auto : .manual
        pendingPurpose = .long
        beginCapture()
    }

    /// 延时截图（⌘⌥⇧G）：倒计时给你时间展开菜单/悬浮态，然后进入框选。
    /// 倒计时中再按 ⌘⇧G = 取消；其它截图热键会取消本任务（见 beginCapture）
    func captureDelayed() {
        if let t = delayTask {
            t.cancel()
            delayTask = nil
            Toast.shared.show("已取消延时截图")
            return
        }
        // 交互规范 §7：常驻进行态 + 每秒 update 原地刷新，不再逐秒重发新 Toast（消除闪替）
        Toast.shared.show("3 秒后截图 · 再按 ⌘⇧G 可取消", kind: .info, duration: 0)
        delayTask = Task { @MainActor in
            let seconds = UserDefaults.standard.object(forKey: "capture.delaySeconds") as? Int ?? 3
            for remain in stride(from: max(seconds, 1), through: 1, by: -1) {
                if Task.isCancelled { return }
                Toast.shared.update("⏳ \(remain) 秒后进入截图…")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            delayTask = nil
            Toast.shared.hide()
            pendingPurpose = .normal
            beginCapture()
        }
    }

    /// 录屏：框选区域 → 松手即开始录制（⌘⌥R / 菜单「录屏」）
    func captureForRecord() {
        FileTrace.log("captureForRecord triggered")
        pendingPurpose = .record
        beginCapture()
    }

    /// 划图翻译（Bob 式）：滑选文字区域 → OCR → 自动翻译（功能清单 12.9）
    func captureForTranslation() {
        pendingPurpose = .translate
        beginCapture()
    }

    /// 划图取字（Easydict 静默 OCR 式）：滑选区域 → OCR → 直接复制到剪贴板
    func captureForOCR() {
        pendingPurpose = .ocr
        beginCapture()
    }

    private func beginCapture() {
        captureRequestID = UUID()
        InlineScreenshotController.shared.close(restoreFocus: true)
        delayTask?.cancel()
        delayTask = nil
        // 延时倒计时是 duration 0 的常驻 Toast：被其它热键取消时必须一并清掉，否则常驻不散
        Toast.shared.hide()
        ClotheslineController.shared.suspendForCapture()
        if mode == "system" {
            systemFallback()
            return
        }
        // Preflight may remain false after the user changes permission in Settings.
        // Let ScreenCaptureKit perform the real access check before showing our guide.
        startCustom()
    }

    /// 系统框选回退（无吸附），截图后仍进标注编辑器（12.6.4）
    private func systemFallback() {
        ClotheslineController.shared.suspendForCapture()
        Toast.shared.show("系统框选模式（未授权屏幕录制，无窗口吸附）")
        ScreenshotController.shared.captureSystemInteractive { [weak self] img in
            ClotheslineController.shared.resumeAfterCapture()
            guard let self = self, let img = img else { return }
            self.handleCapturedImage(img)
        }
    }

    // MARK: 自绘流程

    private func startCustom() {
        ClotheslineController.shared.suspendForCapture()
        ScreenshotDiagnostics.begin()
        let requestID = captureRequestID
        if !overlayWindows.isEmpty { teardown(restoreFocus: false) }   // 双触发：先拆旧覆盖层与监听
        // 像素采集/合成必须留在后台（MainActor 整段提升会让 CGDisplayCreateImage
        // 与全屏合成阻塞主线程）；仅 UI 触点（systemFallback/presentOverlay）回主线程
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard self.captureRequestID == requestID else { return }
                let displays = content.displays
                let screens = NSScreen.screens
                guard !displays.isEmpty else {
                    await MainActor.run { self.systemFallback() }
                    return
                }

                // 各屏 AppKit 帧：按 displayID 与 NSScreen 精确配对——SC 与 NSScreen 的
                // 数组顺序没有协议保证，按索引硬配在多屏时会整屏内容串位
                let screensByDisplayID: [CGDirectDisplayID: NSScreen] = Dictionary(
                    uniqueKeysWithValues: screens.compactMap { s in
                        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                        return (CGDirectDisplayID(n.uint32Value), s)
                    })
                let appkitFrames: [CGRect] = displays.compactMap { screensByDisplayID[$0.displayID]?.frame }
                guard appkitFrames.count == displays.count else {
                    await MainActor.run { self.systemFallback() }
                    return
                }
                let unionRect = appkitFrames.dropFirst().reduce(appkitFrames[0]) { $0.union($1) }

                // 主屏（AppKit 原点所在屏）高度：SC 窗口坐标（左上原点）→ AppKit（左下原点）
                let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
                let primaryHeight = primary.frame.height

                // 每屏各拍一张（冻结画面）
                // 经典 API 优先：返回完整合成画面（含所有窗口）；macOS 26 上曾出现
                // SCScreenshotManager 仅返回壁纸的情况，故以其兜底。
                var shots: [ScreenShot] = []
                for d in displays {
                    guard let screen = screensByDisplayID[d.displayID] else {
                        await MainActor.run { self.systemFallback() }
                        return
                    }
                    var cg: CGImage?
                    if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                        cg = CGDisplayCreateImage(CGDirectDisplayID(num.uint32Value))
                    }
                    if cg == nil {
                        let filter = SCContentFilter(display: d, excludingWindows: [])
                        let configuration = SCStreamConfiguration()
                        // The default stream is 1920 × 1080 regardless of the target
                        // display. Capture this display at its own pixel dimensions so
                        // a Retina/portrait display is not stretched into that shape.
                        configuration.width = max(CGDisplayPixelsWide(d.displayID), 1)
                        configuration.height = max(CGDisplayPixelsHigh(d.displayID), 1)
                        configuration.showsCursor = false
                        cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                        guard self.captureRequestID == requestID else { return }
                    }
                    guard let captured = cg else {
                        await MainActor.run { self.systemFallback() }
                        return
                    }
                    shots.append(ScreenShot(frame: screen.frame, image: captured))
                }

                // 窗口列表（AppKit 坐标）+ 标题；按 z 序自前向后排序——
                // 吸附/单击直截必须命中最顶层窗口（此前未排序，重叠时命中后面应用）
                let cgList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
                var zOrder: [CGWindowID: Int] = [:]
                for (idx, entry) in cgList.enumerated() {
                    if let n = entry["kCGWindowNumber"] as? Int { zOrder[CGWindowID(n)] = idx }
                }
                let displayFramesSC = displays.map { $0.frame }   // SC 坐标，供整屏窗过滤
                let windows: [(frame: CGRect, title: String)] = content.windows
                    .filter { w in
                        w.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier &&
                        w.frame.width > 60 && w.frame.height > 60
                    }
                    // 排除桌面/壁纸窗（Dock 拥有或无归属）；全屏应用窗口保留——
                    // 此前按"≈整屏"一刀切，导致全屏 App 无法智能选窗
                    .filter { w in
                        let isNearlyFull = displayFramesSC.contains { d in
                            w.frame.width >= d.width * 0.97 && w.frame.height >= d.height * 0.97
                        }
                        guard isNearlyFull else { return true }
                        let bid = w.owningApplication?.bundleIdentifier ?? ""
                        return !(bid.isEmpty || bid == "com.apple.dock")
                    }
                    .sorted { (zOrder[$0.windowID] ?? Int.max) < (zOrder[$1.windowID] ?? Int.max) }
                    .map { w in
                        let f = w.frame
                        let appkit = CGRect(x: f.minX,
                                            y: primaryHeight - f.maxY,
                                            width: f.width, height: f.height)
                        return (appkit, w.title ?? "")
                    }

                guard let composite = ImageCompose.composite(shots, union: unionRect) else {
                    await MainActor.run {
                        guard self.captureRequestID == requestID else { return }
                        self.systemFallback()
                    }
                    return
                }

                let finalShots = shots
                let finalWindows = windows
                await MainActor.run {
                    guard self.captureRequestID == requestID else { return }
                    ScreenshotDiagnostics.captured(finalShots, union: unionRect, image: composite)
                    self.presentOverlay(composite: composite, unionRect: unionRect,
                                        windows: finalWindows, displays: finalShots)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.captureRequestID == requestID else { return }
                    ClotheslineController.shared.resumeAfterCapture()
                    let captureError = error as NSError
                    if captureError.domain == SCStreamErrorDomain,
                       captureError.code == SCStreamError.Code.userDeclined.rawValue {
                        PermissionGuide.shared.show { [weak self] granted in
                            if granted { self?.startCustom() } else { self?.systemFallback() }
                        }
                    } else {
                        Toast.shared.showFailure("截图失败：\(captureError.localizedDescription)，请重试")
                    }
                }
            }
        }
    }

    private func presentOverlay(composite: NSImage, unionRect: CGRect, windows: [(frame: CGRect, title: String)], displays: [ScreenShot]) {
        if pendingPurpose == .normal {
            InlineScreenshotController.shared.show(image: composite, union: unionRect, windows: windows.map { $0.frame })
            return
        }
        capturedDisplays = displays
        previousApp = NSWorkspace.shared.frontmostApplication
        // 窗口帧 AppKit → 视图坐标（选框视图左上原点），供吸附/悬停/单击整窗
        let windowViewFrames = windows.map { w in
            SnapLogic.viewRect(fromAppKitRect: w.frame, viewHeight: unionRect.height, windowOrigin: unionRect.origin)
        }
        let session = CaptureSessionState()

        let view = CaptureOverlayView(
            composite: composite,
            unionRect: unionRect,
            windowFrames: windowViewFrames,
            session: session,
            hintText: pendingPurpose == .translate
                ? "拖选需要翻译的文字区域 · ↵ 确认 · ⎋ 取消"
                : (pendingPurpose == .ocr
                   ? "拖选要取字的区域 · 识别后直接复制 · ⎋ 取消"
                   : (pendingPurpose == .long
                      ? "框选长截图区域 · 松手后滚动滚轮拼接 · ⎋ 取消"
                      : (pendingPurpose == .record
                         ? "框选录屏区域 · 松手即开始录制 · ⎋ 取消"
                         : "拖拽框选 · 单击窗口直截 · ⌥ 禁吸附 · ⎋ 取消"))),
            captureOnRelease: pendingPurpose == .long || pendingPurpose == .record,
            onCancel: { [weak self] in self?.teardown(restoreFocus: true) },
            onConfirm: { [weak self] rect in
                self?.finish(rect: rect, composite: composite, unionRect: unionRect)
            }
        )
        // 非激活面板：显示与按键照常，但不激活应用
        // .stationary:覆盖窗不参与空间切换——这是发起截图时"整屏跳动"的根因
        // 每屏一个窗口：单窗口跨双屏在「显示器拥有独立空间」（系统默认开启）时
        // 会被系统钉在其中一个屏所在的空间——另一块屏上表现为整屏冻结且无法交互。
        // 分屏建窗后各自跟随所在屏的空间，事件由光标下的窗口接收；
        // 视图仍是 union 坐标系，在每个窗口内按屏偏移对齐，手势与坐标逻辑零改动。
        for screen in NSScreen.screens {
            let window = KeyablePanel(contentRect: screen.frame,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.ignoresMouseEvents = false
            // 不开这个，mouseMoved 事件不会投递到本窗口，悬停选窗高亮整体失灵
            window.acceptsMouseMovedEvents = true
            // Nonactivating keyable panels receive input without creating a Dock icon.
            window.becomesKeyOnlyIfNeeded = false
            window.hidesOnDeactivate = false
            // contentView 会被 AppKit 强制重置为窗口大小——偏移必须放在子视图上：
            // 容器占满窗口，union 坐标的 hosting 视图在容器内按屏偏移摆放。
            let container = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            container.autoresizesSubviews = false
            let hosting = FirstMouseHostingView(rootView: view)
            hosting.frame = NSRect(x: unionRect.minX - screen.frame.minX,
                                   y: unionRect.minY - screen.frame.minY,
                                   width: unionRect.width, height: unionRect.height)
            container.addSubview(hosting)
            window.contentView = container
            overlayWindows.append(window)
            // 非激活状态下 makeKeyAndOrderFront 不保证跨屏上屏（旧单窗口"只出现一个屏"同根），
            // 必须 orderFrontRegardless 强制上屏；key 状态仅用于键盘路由。
            window.makeKey()
            window.orderFrontRegardless()
        }
        ScreenshotDiagnostics.windows(overlayWindows, stage: "overlayOrdered")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.overlayWindows.isEmpty else { return }
            ScreenshotDiagnostics.windows(self.overlayWindows, stage: "overlaySettled")
        }
        if !AXIsProcessTrusted() {
            Toast.shared.showImportant("提示：⎋/↵ 快捷键需辅助功能权限；拖拽与单击不受影响")
        }
        // Nonactivating keyable panels receive input without creating a Dock icon.
        ActivationPolicyKeeper.shared.acquire("overlay")

        // 取色采样器：合成图一次性解码缓存（悬停 O(1) 取像素；teardown 释放）
        if let cg = composite.cgImage() { colorSampler = StitchEngine.Sampler(image: cg) }

        // 悬停窗口高亮（鼠标移动即刷新，Snipaste 式）
        hoverMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .otherMouseDragged]) { [weak self, weak session] event in
            guard let self = self, self.overlayWindows.contains(where: { $0.isVisible }) else { return event }
            if let session = session {
                let m = NSEvent.mouseLocation
                let viewPoint = CGPoint(x: m.x - unionRect.origin.x,
                                        y: unionRect.height - (m.y - unionRect.origin.y))
                session.hoverWindowViewFrame = SnapLogic.window(under: viewPoint, windows: windowViewFrames)
                if let smp = colorSampler, smp.width > 0, unionRect.width > 0 {
                    let sx = CGFloat(smp.width) / unionRect.width
                    let sy = CGFloat(smp.height) / unionRect.height
                    let px = min(max(Int(viewPoint.x * sx), 0), smp.width - 1)
                    let py = min(max(Int(viewPoint.y * sy), 0), smp.height - 1)
                    let hex = smp.hexAt(px, py)
                    if hex != session.cursorColorHex { session.cursorColorHex = hex }
                    session.cursorViewPoint = viewPoint
                }
            }
            return event
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.overlayWindows.contains(where: { $0.isVisible }) else { return event }
            if event.keyCode == 53 {   // ⎋ 取消
                self.teardown(restoreFocus: true)
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 {   // ↵ 确认当前选区
                NotificationCenter.default.post(name: .init("cbt.captureConfirm"), object: nil)
                return nil
            }
            // WP7b.2 方向键微调：←↑→↓ 1pt、+⇧ 10pt（Esc/↵ 同通知管道，视图侧应用）
            if [123, 124, 125, 126].contains(event.keyCode) {
                let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                let dx: CGFloat = event.keyCode == 123 ? -step : (event.keyCode == 124 ? step : 0)
                let dy: CGFloat = event.keyCode == 126 ? -step : (event.keyCode == 125 ? step : 0)   // 视图坐标 y 向下
                NotificationCenter.default.post(name: .init("cbt.captureNudge"),
                                                object: nil, userInfo: ["dx": dx, "dy": dy])
                return nil
            }
            return event
        }

        // 全局监听兜底：应用未激活时也能收到 Esc / ↵
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.overlayWindows.contains(where: { $0.isVisible }) else { return }
            if event.keyCode == 53 {
                DispatchQueue.main.async { self.teardown(restoreFocus: true) }
            } else if event.keyCode == 36 || event.keyCode == 76 {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .init("cbt.captureConfirm"), object: nil)
                }
            } else if [123, 124, 125, 126].contains(event.keyCode) {
                let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                let dx: CGFloat = event.keyCode == 123 ? -step : (event.keyCode == 124 ? step : 0)
                let dy: CGFloat = event.keyCode == 126 ? -step : (event.keyCode == 125 ? step : 0)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .init("cbt.captureNudge"),
                                                    object: nil, userInfo: ["dx": dx, "dy": dy])
                }
            }
        }
    }

    private func finish(rect: CGRect, composite: NSImage, unionRect: CGRect) {
        FileTrace.log("finish purpose=\(pendingPurpose) rect=\(NSStringFromRect(rect))")
        teardown(restoreFocus: false)
        // 取整到整点边界，避免半像素采样让成品边缘发虚
        let r = rect.integral
        if pendingPurpose == .record {
            teardown(restoreFocus: false)
            // 用户要求显式开始：选完框先武装（呈现「开始录制」条），不自动开录
            RecordingController.shared.arm(rect: r)
            return
        }
        if pendingPurpose == .long {
            FileTrace.log("finish→LongShot rect=\(NSStringFromRect(r))")
            // 长截图：首帧裁剪后交给滚动采集拼接（不经编辑器）
            LongScreenshot.shared.start(rect: r, mode: pendingLongMode)
            return
        }
        guard let cropped = ImageCompose.crop(composite, rectInUnion: r, union: unionRect) else {
            systemFallback()
            return
        }
        // 即拍即复制：选区确认的瞬间原图就进剪贴板（监听会自动入册历史）。
        // 此后无论标注后确认还是 ⎋ 取消，⌘V 拿到的都是这次截图——修复自绘路径从不写剪贴板的缺陷
        writeImageToPasteboard(cropped)
        handleCapturedImage(cropped, at: r)
    }

    /// 截图产物分发：普通截图 → 标注编辑器（选区原地弹出）；划图翻译 → OCR+翻译；划图取字 → OCR+复制
    private func handleCapturedImage(_ image: NSImage, at rect: CGRect? = nil) {
        ClotheslineController.shared.resumeAfterCapture()
        let purpose = pendingPurpose
        pendingPurpose = .normal
        switch purpose {
        case .translate:
            runOCRTranslate(image)
        case .ocr:
            runOCRCopy(image)
        case .long:
            // 长截图在 finish 已分流，正常不应到达；兜底走普通编辑器
            AnnotationController.shared.show(image: image, at: rect) { [weak self] result in
                self?.onCaptured?(result)
            }
        case .record:
            // 录屏在 finish 已分流，正常不应到达；兜底走普通编辑器
            AnnotationController.shared.show(image: image, at: rect) { [weak self] result in
                self?.onCaptured?(result)
            }
        case .normal:
            AnnotationController.shared.show(image: image, at: rect) { [weak self] result in
                self?.onCaptured?(result)
            }
        }
    }

    /// 划图翻译：Vision 本地 OCR → 自动翻译 → 结果面板
    private func runOCRTranslate(_ image: NSImage) {
        Toast.shared.showLoading("识别文字并翻译中…")
        OCRService.shared.recognize(image: image) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let r):
                    let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        Toast.shared.hide()
                        Toast.shared.showImportant("该区域未识别到文字")
                        return
                    }
                    TranslationService.shared.translate(text) { t in
                        DispatchQueue.main.async {
                            switch t {
                            case .success(let translated):
                                Toast.shared.hide()
                                TextResultPanel.shared.show(kind: .translation, source: text, result: translated)
                            case .failure(let err):
                                Toast.shared.hide()
                                Toast.shared.showFailure("翻译失败：\(err.localizedDescription)")
                            }
                        }
                    }
                case .failure(let err):
                    Toast.shared.hide()
                    Toast.shared.showFailure("识别失败：\(err.localizedDescription)")
                }
            }
        }
    }

    /// 划图取字：Vision 本地 OCR → 识别结果直接进剪贴板（历史自动入册，⌘V 即贴）
    private func runOCRCopy(_ image: NSImage) {
        Toast.shared.show("正在识别文字…")
        OCRService.shared.recognize(image: image, languageCorrection: false) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let r):
                    let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        Toast.shared.showImportant("该区域未识别到文字")
                        return
                    }
                    writeTextToPasteboard(text)
                    Toast.shared.show("已复制 \(text.count) 个字 · ⌘V 粘贴")
                case .failure(let err):
                    Toast.shared.showFailure("识别失败：\(err.localizedDescription)")
                }
            }
        }
    }

    private func teardown(restoreFocus: Bool) {
        overlayWindows.forEach { $0.orderOut(nil) }
        overlayWindows = []
        colorSampler = nil
        ActivationPolicyKeeper.shared.release("overlay")
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = hoverMonitor { NSEvent.removeMonitor(m); hoverMonitor = nil }
        capturedDisplays = []
        if restoreFocus { ClotheslineController.shared.resumeAfterCapture() }
        if restoreFocus, let prev = previousApp, !prev.isTerminated,
           prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prev.activate(options: [.activateIgnoringOtherApps])
        }
        previousApp = nil
    }
}

// MARK: - 自绘选框覆盖层视图

struct CaptureOverlayView: View {
    let composite: NSImage
    let unionRect: CGRect
    /// 可吸附窗口帧（视图坐标，左上原点）
    var windowFrames: [CGRect] = []
    @ObservedObject var session: CaptureSessionState
    var hintText: String = "拖拽框选 · 手柄微调 · ⌥单击取色 · ↵/✓ 确认 · ⎋ 取消"
    /// 松手即确认（长截图/录屏模式）：跳过待确认态直接交给对应引擎
    var captureOnRelease: Bool = false
    let onCancel: () -> Void
    let onConfirm: (CGRect) -> Void

    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    /// 拖拽落定后的待确认选区：显示 8 手柄可微调（规格 A1）
    @State private var pendingSelection: CGRect?
    @State private var resizeBase: CGRect?
    @State private var resizeHandle: SelHandle?
    // WP7b：待确认选区整体拖移
    @State private var dragMoveStart: CGPoint?
    @State private var moveBase: CGRect?

    enum SelHandle: CaseIterable {
        case tl, t, tr, l, r, bl, b, br
        func point(in r: CGRect) -> CGPoint {
            switch self {
            case .tl: return CGPoint(x: r.minX, y: r.minY)
            case .t:  return CGPoint(x: r.midX, y: r.minY)
            case .tr: return CGPoint(x: r.maxX, y: r.minY)
            case .l:  return CGPoint(x: r.minX, y: r.midY)
            case .r:  return CGPoint(x: r.maxX, y: r.midY)
            case .bl: return CGPoint(x: r.minX, y: r.maxY)
            case .b:  return CGPoint(x: r.midX, y: r.maxY)
            case .br: return CGPoint(x: r.maxX, y: r.maxY)
            }
        }
    }

    /// 视图矩形（左上原点）→ AppKit 全局矩形（左下原点）
    private func globalRect(_ r: CGRect) -> CGRect {
        SnapLogic.appKitRect(fromViewRect: r, viewHeight: unionRect.height, windowOrigin: unionRect.origin)
    }

    /// 原始选区（未吸附）
    private var rawSelection: CGRect? {
        guard let a = dragStart, let b = dragCurrent else { return nil }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                      width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// 吸附后选区（⌥ 临时禁用吸附）——仅拖拽中生效，落定后进入 pendingSelection
    private var dragSelection: CGRect? {
        guard let raw = rawSelection else { return nil }
        let optionHeld = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        guard CaptureController.shared.snapEnabled, !optionHeld, !windowFrames.isEmpty else { return raw }
        return SnapLogic.snappedRect(raw, windows: windowFrames, threshold: CaptureController.shared.snapThreshold).rect
    }

    /// 当前生效选区
    private var selectionRect: CGRect? { dragSelection ?? pendingSelection }

    /// 刘海避让（WP7b）：选区所在屏的安全区顶，不足 14pt 取 14pt
    private func notchTop(for sel: CGRect) -> CGFloat {
        let g = globalRect(sel)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: g.midX, y: g.midY)) }
        return max(screen?.safeAreaInsets.top ?? 0, 14)
    }

    private func confirmPending() {
        guard let sel = pendingSelection, sel.width > 3, sel.height > 3 else { return }
        // 钳制在合成画布内：拖出边界的部分不参与采样
        let g = globalRect(sel)
        guard let clamped = g.intersection(unionRect) as CGRect?, !clamped.isNull, clamped.width > 3, clamped.height > 3 else { return }
        onConfirm(clamped)
    }

    private func resizedRect(from base: CGRect, handle: SelHandle, t: CGSize) -> CGRect {
        // 锚定对边语义：拖左手柄时右边缘固定，越过后钳在 10px，不翻转吸附
        var minX = base.minX, minY = base.minY, maxX = base.maxX, maxY = base.maxY
        if handle == .tl || handle == .l || handle == .bl { minX = min(base.maxX - 10, base.minX + t.width) }
        if handle == .tr || handle == .r || handle == .br { maxX = max(base.minX + 10, base.maxX + t.width) }
        if handle == .tl || handle == .t || handle == .tr { minY = min(base.maxY - 10, base.minY + t.height) }
        if handle == .bl || handle == .b || handle == .br { maxY = max(base.minY + 10, base.maxY + t.height) }
        return CGRect(x: minX, y: minY, width: max(maxX - minX, 10), height: max(maxY - minY, 10))
    }

    var body: some View {
        ZStack {
            Image(nsImage: composite)
                .resizable()
                .frame(width: unionRect.width, height: unionRect.height)
                .ignoresSafeArea()

            // 规格修复：选区外恒定压暗（此前悬停切换明暗跳变）
            if let sel = selectionRect {
                DimWithHole(hole: sel)
                    .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
            } else {
                Color.black.opacity(0.5)
                    .allowsHitTesting(false)
            }

            // 悬停窗口高亮（Snipaste 式，压暗之上提亮）
            if dragStart == nil && pendingSelection == nil,
               let hover = session.hoverWindowViewFrame {
                Rectangle()
                    .strokeBorder(Color(nsColor: RubickTheme.nsAccentBright(dark: true)), lineWidth: 2)
                    .background(Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.12))
                    .frame(width: hover.width, height: hover.height)
                    .position(x: hover.midX, y: hover.midY)
                    .allowsHitTesting(false)
            }

            if let sel = selectionRect {
                Rectangle()
                    .strokeBorder(Color(nsColor: RubickTheme.nsAccentBright(dark: true)), lineWidth: 1.5)
                    .frame(width: sel.width, height: sel.height)
                    .position(x: sel.midX, y: sel.midY)
                    .allowsHitTesting(false)
                Text("\(Int(sel.width)) × \(Int(sel.height))")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .position(x: sel.minX + 6, y: max(sel.minY - 15, notchTop(for: sel)))
                    .allowsHitTesting(false)
            } else if session.hoverWindowViewFrame == nil && dragStart == nil && pendingSelection == nil {
                hintPill(hintText)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 18)
                    .allowsHitTesting(false)
            }

            // 取色气泡：光标旁实时色值（⌥+单击复制 HEX）
            if dragStart == nil && pendingSelection == nil,
               let hex = session.cursorColorHex, let pt = session.cursorViewPoint {
                let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(hex: rgb))
                        .frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.6), lineWidth: 1))
                    Text(hex)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                    Text("⌥单击复制")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(.black.opacity(0.75)))
                .position(x: min(max(pt.x, 70), unionRect.width - 70),
                          y: max(pt.y - 30, 16))
                .allowsHitTesting(false)
            }

            // 待确认选区：8 手柄微调（规格 A1）+ 选区下方 ✓/✗（规格 A2 落点）
            if let sel = pendingSelection {
                ForEach(SelHandle.allCases, id: \.self) { h in
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.55), lineWidth: 1))
                        .frame(width: 9, height: 9)
                        .position(h.point(in: sel))
                        .contentShape(Circle().inset(by: -6))
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { v in
                                    if resizeHandle != h || resizeBase == nil {
                                        resizeHandle = h
                                        resizeBase = sel
                                    }
                                    if let base = resizeBase {
                                        pendingSelection = resizedRect(from: base, handle: h, t: v.translation)
                                    }
                                }
                                .onEnded { _ in resizeHandle = nil; resizeBase = nil }
                        )
                }
                HStack(spacing: 8) {
                    confirmPill(icon: "checkmark", label: "确认", tint: .green) { confirmPending() }
                    confirmPill(icon: "arrow.counterclockwise", label: "重选", tint: .white) { pendingSelection = nil }
                    Text("↵ 确认 · Esc 取消截图")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(.black.opacity(0.72)))
                .position(x: min(max(sel.midX, 130), unionRect.width - 130),
                          y: sel.maxY + 26 > unionRect.height - 16 ? max(sel.minY - 28, notchTop(for: sel) + 6) : sel.maxY + 26)
            }
        }
        .contentShape(Rectangle())
        .onReceive(NotificationCenter.default.publisher(for: .init("cbt.captureConfirm"))) { _ in
            confirmPending()
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("cbt.captureNudge"))) { note in
            // WP7b.2 方向键微调应用（视图坐标 y 向下；越界钳制在合成画布内）
            guard let sel = pendingSelection,
                  let dx = note.userInfo?["dx"] as? CGFloat,
                  let dy = note.userInfo?["dy"] as? CGFloat else { return }
            var moved = sel
            moved.origin.x = min(max(moved.origin.x + dx, 0), unionRect.width - moved.width)
            moved.origin.y = min(max(moved.origin.y + dy, 0), unionRect.height - moved.height)
            pendingSelection = moved
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    // WP7b.1：待确认态整体拖移（手柄手势子视图优先，缩放不受影响）
                    if let sel = pendingSelection, resizeHandle == nil {
                        if dragMoveStart == nil {
                            guard sel.insetBy(dx: -2, dy: -2).contains(v.startLocation) else { return }
                            dragMoveStart = v.startLocation
                            moveBase = sel
                        }
                        var moved = moveBase!
                        moved.origin.x = min(max(moved.origin.x + v.location.x - dragMoveStart!.x, 0), unionRect.width - moved.width)
                        moved.origin.y = min(max(moved.origin.y + v.location.y - dragMoveStart!.y, 0), unionRect.height - moved.height)
                        pendingSelection = moved
                        return
                    }
                    guard pendingSelection == nil else { return }   // 待确认态不再起框
                    dragStart = dragStart ?? v.startLocation
                    dragCurrent = v.location
                }
                .onEnded { v in
                    // 手柄拖拽中：主手势的 onEnded 一律忽略（防双手势竞争误清选区）
                    if resizeHandle != nil || resizeBase != nil { return }
                    // WP7b：待确认拖移收尾（落定选区保留，确认走 ✓/↵）
                    if dragMoveStart != nil { dragMoveStart = nil; moveBase = nil; return }
                    // WP7b.3 空白单击容错：落定选区保留（不 onCancel、不清选区），
                    // 仅清悬停高亮；重绘走「重选」胶囊
                    if pendingSelection != nil {
                        session.hoverWindowViewFrame = nil
                        return
                    }
                    dragCurrent = v.location
                    defer { dragStart = nil; dragCurrent = nil }
                    guard let raw = rawSelection, raw.width > 3, raw.height > 3 else {
                        // ⌥+单击：复制光标下色值（取色器）
                        if NSApp.currentEvent?.modifierFlags.contains(.option) == true,
                           let hex = session.cursorColorHex {
                            writeTextToPasteboard(hex)
                            Toast.shared.show("已复制色值 \(hex)")
                        } else if let win = SnapLogic.window(under: v.location, windows: windowFrames) {
                            // 单击：命中的窗口直截整窗（Snipaste 式），空白处取消
                            onConfirm(globalRect(win))
                        } else {
                            onCancel()
                        }
                        return
                    }
                    // 拖拽落定：长截图/录屏模式松手即执行（省一步确认，Shottr 同款）；
                    // 其他模式进入待确认态（8 手柄微调，↵/✓ 确认）
                    if captureOnRelease {
                        let finalRect = selectionRect ?? raw
                        let g = globalRect(finalRect)
                        if let clamped = g.intersection(unionRect) as CGRect?,
                           !clamped.isNull, clamped.width > 3, clamped.height > 3 {
                            onConfirm(clamped)
                        }
                        return
                    }
                    pendingSelection = selectionRect ?? raw
                }
        )
        .onAppear { NSCursor.crosshair.set() }
        .onDisappear { NSCursor.arrow.set() }
    }

    private func confirmPill(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9, weight: .bold))
            Text(label).font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(tint == .green ? Color(nsColor: RubickTheme.nsAccent(dark: true)) : Color.white.opacity(0.9))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.white.opacity(0.12)))
        .overlay(Capsule().strokeBorder(tint == .green ? Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.7) : Color.white.opacity(0.35), lineWidth: 1))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onEnded { v in
            if hypot(v.translation.width, v.translation.height) < 6 { action() }
        })
    }

    private func hintPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(.black.opacity(0.65)))
            .overlay(Capsule().strokeBorder(Color(nsColor: RubickTheme.nsAccent(dark: true)).opacity(0.35), lineWidth: 0.8))
    }
}

/// 全屏遮罩挖孔（选区亮显，偶奇填充）
struct DimWithHole: Shape {
    var hole: CGRect

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addRect(rect)
        p.addRect(hole)
        return p
    }
}

// MARK: - 屏幕录制权限引导（12.6.5，Stitch 风格）

final class PermissionGuide {
    static let shared = PermissionGuide()

    private var panel: NSPanel?
    private var timer: Timer?
    private var completion: ((Bool) -> Void)?

    private init() {}

    func show(completion: @escaping (Bool) -> Void) {
        timer?.invalidate()
        self.completion = completion
        if panel == nil {
            let view = PermissionGuideView(
                onGrant: { [weak self] in self?.requestAndWait() },
                onFallback: { [weak self] in self?.finish(false) }
            )
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 220),
                            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.level = .floating
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: view)
            p.center()
            panel = p
        }
        panel?.makeKeyAndOrderFront(nil)
    }

    private func requestAndWait() {
        // 点击后立即收起弹窗，直接带用户去系统设置的屏幕录制页
        panel?.orderOut(nil)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        _ = CGRequestScreenCaptureAccess()
        var attempts = 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] t in
            attempts += 1
            if CGPreflightScreenCaptureAccess() {
                t.invalidate()
                Toast.shared.show("屏幕录制已授权")
                self?.finish(true)
            } else if attempts >= 200 {   // 给用户足够时间完成系统设置；不自动启动系统截图
                t.invalidate()
                Toast.shared.showImportant("若已开启权限，请退出并重新打开「拉比克截图测试版」")
                self?.panel?.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func finish(_ granted: Bool) {
        timer?.invalidate()
        panel?.orderOut(nil)
        let cb = completion
        completion = nil
        cb?(granted)
    }
}

struct PermissionGuideView: View {
    let onGrant: () -> Void
    let onFallback: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "record.circle")
                .font(.system(size: 30))
                .foregroundStyle(RubickTheme.primary(scheme))
            Text("开启屏幕录制权限")
                .font(.system(size: 14, weight: .bold))
            Text("请在系统设置的「屏幕与系统音频录制」中开启当前应用。测试版名称为「拉比克截图测试版」。\n开启后若仍提示未授权，请退出并重新打开当前应用；不会自动切换为系统截图。")
                .font(.system(size: 11.5))
                .foregroundStyle(RubickTheme.muted(scheme))
                .multilineTextAlignment(.center)
                .lineSpacing(2)
            HStack(spacing: 10) {
                Button("去开启权限", action: onGrant)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .tint(Color(nsColor: RubickTheme.nsAccent(dark: true)))
                Button("使用系统框选继续（无吸附）", action: onFallback)
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(RubickTheme.muted(scheme))
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 420, height: 220)
        .background(.ultraThinMaterial)
        .background(RubickTheme.darkBackground.opacity(scheme == .dark ? 0.55 : 0))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(RubickTheme.primary(scheme).opacity(0.3), lineWidth: 0.8))
    }
}
